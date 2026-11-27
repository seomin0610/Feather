//
//  UpdateManager.swift
//  Feather
//
//  Created by Dominic on 24.05.2026.
//

import AltSourceKit
#if !targetEnvironment(macCatalyst)
import BackgroundTasks
#endif
import CoreData
import Foundation
import NimbleJSON
import UIKit
import UserNotifications

struct AppUpdate: Identifiable, Equatable {
	let id: String
	let localUUID: String
	let localVersion: String?
	let remoteVersion: String
	let appName: String
	let bundleIdentifier: String
	let downloadURL: URL
	let sourceURL: URL
	let sourceProvenance: SourceAppProvenance?
	let isSigned: Bool
	let releaseNotes: String?
	let versionDate: Date?
	let size: Int64?
	var githubOrigin: GitHubAppOrigin? = nil

	static let downloadIDPrefix = "FeatherManualDownload_Update_"

	var downloadID: String {
		"\(Self.downloadIDPrefix)\(localUUID)"
	}
}

/// A newer release of Feather itself, installed through the signer server since it can't update itself.
struct FeatherUpdate: Equatable {
	let localVersion: String?
	let remoteVersion: String
	let downloadURL: URL
	let releaseNotes: String?
	let versionDate: Date?
	let size: Int64?
	let sourceProvenance: SourceAppProvenance

	static let repositoryURL = URL(string: "https://raw.githubusercontent.com/seomin0610/Feather/main/app-repo.json")!
	static let downloadID = "\(AppUpdate.downloadIDPrefix)Feather"
}

@MainActor
final class UpdateManager: ObservableObject {
	static let shared = UpdateManager()
	
	typealias RepositoryDataHandler = Result<ASRepository, Error>
	
	@Published private(set) var updates: [String: AppUpdate] = [:]
	@Published private(set) var isChecking = false
	@Published private(set) var lastCheckedDate: Date?
	@Published private(set) var featherUpdate: FeatherUpdate?
	
	private let _dataService = NBFetchService()
	
	private init() {}
	
	func update(for app: AppInfoPresentable) -> AppUpdate? {
		guard let uuid = app.uuid else { return nil }
		return updates[uuid]
	}

	/// One update per app, preferring unsigned copies since those can be signed again after downloading.
	var pendingUpdates: [AppUpdate] {
		var seen = Set<String>()
		return updates.values
			.sorted { ($0.isSigned ? 1 : 0, $0.localUUID) < ($1.isSigned ? 1 : 0, $1.localUUID) }
			.filter { seen.insert($0.bundleIdentifier).inserted }
			.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
	}

	func checkForUpdatesIfNeeded(interval: TimeInterval = 60 * 30) async {
		if let lastCheckedDate, Date().timeIntervalSince(lastCheckedDate) < interval {
			return
		}

		let context = Storage.shared.context
		let signedRequest: NSFetchRequest<Signed> = Signed.fetchRequest()
		let importedRequest: NSFetchRequest<Imported> = Imported.fetchRequest()
		let localApps: [AppInfoPresentable] =
			((try? context.fetch(signedRequest)) ?? []) +
			((try? context.fetch(importedRequest)) ?? [])

		await checkForUpdates(
			sources: Storage.shared.getSources(),
			localApps: localApps
		)
	}

	func startUpdate(_ update: AppUpdate) {
		if let origin = update.githubOrigin {
			_ = DownloadManager.shared.startDownload(
				from: update.downloadURL,
				id: update.downloadID,
				githubOrigin: origin
			)
			return
		}

		_ = DownloadManager.shared.startDownload(
			from: update.downloadURL,
			id: update.downloadID,
			sourceProvenance: update.sourceProvenance
		)
	}

	/// Matches by URL too, so every library row for the same update reflects one shared download.
	func download(for update: AppUpdate) -> Download? {
		DownloadManager.shared.downloads.first {
			$0.id == update.downloadID || $0.url == update.downloadURL
		}
	}

	/// Feather goes last, since installing it replaces the running app.
	func updateAll() {
		for update in pendingUpdates where download(for: update) == nil {
			startUpdate(update)
		}
		if let featherUpdate, download(for: featherUpdate) == nil {
			startFeatherUpdate(featherUpdate)
		}
	}

	func updateCount(showingAppUpdates: Bool) -> Int {
		(showingAppUpdates ? pendingUpdates.count : 0) + (featherUpdate == nil ? 0 : 1)
	}

	func download(for update: FeatherUpdate) -> Download? {
		DownloadManager.shared.downloads.first {
			$0.id == FeatherUpdate.downloadID || $0.url == update.downloadURL
		}
	}

	func startFeatherUpdate(_ update: FeatherUpdate) {
		_ = DownloadManager.shared.startDownload(
			from: update.downloadURL,
			id: FeatherUpdate.downloadID,
			sourceProvenance: update.sourceProvenance
		)
	}

	static let deleteAfterSelfUpdateKey = "Feather.deleteSelfUpdateFromLibrary"
	private static let _lastLaunchedVersionKey = "Feather.selfUpdate.lastLaunchedVersion"
	private static let _legacySelfUpdateFromVersionKey = "Feather.selfUpdate.fromVersion"
	private var _isCleaningUpAfterSelfUpdate = false

	private var _runningVersion: String? {
		Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
	}

	func cleanUpAfterSelfUpdateIfNeeded() async {
		let defaults = UserDefaults.standard
		guard let runningVersion = _runningVersion, !_isCleaningUpAfterSelfUpdate else { return }

		let lastVersion = defaults.string(forKey: Self._lastLaunchedVersionKey)
			?? defaults.string(forKey: Self._legacySelfUpdateFromVersionKey)

		func finish() {
			defaults.set(runningVersion, forKey: Self._lastLaunchedVersionKey)
			defaults.removeObject(forKey: Self._legacySelfUpdateFromVersionKey)
		}

		guard let lastVersion, lastVersion != runningVersion else {
			finish()
			return
		}

		_isCleaningUpAfterSelfUpdate = true
		defer { _isCleaningUpAfterSelfUpdate = false }

		let apps = _featherCopiesInLibrary()
		guard !apps.isEmpty else {
			finish()
			return
		}

		var shouldDelete = defaults.object(forKey: Self.deleteAfterSelfUpdateKey) as? Bool
		if shouldDelete == nil {
			guard let answer = await _askToDeleteSelfUpdate() else { return }
			shouldDelete = answer
			defaults.set(answer, forKey: Self.deleteAfterSelfUpdateKey)
		}

		finish()
		guard shouldDelete == true else { return }
		apps.forEach(Storage.shared.deleteApp(for:))
	}

	private func _featherCopiesInLibrary() -> [AppInfoPresentable] {
		let repositoryURL = _normalizedSourceURL(FeatherUpdate.repositoryURL)
		let uuids = Set(Storage.shared.getSourceMetadata().compactMap { metadata -> String? in
			guard
				let url = metadata.sourceRepositoryURL,
				_normalizedSourceURL(url) == repositoryURL
			else {
				return nil
			}
			return metadata.appUUID
		})
		let identifier = Bundle.main.bundleIdentifier ?? ""
		let predicate = NSPredicate(format: "uuid IN %@ OR identifier == %@", uuids, identifier)

		let context = Storage.shared.context
		let signedRequest: NSFetchRequest<Signed> = Signed.fetchRequest()
		signedRequest.predicate = predicate
		let importedRequest: NSFetchRequest<Imported> = Imported.fetchRequest()
		importedRequest.predicate = predicate
		return ((try? context.fetch(signedRequest)) ?? []) + ((try? context.fetch(importedRequest)) ?? [])
	}

	private func _askToDeleteSelfUpdate() async -> Bool? {
		var presenter: UIViewController?
		for _ in 0..<20 {
			if
				UIApplication.shared.applicationState == .active,
				let top = UIApplication.topViewController(),
				!(top is UIAlertController),
				top.transitionCoordinator == nil,
				!top.isBeingPresented,
				!top.isBeingDismissed
			{
				presenter = top
				break
			}
			try? await Task.sleep(nanoseconds: 500_000_000)
		}
		guard let presenter else { return nil }

		return await withCheckedContinuation { continuation in
			var didResume = false
			func resume(_ value: Bool?) {
				guard !didResume else { return }
				didResume = true
				continuation.resume(returning: value)
			}

			let alert = UIAlertController(
				title: .localized("Delete Feather from Library?"),
				message: .localized("Feather was updated. Its copies in your library can be deleted after every update. You can change this later in Archive & Compression settings."),
				preferredStyle: .alert
			)
			alert.addAction(UIAlertAction(title: .localized("Keep"), style: .cancel) { _ in resume(false) })
			alert.addAction(UIAlertAction(title: .localized("Delete"), style: .destructive) { _ in resume(true) })

			presenter.present(alert, animated: true)
			DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
				if alert.presentingViewController == nil { resume(nil) }
			}
		}
	}

	private func _findFeatherUpdate() async -> FeatherUpdate? {
		guard let repository = await _fetchRepository(from: FeatherUpdate.repositoryURL) else {
			return featherUpdate
		}

		let bundleIdentifier = Bundle.main.bundleIdentifier
		let localVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

		guard
			let remoteApp = repository.apps.first(where: { $0.id == bundleIdentifier }) ?? repository.apps.first,
			let remoteVersion = remoteApp.currentVersion,
			let downloadURL = remoteApp.currentDownloadUrl,
			remoteVersion.compare(localVersion ?? "0", options: .numeric) == .orderedDescending,
			let provenance = SourceAppProvenance(
				sourceURL: FeatherUpdate.repositoryURL,
				repository: repository,
				app: remoteApp
			)
		else {
			return nil
		}

		return FeatherUpdate(
			localVersion: localVersion,
			remoteVersion: remoteVersion,
			downloadURL: downloadURL,
			releaseNotes: remoteApp.currentAppVersion?.localizedDescription ?? remoteApp.versionDescription,
			versionDate: remoteApp.currentDate?.date,
			size: remoteApp.currentAppVersion?.size.map { Int64($0) } ?? remoteApp.size,
			sourceProvenance: provenance
		)
	}

	func removeUpdate(for uuid: String?) {
		guard let uuid, updates.removeValue(forKey: uuid) != nil else { return }
		_saveWidgetSnapshot()
	}

	/// Clears updates satisfied by a newly imported version.
	func removeUpdates(sourceAppIdentifier: String, installedVersion: String?) {
		updates = updates.filter {
			!($0.value.bundleIdentifier == sourceAppIdentifier && $0.value.remoteVersion == installedVersion)
		}

		if
			let featherUpdate,
			featherUpdate.sourceProvenance.sourceAppIdentifier == sourceAppIdentifier,
			featherUpdate.remoteVersion == installedVersion
		{
			self.featherUpdate = nil
		}

		_saveWidgetSnapshot()
	}

	private func _saveWidgetSnapshot() {
		let fileManager = FileManager.default
		var apps: [(name: String, bundleURL: URL?, from: String?, to: String)] = pendingUpdates.map { update in
			let directory = update.isSigned ? fileManager.signed(update.localUUID) : fileManager.unsigned(update.localUUID)
			return (update.appName, fileManager.getPath(in: directory, for: "app"), update.localVersion, update.remoteVersion)
		}
		if let featherUpdate {
			apps.insert(("Feather", Bundle.main.bundleURL, featherUpdate.localVersion, featherUpdate.remoteVersion), at: 0)
		}

		UpdateWidgetSnapshot(
			apps: apps.enumerated().map { index, app in
				UpdateWidgetSnapshot.App(
					name: app.name,
					icon: index < UpdateWidgetSnapshot.iconLimit ? _widgetIcon(for: app.bundleURL) : nil,
					localVersion: app.from,
					remoteVersion: app.to
				)
			},
			library: apps.isEmpty ? _widgetLibrary() : nil,
			checkedAt: lastCheckedDate ?? Date(),
			tint: UserDefaults.standard.string(forKey: "Feather.userTintColor")
		).save()
	}

	private func _widgetLibrary() -> [UpdateWidgetSnapshot.App] {
		let context = Storage.shared.context
		let signedRequest: NSFetchRequest<Signed> = Signed.fetchRequest()
		let importedRequest: NSFetchRequest<Imported> = Imported.fetchRequest()
		let local: [AppInfoPresentable] =
			((try? context.fetch(signedRequest)) ?? []) +
			((try? context.fetch(importedRequest)) ?? [])

		var seen = Set<String>()
		return local
			.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
			.filter { seen.insert($0.identifier ?? $0.uuid ?? "").inserted }
			.prefix(UpdateWidgetSnapshot.iconLimit)
			.map { app in
				UpdateWidgetSnapshot.App(
					name: app.name ?? "",
					icon: _widgetIcon(for: Storage.shared.getAppDirectory(for: app)),
					localVersion: app.version
				)
			}
	}

	private func _widgetIcon(for bundleURL: URL?) -> Data? {
		guard let bundleURL, let icon = iconTest(bundleURL) else { return nil }

		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		return UIGraphicsImageRenderer(size: CGSize(width: 132, height: 132), format: format).pngData { _ in
			icon.draw(in: CGRect(x: 0, y: 0, width: 132, height: 132))
		}
	}

	func checkForUpdates(
		sources: [AltSource],
		localApps: [AppInfoPresentable]
	) async {
		guard !isChecking else { return }
		
		isChecking = true
		defer {
			isChecking = false
			lastCheckedDate = Date()
			_saveWidgetSnapshot()
		}
		
		let repositories = await _fetchRepositories(from: sources)
		var found = _findUpdates(repositories: repositories, localApps: localApps)
		for (uuid, update) in await _findGitHubUpdates(localApps: localApps) where found[uuid] == nil {
			found[uuid] = update
		}
		updates = found
		featherUpdate = await _findFeatherUpdate()
		_notifyNewUpdates()
		_notifyNewNews(repositories: repositories)
	}

	static let showAvailableUpdatesKey = "Feather.showAvailableUpdates"
	nonisolated static let notifyUpdatesKey = "Feather.notifyUpdates"
	private static let _notifiedUpdatesKey = "Feather.notifyUpdates.notified"
	private static let _notificationIdentifier = "Feather.updatesAvailable"

	private func _notifyNewUpdates() {
		let defaults = UserDefaults.standard
		var found: [(name: String, key: String)] = pendingUpdates.map {
			($0.appName, "\($0.bundleIdentifier)@\($0.remoteVersion)")
		}
		if let featherUpdate {
			found.insert(("Feather", "Feather@\(featherUpdate.remoteVersion)"), at: 0)
		}

		let notified = defaults.stringArray(forKey: Self._notifiedUpdatesKey) ?? []
		let new = found.filter { !notified.contains($0.key) }
		defaults.set(Array((notified + new.map(\.key)).suffix(200)), forKey: Self._notifiedUpdatesKey)

		guard UIApplication.shared.applicationState != .active else {
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self._notificationIdentifier])
			return
		}
		guard defaults.bool(forKey: Self.notifyUpdatesKey), let first = new.first else { return }

		let content = UNMutableNotificationContent()
		content.title = .localized("Updates Available")
		content.body = new.count == 1
			? .localized("A new version of %@ is available.", arguments: first.name)
			: .localized("%@ and %lld other apps have updates.", arguments: first.name, new.count - 1)
		content.sound = .default
		UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self._notificationIdentifier, content: content, trigger: nil))
	}
	
	private static let _notifiedNewsKey = "Feather.notifyNews.notified"
	private static let _knownNewsSourcesKey = "Feather.notifyNews.sources"

	private func _notifyNewNews(repositories: [(AltSource, ASRepository)]) {
		let defaults = UserDefaults.standard
		let knownSources = Set(defaults.stringArray(forKey: Self._knownNewsSourcesKey) ?? [])
		let notified = defaults.stringArray(forKey: Self._notifiedNewsKey) ?? []
		let notifiedSet = Set(notified)
		let isActive = UIApplication.shared.applicationState == .active

		var seen: [String] = []
		var toPost: [(id: String, source: String, news: ASRepository.News)] = []

		for (source, repository) in repositories {
			guard let sourceKey = source.sourceURL?.absoluteString else { continue }
			let sourceName = repository.name ?? source.name ?? source.sourceURL?.host ?? ""

			for news in repository.news ?? [] {
				let key = "\(sourceKey)#\(news.id)"
				guard !notifiedSet.contains(key) else { continue }
				seen.append(key)
				if news.notify, knownSources.contains(sourceKey), !isActive {
					toPost.append((key, sourceName, news))
				}
			}
		}

		let sourceKeys = repositories.compactMap { $0.0.sourceURL?.absoluteString }
		defaults.set(Array(knownSources.union(sourceKeys)), forKey: Self._knownNewsSourcesKey)
		if !seen.isEmpty {
			defaults.set(Array((notified + seen).suffix(500)), forKey: Self._notifiedNewsKey)
		}

		guard defaults.bool(forKey: Self.notifyUpdatesKey) else { return }

		for item in toPost {
			let content = UNMutableNotificationContent()
			content.title = item.news.title
			content.subtitle = item.source
			content.body = item.news.caption
			content.sound = .default
			UNUserNotificationCenter.current().add(
				UNNotificationRequest(identifier: "Feather.news.\(item.id)", content: content, trigger: nil)
			)
		}
	}

	private func _findGitHubUpdates(localApps: [AppInfoPresentable]) async -> [String: AppUpdate] {
		let origins = GitHubAppOrigins.all()
		let tracked = localApps.compactMap { app -> (AppInfoPresentable, String, GitHubAppOrigin)? in
			guard
				let uuid = app.uuid,
				let identifier = app.identifier,
				let origin = origins[identifier]
			else {
				return nil
			}
			return (app, uuid, origin)
		}
		guard !tracked.isEmpty else { return [:] }

		let repositories = Dictionary(tracked.map { ($0.2.repository.id, $0.2.repository) }, uniquingKeysWith: { a, _ in a })
		var releasesByRepository: [String: [GitHubRelease]] = [:]
		await withTaskGroup(of: (String, [GitHubRelease]?).self) { group in
			for (id, repository) in repositories {
				group.addTask {
					(id, try? await GitHubClient.shared.releases(for: repository))
				}
			}
			for await (id, releases) in group {
				if let releases { releasesByRepository[id] = releases }
			}
		}

		var found: [String: AppUpdate] = [:]
		for (app, uuid, origin) in tracked {
			guard
				let releases = releasesByRepository[origin.repository.id],
				let latest = releases.first(where: { origin.prerelease || !$0.prerelease }),
				latest.tag_name != origin.tag,
				(latest.published_at ?? .distantFuture) > (origin.publishedAt ?? .distantPast),
				let asset = origin.matchingAsset(in: latest),
				let identifier = app.identifier
			else {
				continue
			}

			let remoteOrigin = GitHubAppOrigin(repository: origin.repository, release: latest, asset: asset)
			found[uuid] = AppUpdate(
				id: uuid,
				localUUID: uuid,
				localVersion: origin.displayVersion,
				remoteVersion: remoteOrigin.displayVersion,
				appName: app.name ?? origin.repository.name,
				bundleIdentifier: identifier,
				downloadURL: asset.browser_download_url,
				sourceURL: origin.repository.webURL,
				sourceProvenance: nil,
				isSigned: app.isSigned,
				releaseNotes: latest.body,
				versionDate: latest.published_at,
				size: asset.size,
				githubOrigin: remoteOrigin
			)
		}
		return found
	}

	private func _fetchRepositories(from sources: [AltSource]) async -> [(AltSource, ASRepository)] {
		var repositories: [(AltSource, ASRepository)] = []
		
		for source in sources {
			guard let url = source.sourceURL else {
				continue
			}
			
			guard let repository = await _fetchRepository(from: url) else {
				continue
			}
			
			repositories.append((source, repository))
		}
		
		return repositories
	}
	
	private func _fetchRepository(from url: URL) async -> ASRepository? {
		await withCheckedContinuation { continuation in
			_dataService.fetch(from: url) { (result: RepositoryDataHandler) in
				switch result {
				case .success(let repository):
					continuation.resume(returning: repository)
				case .failure:
					continuation.resume(returning: nil)
				}
			}
		}
	}
	
	private func _findUpdates(
		repositories: [(AltSource, ASRepository)],
		localApps: [AppInfoPresentable]
	) -> [String: AppUpdate] {
		var foundUpdates: [String: AppUpdate] = [:]
		let metadataByUUID = Storage.shared.getSourceMetadata().reduce(into: [String: AppSourceMetadata]()) {
			$0[$1.appUUID] = $1
		}
		let metadataCandidates = localApps.compactMap { app -> SourceMetadataCandidate? in
			guard
				let uuid = app.uuid,
				let metadata = metadataByUUID[uuid]
			else {
				return nil
			}
			return SourceMetadataCandidate(appUUID: uuid, app: app, metadata: metadata)
		}
		
		for localApp in localApps {
			guard let localUUID = localApp.uuid else {
				continue
			}
			
			let sourceAppIdentifier: String
			let sourceAppVersion: String?
			let storedSourceURL: URL
			if let directMetadata = metadataByUUID[localUUID] {
				guard
					let metadataSourceAppIdentifier = directMetadata.sourceAppIdentifier,
					let metadataSourceURL = directMetadata.sourceRepositoryURL
				else {
					continue
				}
				
				sourceAppIdentifier = metadataSourceAppIdentifier
				sourceAppVersion = directMetadata.sourceAppVersion
				storedSourceURL = metadataSourceURL
			} else if let fallback = _fallbackMetadataCandidate(
				for: localApp,
				localUUID: localUUID,
				candidates: metadataCandidates
			) {
				guard
					let metadataSourceAppIdentifier = fallback.metadata.sourceAppIdentifier,
					let metadataSourceURL = fallback.metadata.sourceRepositoryURL
				else {
					continue
				}
				
				sourceAppIdentifier = metadataSourceAppIdentifier
				sourceAppVersion = fallback.metadata.sourceAppVersion
				storedSourceURL = metadataSourceURL
				Storage.shared.copySourceMetadata(
					from: fallback.appUUID,
					to: localUUID,
					kind: localApp.isSigned ? .signed : .imported
				)
			} else if
				let localSourceURL = localApp.source,
				let localIdentifier = localApp.identifier
			{
				sourceAppIdentifier = localIdentifier
				sourceAppVersion = localApp.version
				storedSourceURL = localSourceURL
			} else {
				continue
			}
			
			for (source, repository) in repositories {
				guard let sourceURL = source.sourceURL else {
					continue
				}
				
				guard _matchesStoredRepository(storedSourceURL: storedSourceURL, sourceURL: sourceURL) else {
					continue
				}
				
				guard let remoteApp = repository.apps.first(where: { $0.id == sourceAppIdentifier }) else {
					continue
				}
				
				guard let remoteVersion = remoteApp.currentVersion, !remoteVersion.isEmpty else {
					continue
				}
				
				guard remoteVersion != sourceAppVersion else {
					continue
				}
				
				guard let downloadURL = remoteApp.currentDownloadUrl else {
					continue
				}
				
				guard let provenance = SourceAppProvenance(
					sourceURL: sourceURL,
					repository: repository,
					app: remoteApp
				) else {
					continue
				}
				
				foundUpdates[localUUID] = AppUpdate(
					id: localUUID,
					localUUID: localUUID,
					localVersion: sourceAppVersion ?? localApp.version,
					remoteVersion: remoteVersion,
					appName: remoteApp.currentName,
					bundleIdentifier: sourceAppIdentifier,
					downloadURL: downloadURL,
					sourceURL: sourceURL,
					sourceProvenance: provenance,
					isSigned: localApp.isSigned,
					releaseNotes: remoteApp.currentAppVersion?.localizedDescription ?? remoteApp.versionDescription,
					versionDate: remoteApp.currentDate?.date,
					size: remoteApp.currentAppVersion?.size.map { Int64($0) } ?? remoteApp.size
				)
				break
			}
		}
		
		return foundUpdates
	}
	
	private func _matchesStoredRepository(
		storedSourceURL: URL,
		sourceURL: URL
	) -> Bool {
		_normalizedSourceURL(storedSourceURL) == _normalizedSourceURL(sourceURL)
	}
	
	private func _normalizedSourceURL(_ url: URL) -> String {
		var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
		let scheme = components?.scheme?.lowercased()
		let host = components?.host?.lowercased()
		components?.scheme = scheme
		components?.host = host
		components?.fragment = nil
		
		let normalized = components?.url ?? url
		let absoluteString = normalized.absoluteString
		return absoluteString.hasSuffix("/") ? String(absoluteString.dropLast()) : absoluteString
	}
	
	private func _fallbackMetadataCandidate(
		for localApp: AppInfoPresentable,
		localUUID: String,
		candidates: [SourceMetadataCandidate]
	) -> SourceMetadataCandidate? {
		guard
			localApp.isSigned,
			let localIdentifier = localApp.identifier,
			let localVersion = localApp.version
		else {
			return nil
		}
		
		return candidates.first {
			$0.appUUID != localUUID &&
			!$0.app.isSigned &&
			$0.app.identifier == localIdentifier &&
			$0.app.version == localVersion
		}
	}
}

#if !targetEnvironment(macCatalyst)
extension UpdateManager {
	nonisolated static let backgroundCheckIdentifier = "thewonderofyou.Feather.updateCheck"

	static func setUpUpdateNotifications() {
		let defaults = UserDefaults.standard
		defaults.register(defaults: [notifyUpdatesKey: true])
		guard defaults.bool(forKey: notifyUpdatesKey) else { return }
		guard !LocalCertificateNoticeView.shouldPresent() else { return }

		UNUserNotificationCenter.current().getNotificationSettings { settings in
			switch settings.authorizationStatus {
			case .notDetermined, .denied:
				UserDefaults.standard.set(false, forKey: notifyUpdatesKey)
			default:
				break
			}
		}
	}

	nonisolated static func registerBackgroundCheck() {
		BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundCheckIdentifier, using: .main) { task in
			scheduleBackgroundCheck()

			let work = Task { @MainActor in
				await UpdateManager.shared.checkForUpdatesIfNeeded()
				task.setTaskCompleted(success: true)
			}

			task.expirationHandler = {
				work.cancel()
				task.setTaskCompleted(success: false)
			}
		}

		scheduleBackgroundCheck()
	}

	nonisolated static func scheduleBackgroundCheck() {
		let request = BGAppRefreshTaskRequest(identifier: backgroundCheckIdentifier)
		request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
		try? BGTaskScheduler.shared.submit(request)
	}
}
#endif

private struct SourceMetadataCandidate {
	let appUUID: String
	let app: AppInfoPresentable
	let metadata: AppSourceMetadata
}
