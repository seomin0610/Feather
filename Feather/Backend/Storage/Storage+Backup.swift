//
//  Storage+Backup.swift
//  Feather
//

import CoreData
import CryptoKit
import Foundation
import Zsign

enum BackupItem: String, CaseIterable, Codable {
	case database
	case certificates
	case settings
	case apps
	case accounts
}

struct BackupManifest: Codable {
	static let format = "feather-backup"
	static let currentVersion = 2

	static func version(isEncrypted: Bool) -> Int {
		isEncrypted ? 2 : 1
	}

	struct Database: Codable {
		var path: String
		var sha256: String
	}

	struct Encryption: Codable {
		var cipher: String
		var kdf: String
		var rounds: Int
		var salt: Data
		var check: Data
	}

	var format: String
	var version: Int
	var createdAt: Date
	var appVersion: String?
	var contents: [String]
	var database: Database
	var encryption: Encryption?

	var items: Set<BackupItem> {
		Set(contents.compactMap(BackupItem.init(rawValue:)))
	}
}

enum BackupAccount: CaseIterable {
	case appStore
	case appStorePassword
	case gitHub
}

struct BackupSecrets: Codable {
	static let appStoreID = "appStore"
	static let gitHubID = "github"

	struct AppStore: Codable {
		var account: AppStoreAccountInfo
		var password: String?
	}

	var appStore: AppStore?
	var appStoreAccounts: [AppStore]?
	var gitHubToken: String?

	var isEmpty: Bool {
		allAppStoreAccounts.isEmpty && gitHubToken == nil
	}

	var allAppStoreAccounts: [AppStore] {
		if let appStoreAccounts, !appStoreAccounts.isEmpty {
			return appStoreAccounts
		}
		return appStore.map { [$0] } ?? []
	}

	static func current(including accounts: Set<BackupAccount> = Set(BackupAccount.allCases)) -> BackupSecrets {
		let stored = accounts.contains(.appStore) ? AppStoreKeychain.loadAll() : []
		let entries = stored.map {
			AppStore(
				account: $0,
				password: accounts.contains(.appStorePassword) ? AppStoreKeychain.loadPassword(for: $0.email) : nil
			)
		}
		let activeEmail = AppStoreKeychain.load()?.email
		return BackupSecrets(
			appStore: entries.first { $0.account.email == activeEmail } ?? entries.first,
			appStoreAccounts: entries.isEmpty ? nil : entries,
			gitHubToken: accounts.contains(.gitHub) ? GitHubToken.current : nil
		)
	}
}

struct PreparedRestore: Identifiable {
	let directory: URL
	let manifest: BackupManifest
	var isLocked = false
	var secrets: BackupSecrets?

	var id: URL { directory }
}

struct BackupPreview {
	struct Item: Identifiable, Hashable {
		let id: String
		let title: String
		let detail: String?
		let isAvailable: Bool
		let exists: Bool
	}

	var createdAt: Date?
	var appVersion: String?
	var sources: [Item] = []
	var certificates: [Item] = []
	var importedApps: [Item] = []
	var signedApps: [Item] = []
	var accounts: [Item] = []
	var settingsCount = 0
}

enum RestoreMode: CaseIterable {
	case merge
	case replace
}

struct RestoreSelection {
	var sources: Set<String> = []
	var certificates: Set<String> = []
	var importedApps: Set<String> = []
	var signedApps: Set<String> = []
	var accounts: Set<String> = []
	var settings = false

	var isEmpty: Bool {
		sources.isEmpty && certificates.isEmpty && importedApps.isEmpty && signedApps.isEmpty && accounts.isEmpty && !settings
	}
}

enum BackupError: LocalizedError {
	case notABackup
	case unsupportedVersion
	case unsafePath(String)
	case damaged
	case archiveFailed
	case wrongPassphrase
	case accountsFailed

	var errorDescription: String? {
		switch self {
		case .notABackup:
			return .localized("This file isn't a Feather backup or database.")
		case .unsupportedVersion:
			return .localized("This backup was made with a newer version of Feather.")
		case .unsafePath(let path):
			return .localized("This backup contains an unsafe path: %@", arguments: path)
		case .damaged:
			return .localized("This backup is damaged.")
		case .archiveFailed:
			return .localized("The backup couldn't be created.")
		case .wrongPassphrase:
			return .localized("The password is incorrect.")
		case .accountsFailed:
			return .localized("The accounts couldn't be restored.")
		}
	}
}

enum BackupFileKind {
	case backup
	case database
}

extension Storage {
	static let backupExtension = "featherbackup"
	private static let _manifestName = "manifest.json"
	private static let _databaseName = "Feather.sqlite"
	private static let _settingsName = "Settings.plist"
	private static let _certificatesFolder = "Certificates"
	private static let _unsignedFolder = "Unsigned"
	private static let _signedFolder = "Signed"
	private static let _accountsName = "Accounts.bin"
	private static let _unencryptedEntries: Set<String> = [_manifestName, _unsignedFolder, _signedFolder, _accountsName]
	private static var _restoreWorkURL: URL {
		FileManager.default.temporaryDirectory.appendingPathComponent("FeatherRestore", isDirectory: true)
	}

	private static let _settingsKeys: Set<String> = ["signing_options"]
	private static let _settingsExcludedKeys: Set<String> = [
		featherPlusMigrationDeclinedKey,
		pendingFeatherPlusMigrationKey,
		"Feather.remote.paired",
		"Feather.appStore.activeAccount",
		"Feather.selfUpdate.fromVersion",
		"Feather.selfUpdate.lastLaunchedVersion",
		"Feather.notifyUpdates.notified",
		"Feather.notifyNews.notified",
		"Feather.notifyNews.sources",
		"Feather.localCertificateNotice.shown",
		"Feather.localCertificateNotice.welcome",
		"feather.didImportDefaultCertificates"
	]

	static func isBackupSettingsKey(_ key: String) -> Bool {
		guard !_settingsExcludedKeys.contains(key) else { return false }
		return _settingsKeys.contains(key) || key.hasPrefix("Feather.") || key.hasPrefix("feather.")
	}

	private static func _settingsSnapshot() -> [String: Any] {
		guard
			let identifier = Bundle.main.bundleIdentifier,
			let domain = UserDefaults.standard.persistentDomain(forName: identifier)
		else {
			return [:]
		}
		return domain.filter { isBackupSettingsKey($0.key) }
	}

	private static func _applySettings(_ settings: [String: Any]) {
		let defaults = UserDefaults.standard
		if
			let identifier = Bundle.main.bundleIdentifier,
			let domain = defaults.persistentDomain(forName: identifier)
		{
			for key in domain.keys where isBackupSettingsKey(key) && settings[key] == nil {
				defaults.removeObject(forKey: key)
			}
		}
		for (key, value) in settings where isBackupSettingsKey(key) {
			defaults.set(value, forKey: key)
		}
	}

	private static func _readSettings(in directory: URL) throws -> [String: Any] {
		let data = try Data(contentsOf: directory.appendingPathComponent(_settingsName))
		guard let settings = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
			throw BackupError.damaged
		}
		return settings
	}

	@MainActor
	func createBackup(
		including items: Set<BackupItem>,
		accounts: Set<BackupAccount>,
		passphrase: String?,
		progress: @escaping @Sendable (Double) -> Void
	) async throws -> URL {
		if let passphrase, !BackupCrypto.isValidPassphrase(passphrase) {
			throw BackupError.archiveFailed
		}

		let fileManager = FileManager.default
		let staging = fileManager.temporaryDirectory
			.appendingPathComponent("FeatherBackup-\(UUID().uuidString)", isDirectory: true)
		try fileManager.createDirectoryIfNeeded(at: staging)

		do {
			try exportDatabase(to: staging.appendingPathComponent(Self._databaseName))

			let certificateUUIDs = getAllCertificates().compactMap(\.uuid)
			let importedUUIDs = ((try? context.fetch(Imported.fetchRequest() as NSFetchRequest<Imported>)) ?? []).compactMap(\.uuid)
			let signedUUIDs = ((try? context.fetch(Signed.fetchRequest() as NSFetchRequest<Signed>)) ?? []).compactMap(\.uuid)
			let settings = items.contains(.settings)
				? try PropertyListSerialization.data(fromPropertyList: Self._settingsSnapshot(), format: .binary, options: 0)
				: nil
			let secrets = passphrase != nil && !accounts.isEmpty
				? BackupSecrets.current(including: accounts)
				: nil

			let url = try await Task.detached(priority: .userInitiated) {
				let fileManager = FileManager.default
				var contents: [BackupItem] = [.database]
				let databaseHash = try Self._sha256(of: staging.appendingPathComponent(Self._databaseName))

				if items.contains(.certificates) {
					try Self._copyEntries(certificateUUIDs, from: fileManager.certificates, to: staging.appendingPathComponent(Self._certificatesFolder))
					contents.append(.certificates)
				}
				if let settings {
					try settings.write(to: staging.appendingPathComponent(Self._settingsName))
					contents.append(.settings)
				}
				if items.contains(.apps) {
					try Self._copyEntries(importedUUIDs, from: fileManager.unsigned, to: staging.appendingPathComponent(Self._unsignedFolder))
					try Self._copyEntries(signedUUIDs, from: fileManager.signed, to: staging.appendingPathComponent(Self._signedFolder))
					contents.append(.apps)
				}

				var encryption: BackupManifest.Encryption?
				if let passphrase {
					let (info, key) = try BackupCrypto.makeEncryption(passphrase: passphrase)
					try BackupCrypto.encryptFiles(in: staging, skipping: Self._unencryptedEntries, key: key)
					if let secrets, !secrets.isEmpty {
						let sealed = try BackupCrypto.seal(JSONEncoder().encode(secrets), context: Self._accountsName, key: key)
						try sealed.write(to: staging.appendingPathComponent(Self._accountsName))
						contents.append(.accounts)
					}
					encryption = info
				}

				let manifest = BackupManifest(
					format: BackupManifest.format,
					version: BackupManifest.version(isEncrypted: encryption != nil),
					createdAt: Date(),
					appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
					contents: contents.map(\.rawValue),
					database: .init(path: Self._databaseName, sha256: databaseHash),
					encryption: encryption
				)
				let encoder = JSONEncoder()
				encoder.dateEncodingStrategy = .iso8601
				encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
				try encoder.encode(manifest).write(to: staging.appendingPathComponent(Self._manifestName))

				let date = Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
				let url = fileManager.temporaryDirectory.appendingPathComponent("Feather-\(date).\(Self.backupExtension)")
				try fileManager.removeFileIfNeeded(at: url)

				guard Zsign.archive(folder: staging.path, to: url.path, prefix: "", progress: progress) else {
					throw BackupError.archiveFailed
				}
				return url
			}.value

			try? fileManager.removeItem(at: staging)
			return url
		} catch {
			try? fileManager.removeItem(at: staging)
			throw error
		}
	}

	private static func _copyEntries(_ uuids: [String], from source: URL, to destination: URL) throws {
		let fileManager = FileManager.default
		try fileManager.createDirectoryIfNeeded(at: destination)

		for uuid in Set(uuids) where _isSafeComponent(uuid) {
			let entry = source.appendingPathComponent(uuid)
			guard fileManager.fileExists(atPath: entry.path) else { continue }
			try fileManager.copyItem(at: entry, to: destination.appendingPathComponent(uuid))
		}
	}

	static func fileKind(at url: URL) -> BackupFileKind? {
		guard
			let handle = try? FileHandle(forReadingFrom: url),
			let header = try? handle.read(upToCount: 16)
		else {
			return nil
		}
		try? handle.close()

		if header.starts(with: Array("SQLite format 3".utf8)) {
			return .database
		}
		if header.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
			return .backup
		}
		return nil
	}

	static func prepareRestore(from url: URL) async throws -> PreparedRestore {
		try await Task.detached(priority: .userInitiated) {
			let fileManager = FileManager.default
			let directory = _restoreWorkURL
			try fileManager.removeFileIfNeeded(at: directory)

			do {
				try fileManager.createDirectoryIfNeeded(at: directory)
				// Zsign refuses absolute and .. entries, so nothing lands outside directory

				guard Zsign.extract(zipPath: url.path, to: directory.path) == 0 else {
					throw BackupError.damaged
				}

				let manifest = try _readManifest(in: directory)
				guard manifest.format == BackupManifest.format else {
					throw BackupError.notABackup
				}
				guard manifest.version <= BackupManifest.currentVersion else {
					throw BackupError.unsupportedVersion
				}
				guard manifest.database.path == _databaseName else {
					throw BackupError.unsafePath(manifest.database.path)
				}

				if let encryption = manifest.encryption {
					try BackupCrypto.validate(encryption)
					return PreparedRestore(directory: directory, manifest: manifest, isLocked: true)
				}
				try _validateContents(in: directory, manifest: manifest)
				return PreparedRestore(directory: directory, manifest: manifest)
			} catch {
				try? fileManager.removeItem(at: directory)
				if error is BackupError {
					throw error
				}
				throw BackupError.damaged
			}
		}.value
	}

	static func unlockRestore(_ prepared: PreparedRestore, passphrase: String) async throws -> PreparedRestore {
		guard prepared.isLocked, let encryption = prepared.manifest.encryption else { return prepared }

		return try await Task.detached(priority: .userInitiated) {
			let key = try BackupCrypto.unlock(encryption, passphrase: passphrase)
			let directory = prepared.directory

			do {
				var unlocked = prepared
				if prepared.manifest.items.contains(.accounts) {
					unlocked.secrets = try _readSecrets(in: directory, key: key)
				}
				try BackupCrypto.decryptFiles(in: directory, skipping: _unencryptedEntries, key: key)
				try _validateContents(in: directory, manifest: prepared.manifest)
				unlocked.isLocked = false
				return unlocked
			} catch {
				try? FileManager.default.removeItem(at: directory)
				if error is BackupError {
					throw error
				}
				throw BackupError.damaged
			}
		}.value
	}

	private static func _validateContents(in directory: URL, manifest: BackupManifest) throws {
		let database = directory.appendingPathComponent(_databaseName)
		guard
			FileManager.default.fileExists(atPath: database.path),
			try _sha256(of: database).caseInsensitiveCompare(manifest.database.sha256) == .orderedSame
		else {
			throw BackupError.damaged
		}
		do {
			try validateDatabase(at: database)
		} catch {
			throw BackupError.damaged
		}
		if manifest.items.contains(.settings) {
			_ = try _readSettings(in: directory)
		}
	}

	private static func _readSecrets(in directory: URL, key: SymmetricKey) throws -> BackupSecrets {
		let url = directory.appendingPathComponent(_accountsName)
		defer { try? FileManager.default.removeItem(at: url) }

		guard
			let sealed = try? Data(contentsOf: url),
			let data = try? BackupCrypto.open(sealed, context: _accountsName, key: key),
			let secrets = try? JSONDecoder().decode(BackupSecrets.self, from: data)
		else {
			throw BackupError.damaged
		}
		return secrets
	}

	private static func _applySecrets(_ secrets: BackupSecrets, selection: Set<String>, mode: RestoreMode) throws {
		let restored = secrets.allAppStoreAccounts
		if selection.contains(BackupSecrets.appStoreID), !restored.isEmpty {
			let previous = BackupSecrets.current()
			do {
				if mode == .replace {
					AppStoreKeychain.delete()
				}
				try _storeAppStore(restored, active: secrets.appStore?.account.email)
			} catch {
				AppStoreKeychain.delete()
				try? _storeAppStore(previous.allAppStoreAccounts, active: previous.appStore?.account.email)
				throw BackupError.accountsFailed
			}
		}
		if selection.contains(BackupSecrets.gitHubID), let token = secrets.gitHubToken, !GitHubToken.save(token) {
			throw BackupError.accountsFailed
		}
	}

	private static func _storeAppStore(_ entries: [BackupSecrets.AppStore], active: String?) throws {
		for entry in entries {
			let email = entry.account.email
			let password = entry.password ?? AppStoreKeychain.loadPassword(for: email)
			try AppStoreKeychain.save(entry.account)
			if let password {
				try AppStoreKeychain.savePassword(password, for: email)
			}
		}
		if let email = active ?? entries.first?.account.email {
			AppStoreKeychain.setActive(email: email)
		}
	}

	static func prepareDatabaseRestore(from url: URL) async throws -> PreparedRestore {
		try await Task.detached(priority: .userInitiated) {
			let fileManager = FileManager.default
			let directory = _restoreWorkURL
			try fileManager.removeFileIfNeeded(at: directory)
			try fileManager.createDirectoryIfNeeded(at: directory)

			let database = directory.appendingPathComponent(_databaseName)
			do {
				try fileManager.copyItem(at: url, to: database)
				try validateDatabase(at: database)
			} catch {
				try? fileManager.removeItem(at: directory)
				throw BackupError.notABackup
			}

			let attributes = try? fileManager.attributesOfItem(atPath: url.path)
			let manifest = BackupManifest(
				format: BackupManifest.format,
				version: BackupManifest.currentVersion,
				createdAt: attributes?[.modificationDate] as? Date ?? Date(),
				appVersion: nil,
				contents: [BackupItem.database.rawValue],
				database: .init(path: _databaseName, sha256: "")
			)
			return PreparedRestore(directory: directory, manifest: manifest)
		}.value
	}

	static func discardPreparedRestore(_ prepared: PreparedRestore) {
		try? FileManager.default.removeItem(at: prepared.directory)
	}

	@MainActor
	func previewRestore(_ prepared: PreparedRestore) throws -> BackupPreview {
		guard !prepared.isLocked else { throw BackupError.wrongPassphrase }
		let backup = try _openBackup(prepared)
		let context = backup.viewContext
		let fileManager = FileManager.default
		let directory = prepared.directory

		let existingSources = Set(getSources().flatMap(Self._sourceKeys))
		let existingCertificates = Set(getAllCertificates().compactMap(\.uuid))
		let existingImported = Set(_fetch(Imported.self, in: self.context).compactMap(\.uuid))
		let existingSigned = Set(_fetch(Signed.self, in: self.context).compactMap(\.uuid))

		var preview = BackupPreview(createdAt: prepared.manifest.createdAt, appVersion: prepared.manifest.appVersion)

		preview.sources = _fetch(AltSource.self, in: context)
			.compactMap { source -> BackupPreview.Item? in
				guard let id = Self._sourceKeys(source).first else { return nil }
				return .init(
					id: id,
					title: source.name ?? source.sourceURL?.host ?? id,
					detail: source.sourceURL?.absoluteString,
					isAvailable: true,
					exists: !existingSources.isDisjoint(with: Self._sourceKeys(source))
				)
			}
			.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

		preview.certificates = _fetch(CertificatePair.self, in: context)
			.compactMap { certificate -> BackupPreview.Item? in
				guard let uuid = certificate.uuid, Self._isSafeComponent(uuid) else { return nil }
				let folder = Self._filesFolder(
					uuid,
					inBackup: directory.appendingPathComponent(Self._certificatesFolder),
					onDevice: fileManager.certificates
				)
				let decoded = folder.flatMap { fileManager.getPath(in: $0, for: FileRequest.provision.rawValue) }.flatMap { CertificateReader($0).decoded }
				let expiration = certificate.expiration ?? decoded?.ExpirationDate
				return .init(
					id: uuid,
					title: certificate.nickname ?? decoded?.Name ?? .localized("Certificate"),
					detail: expiration.map { .localized("Expires %@", arguments: $0.formatted(date: .abbreviated, time: .omitted)) },
					isAvailable: folder != nil,
					exists: existingCertificates.contains(uuid)
				)
			}

		func apps<T: NSManagedObject & AppInfoPresentable>(_ type: T.Type, folder name: String, onDevice: URL, existing: Set<String>) -> [BackupPreview.Item] {
			_fetch(type, in: context).compactMap { app in
				guard let uuid = app.uuid, Self._isSafeComponent(uuid) else { return nil }
				let folder = Self._filesFolder(uuid, inBackup: directory.appendingPathComponent(name), onDevice: onDevice)
				return .init(
					id: uuid,
					title: app.name ?? app.identifier ?? uuid,
					detail: [app.version, app.identifier].compactMap { $0 }.joined(separator: ", "),
					isAvailable: folder != nil,
					exists: existing.contains(uuid)
				)
			}
			.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
		}
		preview.importedApps = apps(Imported.self, folder: Self._unsignedFolder, onDevice: fileManager.unsigned, existing: existingImported)
		preview.signedApps = apps(Signed.self, folder: Self._signedFolder, onDevice: fileManager.signed, existing: existingSigned)

		if let entries = prepared.secrets?.allAppStoreAccounts, !entries.isEmpty {
			let existing = Set(AppStoreKeychain.loadAll().map(\.email))
			preview.accounts.append(.init(
				id: BackupSecrets.appStoreID,
				title: .localized("App Store"),
				detail: entries
					.map { $0.password == nil ? .localized("%@ (password not included)", arguments: $0.account.email) : $0.account.email }
					.joined(separator: ", "),
				isAvailable: true,
				exists: entries.allSatisfy { existing.contains($0.account.email) }
			))
		}
		if let token = prepared.secrets?.gitHubToken {
			preview.accounts.append(.init(
				id: BackupSecrets.gitHubID,
				title: .localized("GitHub Token"),
				detail: GitHubToken.masked(token),
				isAvailable: true,
				exists: GitHubToken.current == token
			))
		}

		if prepared.manifest.items.contains(.settings), let settings = try? Self._readSettings(in: directory) {
			preview.settingsCount = settings.keys.filter(Self.isBackupSettingsKey).count
		}
		return preview
	}

	@MainActor
	func restore(_ prepared: PreparedRestore, selection: RestoreSelection, mode: RestoreMode) async throws {
		guard !prepared.isLocked else { throw BackupError.wrongPassphrase }
		let backup = try _openBackup(prepared)
		let backupContext = backup.viewContext
		let directory = prepared.directory
		let fileManager = FileManager.default

		let currentSources = getSources()
		let currentCertificates = getAllCertificates()
		let currentImported = _fetch(Imported.self, in: context)
		let currentSigned = _fetch(Signed.self, in: context)

		let backupSources = _fetch(AltSource.self, in: backupContext)
		let selectedSourceKeys = Set(backupSources.filter { Self._sourceKeys($0).first.map(selection.sources.contains) ?? false }.flatMap(Self._sourceKeys))

		let removedSources = currentSources.filter { mode == .replace || !selectedSourceKeys.isDisjoint(with: Self._sourceKeys($0)) }
		let removedCertificates = currentCertificates.filter { mode == .replace || $0.uuid.map(selection.certificates.contains) ?? false }
		let removedImported = currentImported.filter { mode == .replace || $0.uuid.map(selection.importedApps.contains) ?? false }
		let removedSigned = currentSigned.filter { mode == .replace || $0.uuid.map(selection.signedApps.contains) ?? false }

		let plans = [
			_FilePlan(
				removed: Set(removedCertificates.compactMap(\.uuid)),
				selected: selection.certificates,
				backup: directory.appendingPathComponent(Self._certificatesFolder),
				device: fileManager.certificates
			),
			_FilePlan(
				removed: Set(removedImported.compactMap(\.uuid)),
				selected: selection.importedApps,
				backup: directory.appendingPathComponent(Self._unsignedFolder),
				device: fileManager.unsigned
			),
			_FilePlan(
				removed: Set(removedSigned.compactMap(\.uuid)),
				selected: selection.signedApps,
				backup: directory.appendingPathComponent(Self._signedFolder),
				device: fileManager.signed
			)
		]

		let placed = try await Task.detached(priority: .userInitiated) {
			try plans.map { try $0.apply() }
		}.value

		removedSources.forEach(context.delete)
		removedCertificates.forEach(context.delete)
		let removedAppUUIDs = Set((removedImported.compactMap(\.uuid)) + removedSigned.compactMap(\.uuid))
		removedImported.forEach(context.delete)
		removedSigned.forEach(context.delete)
		for metadata in getSourceMetadata() where metadata.appUUID.map(removedAppUUIDs.contains) ?? false {
			context.delete(metadata)
		}

		for source in backupSources {
			guard let id = Self._sourceKeys(source).first, selection.sources.contains(id) else { continue }
			_copy(source, into: context)
		}

		var certificatesByUUID: [String: CertificatePair] = [:]
		for certificate in currentCertificates where !removedCertificates.contains(certificate) {
			if let uuid = certificate.uuid { certificatesByUUID[uuid] = certificate }
		}
		let keepsDefault = certificatesByUUID.values.contains { $0.isDefault }
		for certificate in _fetch(CertificatePair.self, in: backupContext) {
			guard let uuid = certificate.uuid, placed[0].contains(uuid) else { continue }
			let copy = _copy(certificate, into: context) as? CertificatePair
			if keepsDefault { copy?.isDefault = false }
			certificatesByUUID[uuid] = copy
		}

		var restoredApps: Set<String> = []
		for app in _fetch(Imported.self, in: backupContext) {
			guard let uuid = app.uuid, placed[1].contains(uuid) else { continue }
			_copy(app, into: context)
			restoredApps.insert(uuid)
		}
		for app in _fetch(Signed.self, in: backupContext) {
			guard let uuid = app.uuid, placed[2].contains(uuid) else { continue }
			let copy = _copy(app, into: context) as? Signed
			copy?.certificate = app.certificate?.uuid.flatMap { certificatesByUUID[$0] }
			restoredApps.insert(uuid)
		}
		for app in currentSigned where !removedSigned.contains(app) {
			if app.certificate?.isDeleted ?? false {
				app.certificate = app.certificate?.uuid.flatMap { certificatesByUUID[$0] }
			}
		}

		for metadata in _fetch(AppSourceMetadata.self, in: backupContext) {
			guard let uuid = metadata.appUUID, restoredApps.contains(uuid) else { continue }
			_copy(metadata, into: context)
		}

		if context.hasChanges {
			try context.save()
		}

		let defaults = UserDefaults.standard
		if defaults.integer(forKey: "feather.selectedCert") >= getAllCertificates().count {
			defaults.set(0, forKey: "feather.selectedCert")
		}

		if selection.settings, let settings = try? Self._readSettings(in: directory) {
			Self._applySettings(settings)
		}

		if let secrets = prepared.secrets, !selection.accounts.isEmpty {
			try Self._applySecrets(secrets, selection: selection.accounts, mode: mode)
		}
	}

	private struct _FilePlan: Sendable {
		let removed: Set<String>
		let selected: Set<String>
		let backup: URL
		let device: URL

		func apply() throws -> Set<String> {
			let fileManager = FileManager.default
			try fileManager.createDirectoryIfNeeded(at: device)

			var placed: Set<String> = []
			for uuid in removed.union(selected) where Storage._isSafeComponent(uuid) {
				let source = backup.appendingPathComponent(uuid)
				let target = device.appendingPathComponent(uuid)
				let hasBackupFiles = fileManager.fileExists(atPath: source.path)

				if selected.contains(uuid) {
					if hasBackupFiles {
						try fileManager.removeFileIfNeeded(at: target)
						try fileManager.moveItem(at: source, to: target)
					}
					if fileManager.fileExists(atPath: target.path) {
						placed.insert(uuid)
					}
				} else {
					try fileManager.removeFileIfNeeded(at: target)
				}
			}
			return placed
		}
	}

	private func _openBackup(_ prepared: PreparedRestore) throws -> NSPersistentContainer {
		let backup = NSPersistentContainer(name: "FeatherBackup", managedObjectModel: container.managedObjectModel)
		let description = NSPersistentStoreDescription(url: prepared.directory.appendingPathComponent(Self._databaseName))
		description.shouldAddStoreAsynchronously = false
		description.shouldMigrateStoreAutomatically = true
		description.shouldInferMappingModelAutomatically = true
		backup.persistentStoreDescriptions = [description]

		var loadError: Error?
		backup.loadPersistentStores { _, error in loadError = error }
		if loadError != nil {
			throw BackupError.damaged
		}
		return backup
	}

	private func _fetch<T: NSManagedObject>(_ type: T.Type, in context: NSManagedObjectContext) -> [T] {
		let request = NSFetchRequest<T>(entityName: T.entity().name ?? String(describing: T.self))
		return (try? context.fetch(request)) ?? []
	}

	@discardableResult
	private func _copy(_ object: NSManagedObject, into context: NSManagedObjectContext) -> NSManagedObject? {
		guard let name = object.entity.name else { return nil }
		let copy = NSEntityDescription.insertNewObject(forEntityName: name, into: context)
		let keys = Array(object.entity.attributesByName.keys)
		copy.setValuesForKeys(object.dictionaryWithValues(forKeys: keys).filter { !($0.value is NSNull) })
		return copy
	}

	private static func _sourceKeys(_ source: AltSource) -> [String] {
		[source.identifier, source.sourceURL?.absoluteString].compactMap { $0 }.filter { !$0.isEmpty }
	}

	private static func _filesFolder(_ uuid: String, inBackup backup: URL, onDevice device: URL) -> URL? {
		let fileManager = FileManager.default
		for folder in [backup.appendingPathComponent(uuid), device.appendingPathComponent(uuid)] where fileManager.fileExists(atPath: folder.path) {
			return folder
		}
		return nil
	}

	private static func _readManifest(in directory: URL) throws -> BackupManifest {
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .iso8601
		do {
			return try decoder.decode(BackupManifest.self, from: Data(contentsOf: directory.appendingPathComponent(_manifestName)))
		} catch {
			throw BackupError.notABackup
		}
	}

	private static func _isSafeComponent(_ name: String) -> Bool {
		!name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
	}

	private static func _sha256(of url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }

		var hasher = SHA256()
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
			hasher.update(data: chunk)
		}
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}
}
