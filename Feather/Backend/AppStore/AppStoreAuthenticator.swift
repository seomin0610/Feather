//
//  AppStoreAuthenticator.swift
//  Feather
//

import Foundation
import OSLog
import Security

#if canImport(UIKit)
import UIKit
#endif

final class AppStoreAuthenticator: NSObject {

	private static let _authPath = "/WebObjects/MZFinance.woa/wa/authenticate"
	private static let _defaultEndpoint = "https://buy.itunes.apple.com" + _authPath
	private static let _defaultStoreFront = "143441-1,29"
	private static let _maxAttempts = 4
	private static let _maxTransientSends = 6
	private static let _transientDelays: [UInt64] = [10, 20, 30, 30, 30]
	private static let _maxRetryAfter: UInt64 = 30
	private static let _maxRedirects = 4

	private static let _failureInvalidCredentials = "-5000"
	private static let _messageBadLogin = "MZFinance.BadLogin.Configurator_message"
	private static let _messageAccountDisabled = "Your account is disabled."

	private var _session: URLSession

	override init() {
		self._session = Self._makeSession()
		super.init()
	}

	deinit {
		_session.finishTasksAndInvalidate()
	}

	private static func _makeSession() -> URLSession {
		let config = URLSessionConfiguration.ephemeral
		config.timeoutIntervalForRequest = 30
		config.httpCookieStorage = .shared
		config.httpCookieAcceptPolicy = .always
		// redirects by hand: the body has to be re-signed for the pod, URLSession won't do it
		return URLSession(configuration: config, delegate: _NoRedirectDelegate(), delegateQueue: nil)
	}

	private func _resetConnection() {
		_session.finishTasksAndInvalidate()
		_session = Self._makeSession()
	}

	struct Result {
		let passwordToken: String
		let dsPersonId: String
		let storeFront: String
		let pod: String
	}

	func authenticate(
		email: String,
		password: String,
		authCode: String? = nil,
		anisetteHeaders: [String: String]
	) async throws -> Result {
		let guid = Self.deviceGUID()
		let bag = try? await BagConfigCache.shared.getBagConfig(guid: guid)
		let signer = try await _makeSigner(bag: bag, guid: guid)
		defer { signer.close() }

		var endpoint = bag?.url(forKey: "authenticateAccount") ?? URL(string: Self._defaultEndpoint)!
		if !Self._isAuthEndpoint(endpoint) {
			endpoint = URL(string: Self._defaultEndpoint)!
		}

		let code = authCode?.replacingOccurrences(of: " ", with: "") ?? ""
		var useCode = false
		var redirects = 0

		var attempt = 1
		while attempt <= Self._maxAttempts {
			defer { attempt += 1 }
			let (plist, http) = try await _sendUntilPlist(
				to: &endpoint,
				redirects: &redirects,
				email: email,
				password: useCode ? password + code : password,
				attempt: attempt,
				guid: guid,
				anisetteHeaders: anisetteHeaders,
				signer: signer
			)

			let failureType = plist["failureType"] as? String ?? ""
			let message = plist["customerMessage"] as? String ?? ""

			if failureType == Self._failureInvalidCredentials, attempt == 1 {
				continue
			}
			if failureType.isEmpty, message == Self._messageBadLogin {
				if !useCode, !code.isEmpty {
					useCode = true
					continue
				}
				throw code.isEmpty
					? AppStoreLoginError.verificationCodeRequired
					: AppStoreLoginError.verificationCodeRejected
			}
			if message == Self._messageAccountDisabled {
				throw AppStoreLoginError.unknownError(message: .localized("This Apple ID is disabled."))
			}
			if !failureType.isEmpty {
				Logger.misc.error("[AppStoreAuth] failureType=\(failureType, privacy: .public)")
				throw AppStoreLoginError.unknownError(message: message.isEmpty
					? .localized("iTunes rejected the sign-in (failure %@).", arguments: failureType)
					: message)
			}
			return try Self._result(from: plist, http: http)
		}

		throw AppStoreLoginError.unknownError(message: .localized("iTunes rejected the sign-in (failure %@).", arguments: Self._failureInvalidCredentials))
	}

	private func _sendUntilPlist(
		to endpoint: inout URL,
		redirects: inout Int,
		email: String,
		password: String,
		attempt: Int,
		guid: String,
		anisetteHeaders: [String: String],
		signer: AppStoreActionSigner
	) async throws -> (plist: [String: Any], http: HTTPURLResponse) {
		var transientSends = 0
		while true {
			let response = try await _send(
				to: endpoint,
				email: email,
				password: password,
				attempt: attempt,
				guid: guid,
				anisetteHeaders: anisetteHeaders,
				signer: signer
			)

			switch response.outcome {
			case .redirect(let location):
				redirects += 1
				guard redirects <= Self._maxRedirects else {
					throw AppStoreLoginError.unknownError(message: .localized("iTunes redirected the sign-in somewhere unexpected."))
				}
				Logger.misc.info("[AppStoreAuth] redirected to \(location.host ?? "?", privacy: .public)")
				endpoint = location
			case .retry:
				transientSends += 1
				guard transientSends < Self._maxTransientSends else {
					throw AppStoreLoginError.unknownError(message: .localized("Apple is temporarily limiting App Store sign-in requests. Wait a few minutes and try again, or switch networks."))
				}
				let delay = try Self._retryDelay(after: transientSends, response: response.http)
				Logger.misc.info("[AppStoreAuth] front end turned the request away (HTTP \(response.http.statusCode, privacy: .public)); retrying in \(delay)s")
				try await Task.sleep(nanoseconds: delay * 1_000_000_000)
				_resetConnection()
			case .plist(let plist):
				return (plist, response.http)
			}
		}
	}

	private static func _retryDelay(after sends: Int, response: HTTPURLResponse) throws -> UInt64 {
		if let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) {
			var requested: UInt64?
			if let seconds = UInt64(value) {
				requested = seconds
			} else {
				let formatter = DateFormatter()
				formatter.locale = Locale(identifier: "en_US_POSIX")
				formatter.timeZone = TimeZone(identifier: "GMT")
				formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
				if let date = formatter.date(from: value) {
					requested = UInt64(max(0, date.timeIntervalSinceNow.rounded(.up)))
				}
			}
			if let requested {
				guard requested <= _maxRetryAfter else {
					throw AppStoreLoginError.unknownError(message: .localized("Apple is temporarily limiting App Store sign-in requests. Wait a few minutes and try again, or switch networks."))
				}
				return max(requested, 1)
			}
		}
		return _transientDelays[min(sends, _transientDelays.count) - 1]
	}

	private enum _Outcome {
		case redirect(URL)
		case retry
		case plist([String: Any])
	}

	private func _send(
		to endpoint: URL,
		email: String,
		password: String,
		attempt: Int,
		guid: String,
		anisetteHeaders: [String: String],
		signer: AppStoreActionSigner
	) async throws -> (outcome: _Outcome, http: HTTPURLResponse) {
		let body: [String: Any] = [
			"appleId": email,
			"attempt": String(attempt),
			"guid": guid,
			"password": password,
			"rmp": "0",
			"why": "signIn",
		]
		let bodyData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

		var request = URLRequest(url: endpoint)
		request.httpMethod = "POST"
		request.httpBody = bodyData
		for (key, value) in anisetteHeaders {
			request.setValue(value, forHTTPHeaderField: key)
		}
		request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
		request.setValue("*/*", forHTTPHeaderField: "Accept")
		request.setValue(AppStoreActionSigner.userAgent, forHTTPHeaderField: "User-Agent")
		request.setValue(try signer.signature(for: bodyData), forHTTPHeaderField: "X-Apple-ActionSignature")

		Logger.misc.info("[AppStoreAuth] POST \(endpoint.absoluteString, privacy: .public) attempt \(attempt)")

		let (data, response) = try await _session.data(for: request)
		guard let http = response as? HTTPURLResponse else {
			throw AppStoreLoginError.networkError(underlying: URLError(.badServerResponse))
		}
		Logger.misc.info("[AppStoreAuth] response HTTP \(http.statusCode, privacy: .public), \(data.count) bytes")
		#if DEBUG
		let headerDump = http.allHeaderFields
			.map { key, value in
				let name = "\(key)"
				return name.lowercased() == "set-cookie" ? "\(name): <redacted>" : "\(name): \(value)"
			}
			.sorted()
			.joined(separator: " | ")
		Logger.misc.debug("[AppStoreAuth] response headers: \(headerDump, privacy: .public)")
		if !(200...299).contains(http.statusCode) {
			let preview = String(data: data.prefix(400), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.debug("[AppStoreAuth] response body: \(preview, privacy: .public)")
		}
		#endif

		if [301, 302, 303, 307, 308].contains(http.statusCode) {
			guard let location = http.value(forHTTPHeaderField: "Location") else {
				Logger.misc.error("[AppStoreAuth] HTTP \(http.statusCode) without Location (throttled)")
				return (.retry, http)
			}
			guard
				let url = URL(string: location, relativeTo: endpoint)?.absoluteURL,
				Self._isAuthEndpoint(url)
			else {
				let host = URL(string: location, relativeTo: endpoint)?.host ?? "?"
				Logger.misc.error("[AppStoreAuth] refusing redirect to \(host, privacy: .public)")
				throw AppStoreLoginError.unknownError(message: .localized("iTunes redirected the sign-in somewhere unexpected."))
			}
			return (.redirect(url), http)
		}

		let isPlist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any]
		if !isPlist, [204, 403, 404, 429, 500, 502, 503].contains(http.statusCode) {
			return (.retry, http)
		}

		guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
			let preview = String(data: data.prefix(400), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.error("[AppStoreAuth] HTTP \(http.statusCode) non-plist body: \(preview, privacy: .public)")
			guard (200...299).contains(http.statusCode) else {
				throw AppStoreLoginError.httpError(statusCode: http.statusCode)
			}
			throw AppStoreLoginError.unknownError(message: .localized("Invalid response from iTunes authenticate."))
		}
		return (.plist(plist), http)
	}

	private func _makeSigner(bag: BagConfigCache.BagConfig?, guid: String) async throws -> AppStoreActionSigner {
		let config = AppStoreActionSigner.Config(
			setupURL: bag?.url(forKey: "sign-sap-setup")
				?? URL(string: "https://fpinit.itunes.apple.com/v1/signSapSetup/legacy")!,
			certificateURL: bag?.url(forKey: "sign-sap-setup-cert")
				?? URL(string: "https://s.mzstatic.com/sap/setupCert.plist")!,
			version: (bag?.raw["sign-sap-version"] as? String).flatMap(UInt32.init) ?? 200
		)
		do {
			return try await AppStoreActionSigner.make(config: config, hardwareID: Self._hardwareID(guid))
		} catch SAPMachineManager.MachineError.assetsMissing {
			throw AppStoreLoginError.unknownError(message: .localized("Download the SAP assets in App Store settings before signing in."))
		} catch {
			Logger.misc.error("[AppStoreAuth] SAP setup failed: \(String(describing: error), privacy: .public)")
			throw AppStoreLoginError.unknownError(message: error.localizedDescription)
		}
	}

	private static func _result(from plist: [String: Any], http: HTTPURLResponse) throws -> Result {
		guard http.statusCode == 200 else {
			throw AppStoreLoginError.httpError(statusCode: http.statusCode)
		}
		guard let passwordToken = plist["passwordToken"] as? String, !passwordToken.isEmpty else {
			throw AppStoreLoginError.unknownError(message: .localized("iTunes response did not include a password token."))
		}
		let dsPersonId = _extractDsPersonId(from: plist)
		guard !dsPersonId.isEmpty else {
			throw AppStoreLoginError.unknownError(message: .localized("iTunes response did not include a dsPersonId."))
		}

		let storeFront =
			(http.value(forHTTPHeaderField: "X-Set-Apple-Store-Front")
				?? plist["storeFront"] as? String
				?? (plist["accountInfo"] as? [String: Any])?["storeFront"] as? String
				?? _defaultStoreFront)

		Logger.misc.info("[AppStoreAuth] authenticated dsPersonId=\(dsPersonId, privacy: .private) storeFront=\(storeFront, privacy: .public)")
		let pod = http.value(forHTTPHeaderField: "pod")?.trimmingCharacters(in: .whitespaces) ?? ""
		return Result(passwordToken: passwordToken, dsPersonId: dsPersonId, storeFront: storeFront, pod: pod)
	}

	/// passwordToken is bound to this GUID, so it's pinned in the Keychain (identifierForVendor changes on re-sign)
	static func deviceGUID() -> String {
		_guidLock.lock()
		defer { _guidLock.unlock() }
		if let stored = _loadStoredGUID() {
			return stored
		}
		let guid = _makeGUID()
		_storeGUID(guid)
		return guid
	}

	private static let _guidLock = NSLock()
	private static let _guidService = "com.feather.appstore.guid"
	private static let _guidAccount = "deviceGUID"

	private static var _guidQuery: [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _guidService,
			kSecAttrAccount as String: _guidAccount,
		]
	}

	private static func _loadStoredGUID() -> String? {
		var query = _guidQuery
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		guard
			SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
			let data = result as? Data,
			let guid = String(data: data, encoding: .utf8),
			guid.count == 12, guid.allSatisfy(\.isHexDigit)
		else {
			return nil
		}
		return guid
	}

	private static func _storeGUID(_ guid: String) {
		SecItemDelete(_guidQuery as CFDictionary)
		var attributes = _guidQuery
		attributes[kSecValueData as String] = Data(guid.utf8)
		attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		let status = SecItemAdd(attributes as CFDictionary, nil)
		if status != errSecSuccess {
			Logger.misc.error("AppStore: failed to store device GUID (\(status))")
		}
	}

	private static func _makeGUID() -> String {
		#if canImport(UIKit)
		let base = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
		#else
		let base = UUID().uuidString
		#endif
		let hex = base.filter { $0.isHexDigit }.uppercased()
		if hex.count >= 12 {
			return String(hex.prefix(12))
		}
		return hex.padding(toLength: 12, withPad: "0", startingAt: 0)
	}

	private static func _hardwareID(_ guid: String) -> [UInt8] {
		var bytes: [UInt8] = []
		var index = guid.startIndex
		while let next = guid.index(index, offsetBy: 2, limitedBy: guid.endIndex), index != guid.endIndex {
			if let byte = UInt8(guid[index..<next], radix: 16) { bytes.append(byte) }
			index = next
		}
		return bytes
	}

	private static func _isAuthEndpoint(_ url: URL) -> Bool {
		guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
		let hostOK = host == "buy.itunes.apple.com" || host.hasSuffix("-buy.itunes.apple.com")
		// the bare buy host answers 503 to a trailing slash, so accept it but never add it
		return hostOK && (url.path == _authPath || url.path == _authPath + "/")
	}

	private static func _extractDsPersonId(from plist: [String: Any]) -> String {
		if let s = plist["dsPersonId"] as? String, !s.isEmpty { return s }
		if let n = plist["dsPersonId"] as? NSNumber { return n.stringValue }
		if let acct = plist["accountInfo"] as? [String: Any] {
			if let s = acct["dsPersonId"] as? String, !s.isEmpty { return s }
			if let n = acct["dsPersonId"] as? NSNumber { return n.stringValue }
		}
		return ""
	}
}

private final class _NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
	func urlSession(
		_ session: URLSession,
		task: URLSessionTask,
		willPerformHTTPRedirection response: HTTPURLResponse,
		newRequest request: URLRequest,
		completionHandler: @escaping (URLRequest?) -> Void
	) {
		completionHandler(nil)
	}
}
