//
//  DecryptHandler.swift
//  Feather
//

import Foundation
import Zsign
import OSLog

final class DecryptHandler: NSObject {
	private let _fileManager = FileManager.default
	private let _uuid = UUID().uuidString
	private var _app: AppInfoPresentable
	private let _uniqueWorkDir: URL
	private var _helperAppURL: URL?

	var onProgress: ((Double, String) -> Void)?

	var helperBundleId: String { "thewonderofyou.Feather.DecryptHelper.\(_uuid)" }

	var app: AppInfoPresentable { _app }

	init(app: AppInfoPresentable) {
		self._app = app
		self._uniqueWorkDir = _fileManager.temporaryDirectory
			.appendingPathComponent("FeatherDecrypt_\(_uuid)", isDirectory: true)
		super.init()
	}

	func detectEncryption() async throws -> [EncryptionSliceInfo] {
		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw DecryptHandlerError.appNotFound
		}

		guard let executableURL = Bundle(url: appUrl)?.executableURL else {
			throw DecryptHandlerError.executableNotFound
		}

		let execPath = appUrl.appendingPathComponent(executableURL.lastPathComponent).path

		guard _fileManager.fileExists(atPath: execPath) else {
			throw DecryptHandlerError.executableNotFound
		}

		guard LCMachOIsEncrypted(execPath) else {
			throw DecryptHandlerError.notEncrypted
		}

		var info = LCMachOGetEncryptionInfo(execPath)
		defer { LCEncryptionInfoFree(&info) }

		var slices: [EncryptionSliceInfo] = []
		for i in 0..<Int(info.count) {
			let slice = info.slices[i]
			slices.append(EncryptionSliceInfo(
				cryptoff: slice.cryptoff,
				cryptsize: slice.cryptsize,
				cryptid: slice.cryptid,
				cputype: slice.cputype,
				cpusubtype: slice.cpusubtype
			))
		}

		Logger.misc.info("[\(self._uuid)] Detected \(slices.count) encrypted slice(s)")
		return slices
	}

	func copy() async throws {
		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw DecryptHandlerError.appNotFound
		}

		try _fileManager.createDirectoryIfNeeded(at: _uniqueWorkDir)

		let destination = _uniqueWorkDir.appendingPathComponent(appUrl.lastPathComponent)
		try _fileManager.copyItem(at: appUrl, to: destination)
		Logger.misc.info("[\(self._uuid)] Copied app to work directory: \(destination.path)")
	}

	func prepareDecryptHelper(certificate: CertificatePair? = nil) async throws {
		guard let templateURL = Bundle.main.url(
			forResource: "DecryptHelper",
			withExtension: "app",
			subdirectory: "DecryptHelperTemplate"
		) else {
			Logger.misc.error("[\(self._uuid)] DecryptHelper.app template not found in bundle")
			throw DecryptHandlerError.templateNotAvailable
		}

		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw DecryptHandlerError.appNotFound
		}

		let helperAppURL = _uniqueWorkDir.appendingPathComponent("DecryptHelper.app")
		try _fileManager.copyItem(at: templateURL, to: helperAppURL)
		_helperAppURL = helperAppURL

		Logger.misc.info("[\(self._uuid)] Copied DecryptHelper template to: \(helperAppURL.path)")

		let embeddedRoot = helperAppURL.appendingPathComponent("EmbeddedPayload", isDirectory: true)
		try _fileManager.createDirectoryIfNeeded(at: embeddedRoot)

		let embeddedAppURL = embeddedRoot.appendingPathComponent(appUrl.lastPathComponent, isDirectory: true)
		try _fileManager.removeFileIfNeeded(at: embeddedAppURL)
		try _fileManager.copyItem(at: appUrl, to: embeddedAppURL)

		Logger.misc.info("[\(self._uuid)] Embedded target app at: \(embeddedAppURL.path)")

		// the FairPlay key comes from sinf + UDID + Apple ID, so refresh the sinf for the signed-in account
		await _refreshSinfs(for: embeddedAppURL)

		do {
			try AppStoreSinfInjector.replicateSinfs(appDir: embeddedAppURL, besides: Self.encryptedBinaries(in: embeddedAppURL))
		} catch {
			Logger.misc.warning("[\(self._uuid)] sinf replication failed: \(error.localizedDescription, privacy: .public)")
		}

		try _updateHelperInfoPlist(at: helperAppURL)

		try await _signHelper(at: helperAppURL, certificate: certificate)

		Logger.misc.info("[\(self._uuid)] DecryptHelper prepared successfully at: \(helperAppURL.path)")
	}

	private func _refreshSinfs(for embeddedAppURL: URL) async {
		guard
			let bundleId = _app.identifier, !bundleId.isEmpty
		else {
			Logger.misc.info("[\(self._uuid)] No bundle id on target; skipping sinf refresh")
			return
		}

		guard
			let accountInfo = AppStoreKeychain.load(),
			!accountInfo.passwordToken.isEmpty, !accountInfo.dsPersonId.isEmpty
		else {
			Logger.misc.info("[\(self._uuid)] No Apple ID stored; skipping sinf refresh for \(bundleId, privacy: .public)")
			onProgress?(0.55, .localized("No Apple ID signed in — keeping original sinf"))
			return
		}

		onProgress?(0.55, .localized("Resolving App Store id..."))

		let searchResult: AppSearchResult?
		do {
			searchResult = try await AppStoreSearchService().lookup(
				bundleId: bundleId,
				country: accountInfo.countryCode?.lowercased() ?? "us"
			)
		} catch {
			Logger.misc.warning("[\(self._uuid)] iTunes lookup failed for \(bundleId, privacy: .public): \(error.localizedDescription, privacy: .public)")
			onProgress?(0.6, .localized("App Store lookup failed — keeping original sinf"))
			return
		}

		guard let adamId = searchResult?.id, !adamId.isEmpty else {
			Logger.misc.info("[\(self._uuid)] \(bundleId, privacy: .public) is not on the App Store")
			onProgress?(0.6, .localized("Not found on the App Store — keeping original sinf"))
			return
		}

		onProgress?(0.65, .localized("Requesting sinf from Apple..."))

		do {
			let session = AppStoreSAPSession()
			let result = try await AppStoreDownloader().purchase(
				adamId: adamId,
				accountInfo: accountInfo,
				sapSession: session
			)
			guard !result.sinfs.isEmpty else {
				Logger.misc.warning("[\(self._uuid)] Ticket carried no sinfs; keeping original")
				onProgress?(0.7, .localized("Apple returned no sinf — keeping original"))
				return
			}
			try AppStoreSinfInjector.writeSinfs(result.sinfs, appDir: embeddedAppURL)
			Logger.misc.info("[\(self._uuid)] Wrote \(result.sinfs.count) fresh sinf(s) into embedded SC_Info/")
			onProgress?(0.75, .localized("Fresh sinf injected"))
		} catch {
			Logger.misc.warning("[\(self._uuid)] SAP sinf fetch failed: \(error.localizedDescription, privacy: .public)")
			onProgress?(0.7, .localized("SAP sinf fetch failed — keeping original sinf"))
		}
	}

	var helperAppURL: URL? { _helperAppURL }

	var helperApp: DecryptHelperApp? {
		guard let url = _helperAppURL else { return nil }
		let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
		return DecryptHelperApp(
			name: info?["CFBundleDisplayName"] as? String ?? "DecryptHelper",
			version: info?["CFBundleShortVersionString"] as? String ?? "1.0",
			identifier: helperBundleId,
			uuid: _uuid,
			bundleURL: url
		)
	}

	func decryptInAppGroup() async throws -> [String] {
		guard let container = Self.appGroupContainer else {
			throw DecryptHandlerError.appGroupUnavailable
		}

		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw DecryptHandlerError.appNotFound
		}

		guard let mainExecutable = Bundle(url: appUrl)?.executableURL?.lastPathComponent else {
			throw DecryptHandlerError.executableNotFound
		}

		let leftovers = (try? _fileManager.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)) ?? []
		for leftover in leftovers where leftover.lastPathComponent.hasPrefix("FeatherDecrypt_") {
			try? _fileManager.removeItem(at: leftover)
		}

		let workDir = container.appendingPathComponent("FeatherDecrypt_\(_uuid)", isDirectory: true)
		defer { try? _fileManager.removeItem(at: workDir) }
		try _fileManager.createDirectoryIfNeeded(at: workDir)

		onProgress?(0.2, .localized("Copying App"))
		let staged = workDir.appendingPathComponent(appUrl.lastPathComponent, isDirectory: true)
		try _fileManager.copyItem(at: appUrl, to: staged)

		await _refreshSinfs(for: staged)

		let binaries = Self.encryptedBinaries(in: staged)
		do {
			try AppStoreSinfInjector.replicateSinfs(appDir: staged, besides: binaries)
		} catch {
			Logger.misc.warning("[\(self._uuid)] sinf replication failed: \(error.localizedDescription, privacy: .public)")
		}

		var decrypted: [(relative: String, output: URL)] = []
		var failures: [String: String] = [:]
		for (index, relative) in binaries.enumerated() {
			onProgress?(0.8 + 0.15 * Double(index) / Double(binaries.count), .localized("Decrypting %@", arguments: relative))
			let input = staged.appendingPathComponent(relative)
			let output = input.appendingPathExtension("fpdec")
			let (rc, message) = Self._decrypt(input, to: output)
			switch rc {
			case 0:
				decrypted.append((relative, output))
			case 6:
				break
			default:
				failures[relative] = message.isEmpty ? "rc=\(rc)" : message
				Logger.misc.error("[\(self._uuid)] \(relative, privacy: .public) failed rc=\(rc): \(message, privacy: .public)")
			}
		}

		if let reason = failures[mainExecutable] {
			throw DecryptHandlerError.decryptionFailed(reason)
		}

		for item in decrypted {
			_ = try _fileManager.replaceItemAt(appUrl.appendingPathComponent(item.relative), withItemAt: item.output)
		}

		Logger.misc.info("[\(self._uuid)] Decrypted \(decrypted.count) binaries in App Group, \(failures.count) failed")
		return Self.encryptedBinaries(in: appUrl)
	}

	func retrieveDecryptedBinary(helperBundleId: String) async throws -> [String] {
		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw DecryptHandlerError.appNotFound
		}

		guard let execURL = Bundle(url: appUrl)?.executableURL else {
			throw DecryptHandlerError.executableNotFound
		}

		let retriever = DecryptResultRetriever()
		let replaced = try await retriever.retrieveAll(
			bundleId: helperBundleId,
			into: appUrl,
			mainExecutable: execURL.lastPathComponent
		)

		Logger.misc.info("[\(self._uuid)] Replaced \(replaced.count) encrypted binaries in: \(appUrl.path)")

		do {
			try retriever.uninstallHelper(bundleId: helperBundleId)
		} catch {
			Logger.misc.warning("[\(self._uuid)] Couldn't remove helper \(helperBundleId, privacy: .public): \(error.localizedDescription, privacy: .public)")
		}

		return Self.encryptedBinaries(in: appUrl)
	}

	func clean() async throws {
		try _fileManager.removeFileIfNeeded(at: _uniqueWorkDir)
	}
}

extension DecryptHandler {

	private func _updateHelperInfoPlist(at helperApp: URL) throws {
		let plistURL = helperApp.appendingPathComponent("Info.plist")

		guard
			let dict = NSDictionary(contentsOf: plistURL)?.mutableCopy() as? NSMutableDictionary
		else {
			Logger.misc.warning("[\(self._uuid)] Could not read helper Info.plist, writing fresh one")
			let fresh: NSDictionary = [
				"CFBundleIdentifier": "thewonderofyou.Feather.DecryptHelper.\(_uuid)",
				"CFBundleDisplayName": "DecryptHelper",
				"CFBundleExecutable": "DecryptHelper",
				"CFBundleName": "DecryptHelper",
				"CFBundleVersion": "1",
				"CFBundleShortVersionString": "1.0",
				"UIFileSharingEnabled": true,
				"UISupportsDocumentBrowser": true,
				"MinimumOSVersion": "16.0",
			]
			fresh.write(to: plistURL, atomically: true)
			return
		}

		dict["CFBundleIdentifier"] = "thewonderofyou.Feather.DecryptHelper.\(_uuid)"
		dict["CFBundleDisplayName"] = "DecryptHelper"
		dict["CFBundleName"] = "DecryptHelper"
		dict["CFBundleExecutable"] = "DecryptHelper"
		dict["UIFileSharingEnabled"] = true
		dict["UISupportsDocumentBrowser"] = true

		dict.removeObject(forKey: "CFBundleURLTypes")
		dict.removeObject(forKey: "UISupportedDevices")

		dict.write(to: plistURL, atomically: true)
		Logger.misc.info("[\(self._uuid)] Updated helper Info.plist with unique identifier")
	}

	private func _signHelper(at helperApp: URL, certificate: CertificatePair?) async throws {
		if let cert = certificate {
			let provisionPath = Storage.shared.getFile(.provision, from: cert)?.path ?? ""
			let p12Path = Storage.shared.getFile(.certificate, from: cert)?.path ?? ""
			let password = cert.password ?? ""

			let success = Zsign.sign(
				appPath: helperApp.path,
				provisionPath: provisionPath,
				p12Path: p12Path,
				p12Password: password,
				entitlementsPath: "",
				removeProvision: false,
				progress: nil
			)

			guard success else {
				throw DecryptHandlerError.decryptionFailed(.localized("Failed to sign DecryptHelper with the selected certificate."))
			}

			Logger.misc.info("[\(self._uuid)] Signed helper with certificate")
		} else {
			let success = Zsign.sign(
				appPath: helperApp.path,
				entitlementsPath: "",
				adhoc: true,
				removeProvision: false
			)

			guard success else {
				throw DecryptHandlerError.decryptionFailed(.localized("Failed to ad-hoc sign DecryptHelper."))
			}

			Logger.misc.info("[\(self._uuid)] Ad-hoc signed helper")
		}
	}

	static let appGroupContainer: URL? = {
		let groups = _profileAppGroups() ?? _signatureAppGroups() ?? []

		let fileManager = FileManager.default
		for group in groups {
			guard let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: group) else { continue }
			let probe = container.appendingPathComponent(".probe-\(UUID().uuidString)", isDirectory: true)
			guard (try? fileManager.createDirectory(at: probe, withIntermediateDirectories: false)) != nil else { continue }
			try? fileManager.removeItem(at: probe)
			return container
		}
		return nil
	}()

	private static let _appGroupsKey = "com.apple.security.application-groups"

	private static func _profileAppGroups() -> [String]? {
		guard
			let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
			let raw = try? Data(contentsOf: url),
			let start = raw.range(of: Data("<?xml".utf8)),
			let end = raw.range(of: Data("</plist>".utf8), options: .backwards),
			start.lowerBound < end.upperBound,
			let profile = try? PropertyListSerialization.propertyList(from: raw[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
			let entitlements = profile["Entitlements"] as? [String: Any],
			let groups = entitlements[_appGroupsKey] as? [String],
			!groups.isEmpty
		else { return nil }
		return groups
	}

	private static func _signatureAppGroups() -> [String]? {
		guard
			let path = Bundle.main.executablePath,
			let data = LCGetMachOEntitlements(path),
			let entitlements = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let groups = entitlements[_appGroupsKey] as? [String],
			!groups.isEmpty
		else { return nil }
		return groups
	}

	static func encryptedBinaries(in appURL: URL) -> [String] {
		let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
		guard let enumerator = FileManager.default.enumerator(at: appURL, includingPropertiesForKeys: keys) else {
			return []
		}

		let basePath = appURL.standardizedFileURL.path + "/"
		var result: [String] = []
		for case let url as URL in enumerator {
			guard
				let values = try? url.resourceValues(forKeys: Set(keys)),
				values.isRegularFile == true, values.isSymbolicLink != true,
				LCMachOIsEncrypted(url.path)
			else { continue }
			let path = url.standardizedFileURL.path
			guard path.hasPrefix(basePath) else { continue }
			result.append(String(path.dropFirst(basePath.count)))
		}
		return result.sorted()
	}

	private static func _decrypt(_ input: URL, to output: URL) -> (rc: Int32, message: String) {
		var buffer = [CChar](repeating: 0, count: 512)
		let rc = input.path.withCString { inPath in
			output.path.withCString { outPath in
				fp_decrypt_run(inPath, outPath, &buffer, buffer.count, nil)
			}
		}
		return (rc, String(cString: buffer))
	}
}

struct DecryptHelperApp: AppInfoPresentable, Identifiable {
	let name: String?
	let version: String?
	let identifier: String?
	let uuid: String?
	let bundleURL: URL
	var date: Date? { nil }
	var icon: String? { nil }
	var source: URL? { nil }
	var isSigned: Bool { true }
	var id: String { uuid ?? bundleURL.path }
}

struct EncryptionSliceInfo {
	let cryptoff: UInt32
	let cryptsize: UInt32
	let cryptid: UInt32
	let cputype: UInt32
	let cpusubtype: UInt32

	var isEncrypted: Bool {
		cryptid != 0
	}
}

enum DecryptHandlerError: Error, LocalizedError {
	case appNotFound
	case executableNotFound
	case notEncrypted
	case templateNotAvailable
	case signingFailed
	case decryptionFailed(String)
	case callbackTimeout
	case installationFailed(String)
	case retrievalFailed(String)
	case appGroupUnavailable

	var errorDescription: String? {
		switch self {
		case .appNotFound:
			return .localized("Unable to locate bundle path.")
		case .executableNotFound:
			return .localized("Unable to locate app executable.")
		case .notEncrypted:
			return .localized("This app is not encrypted.")
		case .templateNotAvailable:
			return .localized("DecryptHelper template is not available.")
		case .signingFailed:
			return .localized("Failed to sign DecryptHelper.")
		case .decryptionFailed(let reason):
			return .localized("Decryption failed: %@", arguments: reason)
		case .callbackTimeout:
			return .localized("Timed out waiting for decryption callback.")
		case .installationFailed(let reason):
			return .localized("Failed to install DecryptHelper: %@", arguments: reason)
		case .retrievalFailed(let reason):
			return .localized("Failed to retrieve decrypted binary: %@", arguments: reason)
		case .appGroupUnavailable:
			return .localized("No App Group available. Sign Feather with a profile that has App Groups, or use DecryptHelper.")
		}
	}
}
