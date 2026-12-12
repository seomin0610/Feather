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
	var md5: String? = nil
	var resumeKey: String? = nil
}

struct AppStoreVersionInfo: Codable, Equatable {
	let version: String
	let releaseDate: Date?
	let fileSize: Int64?
}

struct AppStoreVersionHistory {
	let versionIds: [String]
	let latestId: String?
	let latest: AppStoreVersionInfo?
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
	private static let _failureNotInStorefront = "1010"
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
		versionId: String? = nil,
		storeCountry: String? = nil,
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
		let result: PurchaseResult
		do {
			do {
				result = try await _fetchTicket(itemId: itemId, adamId: adamId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
				Logger.misc.info("[AppStoreDownloader] license already owned; skipped buyProduct")
			} catch _StoreFailure.licenseNotFound {
				Logger.misc.info("[AppStoreDownloader] no license yet; acquiring one")
				try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
				await MainActor.run { progress = 0.2 }
				result = try await _fetchTicketAfterPurchase(itemId: itemId, adamId: adamId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
			}
		} catch _StoreFailure.unavailableInStorefront(let code) {
			throw await Self._storefrontError(code: code, adamId: adamId, account: account, storeCountry: storeCountry)
		}
		await MainActor.run { progress = 0.3 }

		Logger.misc.info("[AppStoreDownloader] Ticket ready for \(result.metadata.bundleId, privacy: .public) \(result.metadata.version, privacy: .public)")
		return result
	}

	func versionHistory(
		adamId: String,
		storeCountry: String? = nil,
		accountInfo: AppStoreAccountInfo,
		sapSession: AppStoreSAPSession
	) async throws -> AppStoreVersionHistory {
		guard let itemId = Int(adamId) else {
			throw AppStoreDownloadError.purchaseFailed(.localized("Invalid App Store item identifier."))
		}

		var account = accountInfo
		var sessionRenewed = false
		let item: [String: Any]
		do {
			do {
				item = try await _ticketItem(itemId: itemId, versionId: nil, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
			} catch _StoreFailure.licenseNotFound {
				try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
				item = try await _ticketItem(itemId: itemId, versionId: nil, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
			}
		} catch _StoreFailure.unavailableInStorefront(let code) {
			throw await Self._storefrontError(code: code, adamId: adamId, account: account, storeCountry: storeCountry)
		}

		let meta = item["metadata"] as? [String: Any] ?? [:]
		let latestId = Self._versionId(meta["softwareVersionExternalIdentifier"])
		var ids: [String] = []
		var seen = Set<String>()
		for value in (meta["softwareVersionExternalIdentifiers"] as? [Any] ?? []).reversed() {
			guard let id = Self._versionId(value), seen.insert(id).inserted else { continue }
			ids.append(id)
		}
		if let latestId, !seen.contains(latestId) {
			ids.insert(latestId, at: 0)
		}
		Logger.misc.info("[AppStoreDownloader] \(ids.count) versions for adamId=\(adamId)")

		return AppStoreVersionHistory(
			versionIds: ids,
			latestId: latestId,
			latest: latestId == nil ? nil : Self._versionInfo(item)
		)
	}

	func versionInfo(
		adamId: String,
		versionId: String,
		accountInfo: AppStoreAccountInfo,
		sapSession: AppStoreSAPSession
	) async throws -> AppStoreVersionInfo? {
		guard let itemId = Int(adamId) else {
			throw AppStoreDownloadError.purchaseFailed(.localized("Invalid App Store item identifier."))
		}

		var account = accountInfo
		var sessionRenewed = false
		let item = try await _ticketItem(itemId: itemId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
		let meta = item["metadata"] as? [String: Any] ?? [:]
		if let returned = Self._versionId(meta["softwareVersionExternalIdentifier"]), returned != versionId {
			return nil
		}
		let info = Self._versionInfo(item)
		return info.version.isEmpty ? nil : info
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

		do {
			try await AppStoreFileDownloader(session: _session).download(
				from: purchaseResult.downloadURL,
				to: ipaURL,
				resumeKey: purchaseResult.resumeKey,
				md5: purchaseResult.md5,
				onProgress: onProgress
			)
		} catch {
			try? _fileManager.removeItem(at: tempDir)
			throw error
		}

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
		case licenseNotFound
		case unavailableInStorefront(String)
	}

	private static func _storefrontError(
		code: String,
		adamId: String,
		account: AppStoreAccountInfo,
		storeCountry: String?
	) async -> Error {
		let accountCountry = account.countryCode?.lowercased()
		let store = storeCountry?.lowercased()
		Logger.misc.info("[AppStoreDownloader] failure \(code, privacy: .public): account=\(accountCountry ?? "?", privacy: .public) store=\(store ?? "?", privacy: .public)")

		if let accountCountry, let store, accountCountry != store {
			return AppStoreDownloadError.regionMismatch(accountCountry: accountCountry, storeCountry: store)
		}
		if let accountCountry {
			do {
				if try await AppStoreSearchService.shared.lookup(adamId: adamId, country: accountCountry) == nil {
					return AppStoreDownloadError.notInAccountRegion(accountCountry: accountCountry)
				}
			} catch {
				Logger.misc.error("[AppStoreDownloader] storefront lookup failed: \(error.localizedDescription, privacy: .public)")
			}
		}
		return AppStoreDownloadError.purchaseFailed(.localized("The App Store can't offer this app to your Apple ID right now (failure %@).", arguments: code))
	}

	private func _acquireLicense(
		itemId: Int,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession
	) async throws {
		do {
			try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession, pricing: "STDQ")
		} catch _StoreFailure.temporarilyUnavailable {
			// Arcade titles only sell under the GAME pricing parameter.
			do {
				try await _acquireLicense(itemId: itemId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession, pricing: "GAME")
			} catch _StoreFailure.temporarilyUnavailable {
				throw _StoreFailure.unavailableInStorefront(Self._failureTemporarilyUnavailable)
			}
		}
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
			if failureType == Self._failureNotInStorefront { throw _StoreFailure.unavailableInStorefront(failureType) }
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

	private func _fetchTicketAfterPurchase(
		itemId: Int,
		adamId: String,
		versionId: String?,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession
	) async throws -> PurchaseResult {
		do {
			return try await _fetchTicket(itemId: itemId, adamId: adamId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
		} catch _StoreFailure.licenseNotFound {
			Logger.misc.info("[AppStoreDownloader] license not visible yet; retrying the ticket")
		}
		try await Task.sleep(nanoseconds: 1_500_000_000)
		do {
			return try await _fetchTicket(itemId: itemId, adamId: adamId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)
		} catch _StoreFailure.licenseNotFound {
			throw AppStoreDownloadError.purchaseFailed(.localized("This Apple ID doesn't own a license for this app."))
		}
	}

	private func _fetchTicket(
		itemId: Int,
		adamId: String,
		versionId: String?,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession
	) async throws -> PurchaseResult {
		let item = try await _ticketItem(itemId: itemId, versionId: versionId, account: &account, sessionRenewed: &sessionRenewed, sapSession: sapSession)

		guard let urlString = item["URL"] as? String, let downloadURL = URL(string: urlString) else {
			throw AppStoreDownloadError.purchaseFailed(.localized("No download URL in purchase response."))
		}

		let meta = item["metadata"] as? [String: Any] ?? [:]
		if let versionId, let returned = Self._versionId(meta["softwareVersionExternalIdentifier"]), returned != versionId {
			Logger.misc.error("[AppStoreDownloader] asked for version \(versionId, privacy: .public), got \(returned, privacy: .public)")
			throw AppStoreDownloadError.purchaseFailed(.localized("Apple didn't return the version you picked. Try another version."))
		}

		let bundleId = meta["softwareVersionBundleId"] as? String ?? ""
		let name = meta["itemName"] as? String ?? meta["bundleDisplayName"] as? String ?? ""
		let version = (meta["bundleShortVersionString"]).map { "\($0)" } ?? ""

		let sinfs = (item["sinfs"] as? [[String: Any]] ?? []).compactMap { $0["sinf"] as? Data }
		let md5 = (item["md5"] as? String).flatMap { Self._isHex($0, length: 32) ? $0.lowercased() : nil }
		let versionKey = Self._versionId(meta["softwareVersionExternalIdentifier"])

		return PurchaseResult(
			downloadURL: downloadURL,
			sinfs: sinfs,
			rawMetadata: meta,
			metadata: AppStoreAppMetadata(bundleId: bundleId, name: name, version: version, adamId: adamId),
			md5: md5,
			resumeKey: md5 ?? versionKey.map { "\(itemId)-\($0)" }
		)
	}

	private func _ticketItem(
		itemId: Int,
		versionId: String?,
		account: inout AppStoreAccountInfo,
		sessionRenewed: inout Bool,
		sapSession: AppStoreSAPSession
	) async throws -> [String: Any] {
		let guid = AppStoreAuthenticator.deviceGUID()
		var body: [String: Any] = [
			"creditDisplay": "",
			"guid": guid,
			"salableAdamId": itemId,
			"serialNumber": "0",
		]
		if let versionId {
			body["externalVersionId"] = versionId
		}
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
			throw _StoreFailure.licenseNotFound
		}
		if failureType == Self._failureTemporarilyUnavailable || failureType == Self._failureNotInStorefront {
			throw _StoreFailure.unavailableInStorefront(failureType)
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
		return item
	}

	private static func _isHex(_ text: String, length: Int) -> Bool {
		text.count == length && text.allSatisfy(\.isHexDigit)
	}

	private static func _versionId(_ value: Any?) -> String? {
		guard let value else { return nil }
		let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
		guard let number = UInt64(text), number > 0 else { return nil }
		return text
	}

	private static func _versionInfo(_ item: [String: Any]) -> AppStoreVersionInfo {
		let meta = item["metadata"] as? [String: Any] ?? [:]
		func text(_ key: String) -> String {
			meta[key].map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
		}
		let short = text("bundleShortVersionString")
		let releaseDate: Date?
		switch meta["releaseDate"] {
		case let date as Date:
			releaseDate = date
		case let string as String:
			releaseDate = ISO8601DateFormatter().date(from: string)
		default:
			releaseDate = nil
		}
		let fileSize = ((item["asset-info"] as? [String: Any])?["file-size"] as? NSNumber)?.int64Value
		return AppStoreVersionInfo(
			version: short.isEmpty ? text("bundleVersion") : short,
			releaseDate: releaseDate,
			fileSize: fileSize.flatMap { $0 > 0 ? $0 : nil }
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
	case regionMismatch(accountCountry: String, storeCountry: String)
	case notInAccountRegion(accountCountry: String)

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
		case .regionMismatch(let accountCountry, let storeCountry):
			return .localized(
				"This app is from the %1$@ App Store, but your Apple ID is from %2$@. Download it with an Apple ID from %1$@.",
				arguments: AppStoreStorefront.countryName(for: storeCountry),
				AppStoreStorefront.countryName(for: accountCountry)
			)
		case .notInAccountRegion(let accountCountry):
			return .localized(
				"This app isn't sold in the %@ App Store your Apple ID uses. Download it with an Apple ID from a country that sells it.",
				arguments: AppStoreStorefront.countryName(for: accountCountry)
			)
		}
	}
}
