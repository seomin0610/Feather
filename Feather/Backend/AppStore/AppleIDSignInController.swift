//
//  AppleIDSignInController.swift
//  Feather
//

import Foundation
import OSLog

class AppleIDSignInController: AppStoreLoginProtocol {

	private static let _gsaEndpoint = "https://gsa.apple.com/grandslam/GsService2"
	private static let _trustedDeviceEndpoint = "https://gsa.apple.com/auth/verify/trusteddevice"
	private static let _trustedDeviceValidateEndpoint = "https://gsa.apple.com/grandslam/GsService2/validate"
	private static let _smsRequestEndpoint = "https://gsa.apple.com/auth/verify/phone/"
	private static let _smsCodeEndpoint = "https://gsa.apple.com/auth/verify/phone/securitycode"

	/// GrandSlam answers 403 unless this looks like akd
	private static let _userAgent = "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0"

	private struct _PendingTwoFactor {
		let email: String
		let password: String
		let anisetteHeaders: [String: String]
		let adsid: String
		let idmsToken: String
		let authType: TwoFactorAuthType
	}

	private var _pending: _PendingTwoFactor?

	private struct _AuthResult {
		let status: [String: Any]
		let spd: [String: Any]
	}

	func signIn(email: String, password: String) async throws -> AppStoreAccountInfo {
		Logger.misc.info("AppStore: beginning GrandSlam sign-in for \(email, privacy: .private)")
		_pending = nil

		let anisetteHeaders = try await AnisetteRemoteClient.getHeaders()
		let result = try await _authenticate(email: email, password: password, anisetteHeaders: anisetteHeaders)

		if let authType = Self._secondaryAuthType(from: result.status) {
			guard
				let adsid = result.spd["adsid"] as? String,
				let idmsToken = result.spd["GsIdmsToken"] as? String
			else {
				throw AppStoreLoginError.unknownError(message: .localized("Two-factor authentication is required, but Apple did not return an identity token."))
			}

			let pending = _PendingTwoFactor(
				email: email,
				password: password,
				anisetteHeaders: anisetteHeaders,
				adsid: adsid,
				idmsToken: idmsToken,
				authType: authType
			)
			_pending = pending

			do {
				try await _requestCode(for: pending)
			} catch {
				Logger.misc.error("AppStore: requesting 2FA code failed — \(error.localizedDescription)")
			}

			throw AppStoreLoginError.twoFactorRequired(authType: authType)
		}

		return try await _makeAccountInfo(
			from: result.spd,
			email: email,
			password: password,
			anisetteHeaders: anisetteHeaders
		)
	}

	func submitTwoFactorCode(_ code: String) async throws -> AppStoreAccountInfo {
		guard let pending = _pending else {
			throw AppStoreLoginError.unknownError(message: .localized("No pending two-factor session. Please sign in again."))
		}

		let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
		Logger.misc.info("AppStore: submitting 2FA code")

		switch pending.authType {
		case .trustedDevice:
			try await _validateTrustedDeviceCode(trimmed, pending: pending)
		case .sms:
			try await _validateSMSCode(trimmed, pending: pending)
		}

		let result = try await _authenticate(
			email: pending.email,
			password: pending.password,
			anisetteHeaders: pending.anisetteHeaders
		)

		if Self._secondaryAuthType(from: result.status) != nil {
			throw AppStoreLoginError.twoFactorFailed(message: .localized("Apple still requires verification. Please sign in again."))
		}

		_pending = nil
		return try await _makeAccountInfo(
			from: result.spd,
			email: pending.email,
			password: pending.password,
			authCode: trimmed,
			anisetteHeaders: pending.anisetteHeaders
		)
	}

	func requestTrustedDeviceCode() async throws {
		guard let pending = _pending else { return }
		try await _requestCode(for: pending)
	}

	private func _authenticate(
		email: String,
		password: String,
		anisetteHeaders: [String: String]
	) async throws -> _AuthResult {
		let keyPair = GSASRPClient.generateClientKeyPair()

		let initResponse = try await _sendGSARequest(
			[
				"A2k": Data(keyPair.publicKeyBytes),
				"o": "init",
				"ps": ["s2k", "s2k_fo"],
				"u": email,
			],
			anisetteHeaders: anisetteHeaders
		)
		try _checkStatus(initResponse)

		guard
			let salt = initResponse["s"] as? Data,
			let serverPublicKey = initResponse["B"] as? Data,
			let iterations = initResponse["i"] as? Int,
			let cookie = initResponse["c"]
		else {
			Logger.misc.error("AppStore: init response missing SRP parameters")
			throw AppStoreLoginError.srpNegotiationFailed
		}
		let proto = initResponse["sp"] as? String ?? "s2k"

		guard let session = GSASRPClient.computeSession(
			username: email,
			password: password,
			salt: salt,
			iterations: iterations,
			protocol: proto,
			serverPublicKeyBytes: serverPublicKey,
			keyPair: keyPair
		) else {
			throw AppStoreLoginError.srpNegotiationFailed
		}

		let completeResponse = try await _sendGSARequest(
			[
				"c": cookie,
				"M1": session.clientProof,
				"o": "complete",
				"u": email,
			],
			anisetteHeaders: anisetteHeaders
		)
		try _checkStatus(completeResponse)

		guard let serverProof = completeResponse["M2"] as? Data else {
			throw AppStoreLoginError.srpNegotiationFailed
		}
		guard GSASRPClient.verifyServerProof(serverProof, expected: session.serverProof) else {
			throw AppStoreLoginError.serverProofMismatch
		}

		guard
			let encryptedSPD = completeResponse["spd"] as? Data,
			let decrypted = GSASRPClient.decryptToken(encryptedData: encryptedSPD, sharedKey: session.sharedKey),
			let spd = Self._parsePlist(decrypted)
		else {
			throw AppStoreLoginError.tokenDecryptionFailed
		}

		return _AuthResult(
			status: completeResponse["Status"] as? [String: Any] ?? [:],
			spd: spd
		)
	}

	private func _checkStatus(_ response: [String: Any]) throws {
		guard let status = response["Status"] as? [String: Any] else { return }
		let errorCode = status["ec"] as? Int ?? 0
		guard errorCode != 0 else { return }

		let errorMessage = status["em"] as? String ?? "Unknown error"
		Logger.misc.error("AppStore: GrandSlam error \(errorCode): \(errorMessage)")

		switch errorCode {
		case -20101, -22406:
			throw AppStoreLoginError.invalidCredentials
		case -20283:
			throw AppStoreLoginError.accountLocked(message: errorMessage)
		default:
			throw AppStoreLoginError.unknownError(message: "\(errorMessage) (\(errorCode))")
		}
	}

	private static func _secondaryAuthType(from status: [String: Any]) -> TwoFactorAuthType? {
		switch status["au"] as? String {
		case "trustedDeviceSecondaryAuth": return .trustedDevice
		case "secondaryAuth": return .sms
		default: return nil
		}
	}

	private func _requestCode(for pending: _PendingTwoFactor) async throws {
		switch pending.authType {
		case .trustedDevice:
			var request = URLRequest(url: URL(string: Self._trustedDeviceEndpoint)!)
			request.httpMethod = "GET"
			_applyIdentityHeaders(to: &request, pending: pending, json: false)
			let (_, response) = try await URLSession.shared.data(for: request)
			try Self._requireSuccess(response, endpoint: "trusteddevice")
		case .sms:
			var request = URLRequest(url: URL(string: Self._smsRequestEndpoint)!)
			request.httpMethod = "PUT"
			_applyIdentityHeaders(to: &request, pending: pending, json: true)
			request.httpBody = try JSONSerialization.data(withJSONObject: [
				"phoneNumber": ["id": 1],
				"mode": "sms",
			])
			let (_, response) = try await URLSession.shared.data(for: request)
			try Self._requireSuccess(response, endpoint: "verify/phone")
		}
	}

	private func _validateTrustedDeviceCode(_ code: String, pending: _PendingTwoFactor) async throws {
		var request = URLRequest(url: URL(string: Self._trustedDeviceValidateEndpoint)!)
		request.httpMethod = "GET"
		_applyIdentityHeaders(to: &request, pending: pending, json: false)
		request.setValue(code, forHTTPHeaderField: "security-code")

		let (data, response) = try await URLSession.shared.data(for: request)
		try Self._requireSuccess(response, endpoint: "validate")

		let plist = Self._parsePlist(data) ?? [:]
		let errorCode = plist["ec"] as? Int ?? 0
		guard errorCode == 0 else {
			Logger.misc.error("AppStore: 2FA validate failed (\(errorCode))")
			throw AppStoreLoginError.twoFactorFailed(message: .localized("Incorrect verification code. Please try again."))
		}
	}

	private func _validateSMSCode(_ code: String, pending: _PendingTwoFactor) async throws {
		var request = URLRequest(url: URL(string: Self._smsCodeEndpoint)!)
		request.httpMethod = "POST"
		_applyIdentityHeaders(to: &request, pending: pending, json: true)
		request.httpBody = try JSONSerialization.data(withJSONObject: [
			"phoneNumber": ["id": 1],
			"securityCode": ["code": code],
			"mode": "sms",
		])

		let (_, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse else {
			throw AppStoreLoginError.networkError(underlying: URLError(.badServerResponse))
		}
		guard (200...299).contains(http.statusCode) else {
			Logger.misc.error("AppStore: SMS code rejected (HTTP \(http.statusCode))")
			throw AppStoreLoginError.twoFactorFailed(message: .localized("Incorrect verification code. Please try again."))
		}
	}

	private func _sendGSARequest(
		_ parameters: [String: Any],
		anisetteHeaders: [String: String]
	) async throws -> [String: Any] {
		var requestDict = parameters
		requestDict["cpd"] = _clientProvidedData(anisetteHeaders: anisetteHeaders)

		let body: [String: Any] = [
			"Header": ["Version": "1.0.1"],
			"Request": requestDict,
		]

		var request = URLRequest(url: URL(string: Self._gsaEndpoint)!)
		request.httpMethod = "POST"
		request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
		request.setValue("*/*", forHTTPHeaderField: "Accept")
		request.setValue(Self._userAgent, forHTTPHeaderField: "User-Agent")
		request.setValue(AnisetteRemoteClient.clientInfo(from: anisetteHeaders), forHTTPHeaderField: "X-MMe-Client-Info")
		for (key, value) in Self._mdHeaders(anisetteHeaders) {
			request.setValue(value, forHTTPHeaderField: key)
		}
		request.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

		let (data, response) = try await URLSession.shared.data(for: request)
		try Self._requireSuccess(response, endpoint: "GsService2")

		guard let plist = Self._parsePlist(data) else {
			throw AppStoreLoginError.srpNegotiationFailed
		}
		return plist["Response"] as? [String: Any] ?? plist
	}

	private func _applyIdentityHeaders(to request: inout URLRequest, pending: _PendingTwoFactor, json: Bool) {
		let identityToken = Data("\(pending.adsid):\(pending.idmsToken)".utf8).base64EncodedString()
		let contentType = json ? "application/json" : "text/x-xml-plist"

		request.setValue(contentType, forHTTPHeaderField: "Content-Type")
		request.setValue(contentType, forHTTPHeaderField: "Accept")
		request.setValue("Xcode", forHTTPHeaderField: "User-Agent")
		request.setValue("en-us", forHTTPHeaderField: "Accept-Language")
		request.setValue(identityToken, forHTTPHeaderField: "X-Apple-Identity-Token")
		request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
		request.setValue("11.2 (11B41)", forHTTPHeaderField: "X-Xcode-Version")
		request.setValue(AnisetteRemoteClient.clientInfo(from: pending.anisetteHeaders), forHTTPHeaderField: "X-MMe-Client-Info")
		for (key, value) in Self._mdHeaders(pending.anisetteHeaders) {
			request.setValue(value, forHTTPHeaderField: key)
		}
	}

	private func _clientProvidedData(anisetteHeaders: [String: String]) -> [String: Any] {
		var cpd: [String: Any] = [
			"bootstrap": true,
			"icscrec": true,
			"pbe": false,
			"prkgen": true,
			"svct": "iCloud",
			"loc": Locale.current.identifier,
		]
		for (key, value) in Self._mdHeaders(anisetteHeaders) {
			cpd[key] = value
		}
		return cpd
	}

	private static func _mdHeaders(_ anisetteHeaders: [String: String]) -> [String: String] {
		anisetteHeaders.filter { $0.key.caseInsensitiveCompare("X-MMe-Client-Info") != .orderedSame }
	}

	private static func _requireSuccess(_ response: URLResponse, endpoint: String) throws {
		guard let http = response as? HTTPURLResponse else {
			throw AppStoreLoginError.networkError(underlying: URLError(.badServerResponse))
		}
		guard (200...299).contains(http.statusCode) else {
			Logger.misc.error("AppStore: \(endpoint) returned HTTP \(http.statusCode)")
			throw AppStoreLoginError.httpError(statusCode: http.statusCode)
		}
	}

	private static func _parsePlist(_ data: Data) -> [String: Any]? {
		try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
	}

	private func _makeAccountInfo(
		from spd: [String: Any],
		email: String,
		password: String,
		authCode: String? = nil,
		anisetteHeaders: [String: String]
	) async throws -> AppStoreAccountInfo {
		let dsid = (spd["adsid"] as? String) ?? (spd["DsPrsId"] as? String) ?? ""
		let token = (spd["GsIdmsToken"] as? String) ?? ""

		guard !dsid.isEmpty, !token.isEmpty else {
			Logger.misc.error("AppStore: could not extract dsid/token from spd")
			throw AppStoreLoginError.unknownError(message: .localized("Missing authentication tokens."))
		}

		Logger.misc.info("AppStore: GrandSlam sign-in successful (dsid=\(dsid, privacy: .private))")

		let itunes = try await AppStoreAuthenticator().authenticate(
			email: email,
			password: password,
			authCode: authCode,
			anisetteHeaders: anisetteHeaders
		)

		let account = AppStoreAccountInfo(
			dsid: dsid,
			token: token,
			storeFront: itunes.storeFront,
			email: email,
			passwordToken: itunes.passwordToken,
			dsPersonId: itunes.dsPersonId,
			pod: itunes.pod,
			anisetteHeaders: anisetteHeaders
		)
		try? AppStoreKeychain.save(account)
		do {
			try AppStoreKeychain.savePassword(password, for: email)
		} catch {
			Logger.misc.error("AppStore: storing the password for session renewal failed — \(error.localizedDescription, privacy: .public)")
		}
		return account
	}
}
