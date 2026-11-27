//
//  AppStoreDownloader.swift
//  Feather
//

import Foundation
import OSLog

struct AppStoreDownloadResult {
	let ipaURL: URL
	let sinfs: [Data]
	let iTunesMetadata: Data?
	let metadata: AppStoreAppMetadata
}

struct AppStoreAppMetadata {
	let bundleId: String
	let name: String
	let version: String
	let adamId: String
}

struct PurchaseResult {
	let downloadURL: URL
	let sinfs: [Data]
	let rawMetadata: [String: Any]
	let metadata: AppStoreAppMetadata
}

class AppStoreDownloader: ObservableObject {
	@Published var progress: Double = 0
	@Published var statusText: String = ""
	@Published var isRenewingSession = false

	private static let _purchaseURL = URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
	private static let _ticketURL = URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct")!

	private static let _failureTokenExpired = "2034"
	private static let _failureSignInRequired = "2042"
	private static let _failureTemporarilyUnavailable = "2059"
	private static let _failureLicenseExists = "5002"
	private static let _failureLicenseNotFound = "9610"
	private static let _failureDeviceVerification = "1008"
	private static let _failureCountryMismatch = "-128"
	private static let _messageSubscriptionRequired = "Subscription Required"
	private static let _messagePasswordChanged = "Your password has changed."

	private let _session: URLSession
	private let _fileManager = FileManager.default

	init() {
		let config = URLSessionConfiguration.default
		config.timeoutIntervalForResource = 3600
		_session = URLSession(configuration: config)
	}

	func purchase(
		adamId: String,
		accountInfo: AppStoreAccountInfo,
		sapSession: AppStoreSAPSession,
		bagConfig: BagConfigCache.BagConfig? = nil
	) async throws -> PurchaseResult {
		await MainActor.run {
			statusText = .localized("Purchasing App...")
			progress = 0.1
		}

		guard let itemId = Int(adamId) else {
			throw AppStoreDownloadError.purchaseFailed(.localized("Invalid App Store item identifier."))
		}
		Logger.misc.info("[AppStoreDownloader] Purchasing adamId=\(adamId)")

		var account = accountInfo
		var sessionRenewed = false
		do {
			try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession, pricing: "STDQ")
		} catch _StoreFailure.temporarilyUnavailable {
			// Arcade titles only sell under the GAME pricing parameter.
			try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession, pricing: "GAME")
		}

		await MainActor.run { progress = 0.2 }

		let result = try await _fetchTicket(itemId: itemId, adamId: adamId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
		await MainActor.run { progress = 0.3 }

		Logger.misc.info("[AppStoreDownloader] Ticket ready for \(result.metadata.bundleId, privacy: .public) \(result.metadata.version, privacy: .public)")
		return result
	}

	func download(
		purchaseResult: PurchaseResult,
		accountInfo: AppStoreAccountInfo,
		onProgress: ((Int64, Int64) -> Void)? = nil
	) async throws -> AppStoreDownloadResult {
		await MainActor.run {
			statusText = .localized("Downloading App...")
			progress = 0.35
		}

		Logger.misc.info("[AppStoreDownloader] Downloading from \(purchaseResult.downloadURL.host ?? "?", privacy: .public)")

		let tempDir = _fileManager.temporaryDirectory
			.appendingPathComponent("FeatherAppStoreDownload_\(UUID().uuidString)", isDirectory: true)
		try _fileManager.createDirectoryIfNeeded(at: tempDir)

		let baseName = purchaseResult.metadata.bundleId.isEmpty
			? purchaseResult.metadata.adamId
			: purchaseResult.metadata.bundleId
		let ipaURL = tempDir.appendingPathComponent("\(baseName).ipa")

		var request = URLRequest(url: purchaseResult.downloadURL)
		request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

		let delegate = onProgress.map(_DownloadProgressDelegate.init)
		let (tempFileURL, response) = try await _session.download(for: request, delegate: delegate)
		guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
			let code = (response as? HTTPURLResponse)?.statusCode ?? -1
			throw AppStoreDownloadError.downloadFailed(.localized("HTTP %@", arguments: "\(code)"))
		}
		try _fileManager.moveItem(at: tempFileURL, to: ipaURL)

		await MainActor.run {
			statusText = .localized("Download Complete")
			progress = 0.85
		}
		Logger.misc.info("[AppStoreDownloader] Downloaded IPA to \(ipaURL.path)")

		return AppStoreDownloadResult(
			ipaURL: ipaURL,
			sinfs: purchaseResult.sinfs,
			iTunesMetadata: _iTunesMetadata(purchaseResult.rawMetadata, email: accountInfo.email),
			metadata: purchaseResult.metadata
		)
	}

	private enum _StoreFailure: Error {
		case temporarilyUnavailable
	}

	private func _acquireLicense(
		itemId: Int,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession,
		pricing: String
	) async throws {
		var storefrontCorrected = false

		while true {
			let body: [String: Any] = [
				"appExtVrsId": "0",
				"hasAskedToFulfillPreorder": "true",
				"buyWithoutAuthorization": "true",
				"hasDoneAgeCheck": "true",
				"guid": AppStoreAuthenticator.deviceGUID(),
				"needDiv": "0",
				"origPage": "Software-\(itemId)",
				"origPageLocation": "Buy",
				"price": "0",
				"pricingParameters": pricing,
				"productType": "C",
				"salableAdamId": itemId,
			]
			let bodyData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

			let plist: [String: Any]
			do {
				let response = try await sapSession.postStoreRequest(
					[UInt8](bodyData),
					url: Self._purchaseURL,
					accountInfo: account,
					includeStoreFront: true
				)
				plist = try Self._plist(Data(response), step: "buyProduct")
			} catch AppStoreSAPError.httpError(500) {
				Logger.misc.info("[AppStoreDownloader] buyProduct HTTP 500, license already owned")
				return
			}

			if !storefrontCorrected, let storefront = Self._correctedStorefront(plist, current: account.storeFront) {
				Logger.misc.info("[AppStoreDownloader] storefront corrected to \(storefront, privacy: .public)")
				account = account.with(storeFront: storefront)
				try? AppStoreKeychain.save(account)
				storefrontCorrected = true
				continue
			}

			let failureType = plist["failureType"] as? String ?? ""
			let message = plist["customerMessage"] as? String ?? ""
			Logger.misc.info("[AppStoreDownloader] buyProduct failureType=\(failureType, privacy: .public) jingleDocType=\(plist["jingleDocType"] as? String ?? "", privacy: .public) keys=\(plist.keys.sorted().joined(separator: ","), privacy: .public)")

			if failureType == Self._failureTemporarilyUnavailable { throw _StoreFailure.temporarilyUnavailable }
			if message == Self._messageSubscriptionRequired {
				throw AppStoreDownloadError.purchaseFailed(.localized("This app needs an active subscription (for example Apple Arcade)."))
			}
			if Self._isSessionExpired(failureType: failureType, message: message) {
				account = try await _renewSession(account, failureType: failureType, message: message, renewed: &sessionRenewed)
				continue
			}
			if failureType == Self._failureLicenseExists { return }

			if plist["jingleDocType"] as? String == "buyProductFailure", Self._isTermsAction(plist) {
				throw AppStoreDownloadError.purchaseFailed(.localized("Apple needs you to accept the latest App Store terms. Open the App Store on a device signed in with this Apple ID, accept them, then try again."))
			}
			if !failureType.isEmpty {
				throw AppStoreDownloadError.purchaseFailed(message.isEmpty
					? .localized("The App Store rejected the purchase (failure %@).", arguments: failureType)
					: message)
			}
			guard plist["jingleDocType"] as? String == "purchaseSuccess", (plist["status"] as? Int ?? 0) == 0 else {
				throw AppStoreDownloadError.purchaseFailed(message.isEmpty
					? .localized("The App Store didn't grant a license for this app.")
					: message)
			}
			return
		}
	}

	private func _fetchTicket(
		itemId: Int,
		adamId: String,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession
	) async throws -> PurchaseResult {
		let guid = AppStoreAuthenticator.deviceGUID()
		let body: [String: Any] = [
			"creditDisplay": "",
			"guid": guid,
			"salableAdamId": itemId,
			"serialNumber": "0",
		]
		let bodyData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

		var components = URLComponents(url: Self._ticketURL, resolvingAgainstBaseURL: false)!
		components.queryItems = [URLQueryItem(name: "guid", value: guid)]

		var plist: [String: Any]
		var failureType: String
		var message: String
		while true {
			let response = try await sapSession.postStoreRequest(
				[UInt8](bodyData),
				url: components.url!,
				accountInfo: account,
				includeStoreFront: true
			)
			plist = try Self._plist(Data(response), step: "volumeStoreDownloadProduct")
			failureType = plist["failureType"] as? String ?? ""
			message = plist["customerMessage"] as? String ?? ""

			guard Self._isSessionExpired(failureType: failureType, message: message) else { break }
			account = try await _renewSession(account, failureType: failureType, message: message, renewed: &sessionRenewed)
		}

		let items = plist["songList"] as? [[String: Any]] ?? []
		Logger.misc.info("[AppStoreDownloader] ticket failureType=\(failureType, privacy: .public) items=\(items.count) keys=\(plist.keys.sorted().joined(separator: ","), privacy: .public)")

		if failureType == Self._failureLicenseExists {
			Logger.misc.error("[AppStoreDownloader] ticket failureType=5002 message=\(message, privacy: .public)")
			throw AppStoreDownloadError.purchaseFailed(Self._expiredMessage(failureType: failureType))
		}
		if failureType == Self._failureLicenseNotFound {
			throw AppStoreDownloadError.purchaseFailed(.localized("This Apple ID doesn't own a license for this app."))
		}
		if !message.isEmpty, !failureType.isEmpty || items.isEmpty {
			throw AppStoreDownloadError.purchaseFailed(message)
		}
		if !failureType.isEmpty {
			throw AppStoreDownloadError.purchaseFailed(.localized("The App Store rejected the download (failure %@).", arguments: failureType))
		}
		guard let item = items.first else {
			throw AppStoreDownloadError.purchaseFailed(.localized("No download items in purchase response."))
		}

		guard let urlString = item["URL"] as? String, let downloadURL = URL(string: urlString) else {
			throw AppStoreDownloadError.purchaseFailed(.localized("No download URL in purchase response."))
		}

		let meta = item["metadata"] as? [String: Any] ?? [:]
		let bundleId = meta["softwareVersionBundleId"] as? String ?? ""
		let name = meta["itemName"] as? String ?? meta["bundleDisplayName"] as? String ?? ""
		let version = (meta["bundleShortVersionString"]).map { "\($0)" } ?? ""

		let sinfs = (item["sinfs"] as? [[String: Any]] ?? []).compactMap { $0["sinf"] as? Data }

		return PurchaseResult(
			downloadURL: downloadURL,
			sinfs: sinfs,
			rawMetadata: meta,
			metadata: AppStoreAppMetadata(bundleId: bundleId, name: name, version: version, adamId: adamId)
		)
	}

	private static func _plist(_ data: Data, step: String) throws -> [String: Any] {
		guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
			let preview = String(data: data.prefix(300), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.error("[AppStoreDownloader] \(step, privacy: .public) non-plist: \(preview, privacy: .public)")
			throw AppStoreDownloadError.purchaseFailed(.localized("Cannot parse purchase response."))
		}
		return plist
	}

	private static func _isSessionExpired(failureType: String, message: String) -> Bool {
		let expired = [_failureTokenExpired, _failureSignInRequired, _failureDeviceVerification]
		return expired.contains(failureType) || message == _messagePasswordChanged
	}

	private func _renewSession(
		_ account: AppStoreAccountInfo,
		failureType: String,
		message: String,
		renewed: inout Bool
	) async throws -> AppStoreAccountInfo {
		let alreadyRenewed = renewed
		Logger.misc.error("[AppStoreDownloader] session expired: failureType=\(failureType, privacy: .public) message=\(message, privacy: .public) renewed=\(alreadyRenewed, privacy: .public)")
		guard !alreadyRenewed else {
			throw AppStoreDownloadError.purchaseFailed(Self._expiredMessage(failureType: failureType))
		}
		renewed = true

		await MainActor.run {
			statusText = .localized("Renewing App Store session...")
			isRenewingSession = true
		}
		do {
			let refreshed = try await AppStoreReauthenticator.shared.refreshedAccount(replacing: account)
			await MainActor.run { isRenewingSession = false }
			Logger.misc.info("[AppStoreDownloader] session renewed; retrying")
			return refreshed
		} catch {
			await MainActor.run { isRenewingSession = false }
			throw Self._renewalError(error, failureType: failureType)
		}
	}

	private static func _renewalError(_ error: Error, failureType: String) -> Error {
		switch error {
		case AppStoreReauthError.verificationCodeRequired:
			return AppStoreDownloadError.verificationCodeRequired
		case is CancellationError:
			return CancellationError()
		default:
			Logger.misc.error("[AppStoreDownloader] session renewal failed: \(error.localizedDescription, privacy: .public)")
			return AppStoreDownloadError.purchaseFailed(_expiredMessage(failureType: failureType))
		}
	}

	private static func _expiredMessage(failureType: String) -> String {
		.localized("Your App Store session has expired. Sign in again in Settings. (failure %@)", arguments: failureType.isEmpty ? "password changed" : failureType)
	}

	private static func _correctedStorefront(_ plist: [String: Any], current: String) -> String? {
		guard
			plist["failureType"] as? String == _failureCountryMismatch,
			(plist["metrics"] as? [String: Any])?["dialogId"] as? String == "MZCommerce.CountryMismatch",
			let action = ((plist["dialog"] as? [String: Any])?["okButtonAction"] as? [String: Any]),
			action["kind"] as? String == "Goto",
			let url = (action["url"] as? String).flatMap(URLComponents.init(string:)),
			url.scheme == "https", url.host == "itunes.apple.com",
			url.path == "/WebObjects/MZStore.woa/wa/resetAndRedirect",
			let dsf = url.queryItems?.first(where: { $0.name == "dsf" })?.value,
			let number = UInt32(dsf), number > 0
		else { return nil }

		let trimmed = current.trimmingCharacters(in: .whitespaces)
		let previous = String(trimmed.prefix { $0.isNumber })
		guard dsf != previous else { return nil }
		return dsf + trimmed.dropFirst(previous.count)
	}

	private static func _isTermsAction(_ plist: [String: Any]) -> Bool {
		guard
			let action = plist["action"] as? [String: Any],
			action["kind"] as? String == "Goto",
			let url = action["url"] as? String
		else { return false }
		return url.localizedCaseInsensitiveContains("terms")
	}

	private func _iTunesMetadata(_ metadata: [String: Any], email: String) -> Data? {
		guard !metadata.isEmpty else { return nil }
		var plist = metadata
		plist["apple-id"] = email
		plist["userName"] = email
		return try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
	}
}

private final class _DownloadProgressDelegate: NSObject, URLSessionTaskDelegate {
	private let _onProgress: (Int64, Int64) -> Void
	private let _lock = NSLock()
	private var _observation: NSKeyValueObservation?
	private var _lastPercent = -1

	init(_ onProgress: @escaping (Int64, Int64) -> Void) {
		_onProgress = onProgress
	}

	func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
		_observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
			self?._report(task.countOfBytesReceived, task.countOfBytesExpectedToReceive)
		}
	}

	private func _report(_ received: Int64, _ expected: Int64) {
		let percent = expected > 0 ? Int(received * 100 / expected) : Int(received >> 22)
		_lock.lock()
		guard percent != _lastPercent else {
			_lock.unlock()
			return
		}
		_lastPercent = percent
		_lock.unlock()
		_onProgress(received, expected)
	}
}

private extension AppStoreAccountInfo {
	func with(storeFront: String) -> AppStoreAccountInfo {
		AppStoreAccountInfo(
			dsid: dsid,
			token: token,
			storeFront: storeFront,
			email: email,
			passwordToken: passwordToken,
			dsPersonId: dsPersonId,
			pod: pod,
			anisetteHeaders: anisetteHeaders
		)
	}
}

enum AppStoreDownloadError: Error, LocalizedError {
	case purchaseFailed(String)
	case downloadFailed(String)
	case verificationCodeRequired
	case cancelled

	var errorDescription: String? {
		switch self {
		case .purchaseFailed(let reason):
			return .localized("Purchase failed: %@", arguments: reason)
		case .downloadFailed(let reason):
			return .localized("Download failed: %@", arguments: reason)
		case .verificationCodeRequired:
			return .localized("Apple needs a verification code to renew your App Store session. Sign in again in Settings.")
		case .cancelled:
			return .localized("Download was cancelled.")
		}
	}
}
