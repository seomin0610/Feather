//
//  AppStoreLoginProtocol.swift
//  Feather
//

import Foundation

struct AppStoreAccountInfo: Codable {
	let dsid: String
	let token: String
	let storeFront: String
	let email: String
	let passwordToken: String
	let dsPersonId: String
	var pod: String = ""

	var anisetteHeaders: [String: String] = [:]

	enum CodingKeys: String, CodingKey {
		case dsid, token, storeFront, email, passwordToken, dsPersonId, pod
	}

	init(
		dsid: String,
		token: String,
		storeFront: String,
		email: String,
		passwordToken: String,
		dsPersonId: String,
		pod: String = "",
		anisetteHeaders: [String: String] = [:]
	) {
		self.dsid = dsid
		self.token = token
		self.storeFront = storeFront
		self.email = email
		self.passwordToken = passwordToken
		self.dsPersonId = dsPersonId
		self.pod = pod
		self.anisetteHeaders = anisetteHeaders
	}

	init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		self.dsid = try c.decode(String.self, forKey: .dsid)
		self.token = try c.decode(String.self, forKey: .token)
		self.storeFront = try c.decode(String.self, forKey: .storeFront)
		self.email = try c.decode(String.self, forKey: .email)
		self.passwordToken = try c.decodeIfPresent(String.self, forKey: .passwordToken) ?? ""
		self.dsPersonId = try c.decodeIfPresent(String.self, forKey: .dsPersonId) ?? ""
		self.pod = try c.decodeIfPresent(String.self, forKey: .pod) ?? ""
		self.anisetteHeaders = [:]
	}
}

protocol AppStoreLoginProtocol {
	func signIn(email: String, password: String) async throws -> AppStoreAccountInfo
}

enum AppStoreLoginError: LocalizedError {
	case invalidCredentials
	case srpNegotiationFailed
	case serverProofMismatch
	case twoFactorRequired(authType: TwoFactorAuthType)
	case twoFactorFailed(message: String)
	case accountLocked(message: String)
	case unknownError(message: String)
	case networkError(underlying: Error)
	case httpError(statusCode: Int)
	case tokenDecryptionFailed
	case verificationCodeRequired
	case verificationCodeRejected

	var errorDescription: String? {
		switch self {
		case .invalidCredentials:
			return .localized("Invalid Apple ID or password.")
		case .srpNegotiationFailed:
			return .localized("SRP negotiation failed. Please try again.")
		case .serverProofMismatch:
			return .localized("Server verification failed.")
		case .twoFactorRequired(let authType):
			switch authType {
			case .trustedDevice:
				return .localized("Two-factor authentication required. Check your trusted devices.")
			case .sms:
				return .localized("Two-factor authentication required. An SMS code will be sent.")
			}
		case .twoFactorFailed(let message):
			return message
		case .accountLocked(let message):
			return message
		case .unknownError(let message):
			return message
		case .networkError(let error):
			return error.localizedDescription
		case .httpError(let statusCode):
			if statusCode == 403 {
				return .localized("Apple rejected the sign-in request (HTTP 403). Try a different anisette server.")
			}
			return String(format: .localized("Apple's server returned HTTP %d."), statusCode)
		case .tokenDecryptionFailed:
			return .localized("Failed to decrypt authentication token.")
		case .verificationCodeRequired:
			return .localized("iTunes asked for a verification code. Sign in again and enter the code Apple sends you.")
		case .verificationCodeRejected:
			return .localized("iTunes rejected the verification code. Sign in again to get a new one.")
		}
	}
}

enum TwoFactorAuthType: Int, Codable {
	case trustedDevice = 0
	case sms = 1
}

enum AppStoreKeychain {

	static let didChangeNotification = Notification.Name("Feather.appStoreAccountsDidChange")

	private static let _service = "com.feather.appstore"
	/// Separate service so account queries never return passwords.
	private static let _passwordService = "com.feather.appstore.password"
	private static let _activeKey = "Feather.appStore.activeAccount"

	static func save(_ account: AppStoreAccountInfo) throws {
		let data = try JSONEncoder().encode(account)

		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecAttrAccount as String: account.email,
		]

		SecItemDelete(query as CFDictionary)

		var addQuery = query
		addQuery[kSecValueData as String] = data
		addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

		let status = SecItemAdd(addQuery as CFDictionary, nil)
		guard status == errSecSuccess else {
			throw AppStoreKeychainError.saveFailed(status: status)
		}
	}

	static func load() -> AppStoreAccountInfo? {
		let accounts = loadAll()
		if
			let email = UserDefaults.standard.string(forKey: _activeKey),
			let active = accounts.first(where: { $0.email == email })
		{
			return active
		}
		return accounts.first
	}

	static func load(email: String) -> AppStoreAccountInfo? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecAttrAccount as String: email,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne,
		]

		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		guard status == errSecSuccess, let data = result as? Data else { return nil }
		return try? JSONDecoder().decode(AppStoreAccountInfo.self, from: data)
	}

	static func loadAll() -> [AppStoreAccountInfo] {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecReturnData as String: true,
			kSecReturnAttributes as String: true,
			kSecMatchLimit as String: kSecMatchLimitAll,
		]

		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
		return items
			.compactMap { ($0[kSecValueData as String] as? Data).flatMap { try? JSONDecoder().decode(AppStoreAccountInfo.self, from: $0) } }
			.sorted { $0.email.localizedCaseInsensitiveCompare($1.email) == .orderedAscending }
	}

	static func setActive(email: String) {
		UserDefaults.standard.set(email, forKey: _activeKey)
		NotificationCenter.default.post(name: didChangeNotification, object: nil)
	}

	static func delete(email: String) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecAttrAccount as String: email,
		]
		SecItemDelete(query as CFDictionary)
		deletePassword(for: email)
		if UserDefaults.standard.string(forKey: _activeKey) == email {
			UserDefaults.standard.removeObject(forKey: _activeKey)
		}
		NotificationCenter.default.post(name: didChangeNotification, object: nil)
	}

	static func delete() {
		for service in [_service, _passwordService] {
			let query: [String: Any] = [
				kSecClass as String: kSecClassGenericPassword,
				kSecAttrService as String: service,
			]
			SecItemDelete(query as CFDictionary)
		}
		UserDefaults.standard.removeObject(forKey: _activeKey)
		NotificationCenter.default.post(name: didChangeNotification, object: nil)
	}

	static func savePassword(_ password: String, for email: String) throws {
		deletePassword(for: email)

		let addQuery: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _passwordService,
			kSecAttrAccount as String: email,
			kSecValueData as String: Data(password.utf8),
			kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
		]

		let status = SecItemAdd(addQuery as CFDictionary, nil)
		guard status == errSecSuccess else {
			throw AppStoreKeychainError.saveFailed(status: status)
		}
	}

	static func loadPassword(for email: String) -> String? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _passwordService,
			kSecAttrAccount as String: email,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne,
		]

		var result: AnyObject?
		let status = SecItemCopyMatching(query as CFDictionary, &result)
		guard
			status == errSecSuccess,
			let data = result as? Data,
			let password = String(data: data, encoding: .utf8),
			!password.isEmpty
		else { return nil }
		return password
	}

	static func deletePassword(for email: String) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _passwordService,
			kSecAttrAccount as String: email,
		]
		SecItemDelete(query as CFDictionary)
	}
}

enum AppStoreKeychainError: LocalizedError {
	case saveFailed(status: OSStatus)

	var errorDescription: String? {
		switch self {
		case .saveFailed(let status):
			return "Keychain save failed (OSStatus \(status))."
		}
	}
}
