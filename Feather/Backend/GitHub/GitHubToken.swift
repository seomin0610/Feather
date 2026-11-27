//
//  GitHubToken.swift
//  Feather
//

import Foundation
import Security

enum GitHubToken {
	private static let _service = "Feather.github"
	private static let _account = "token"

	private static var _query: [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecAttrAccount as String: _account,
		]
	}

	static var current: String? {
		var query = _query
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne

		var result: AnyObject?
		guard
			SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
			let data = result as? Data,
			let token = String(data: data, encoding: .utf8),
			!token.isEmpty
		else {
			return nil
		}
		return token
	}

	static var isSet: Bool { current != nil }

	@discardableResult
	static func save(_ token: String) -> Bool {
		let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else {
			clear()
			return true
		}

		SecItemDelete(_query as CFDictionary)
		var attributes = _query
		attributes[kSecValueData as String] = Data(trimmed.utf8)
		attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		let ok = SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
		return ok
	}

	static func clear() {
		SecItemDelete(_query as CFDictionary)
	}

	static func masked(_ token: String) -> String {
		guard token.count > 12 else { return String(repeating: "•", count: token.count) }
		return "\(token.prefix(8))••••\(token.suffix(4))"
	}
}
