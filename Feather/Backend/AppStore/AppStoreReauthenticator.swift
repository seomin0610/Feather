//
//  AppStoreReauthenticator.swift
//  Feather
//

import Foundation
import OSLog

actor AppStoreReauthenticator {
	static let shared = AppStoreReauthenticator()

	private var _inFlight: [String: Task<AppStoreAccountInfo, Error>] = [:]

	func refreshedAccount(
		replacing stale: AppStoreAccountInfo,
		authCode: String? = nil
	) async throws -> AppStoreAccountInfo {
		if
			let stored = AppStoreKeychain.load(email: stale.email),
			!stored.passwordToken.isEmpty,
			stored.passwordToken != stale.passwordToken
		{
			Logger.misc.info("[AppStoreReauth] session already renewed; reusing it")
			return stored
		}

		if let task = _inFlight[stale.email] {
			return try await task.value
		}

		let base = AppStoreKeychain.load(email: stale.email) ?? stale
		let task = Task { try await Self._reauthenticate(base, authCode: authCode) }
		_inFlight[stale.email] = task
		defer { _inFlight[stale.email] = nil }
		return try await task.value
	}

	private static func _reauthenticate(
		_ account: AppStoreAccountInfo,
		authCode: String?
	) async throws -> AppStoreAccountInfo {
		guard let password = AppStoreKeychain.loadPassword(for: account.email) else {
			Logger.misc.info("[AppStoreReauth] no stored password; can't renew the session")
			throw AppStoreReauthError.noStoredPassword
		}

		Logger.misc.info("[AppStoreReauth] renewing store session for \(account.email, privacy: .private)")

		do {
			let anisetteHeaders = try await AnisetteRemoteClient.getHeaders()
			let result = try await AppStoreAuthenticator().authenticate(
				email: account.email,
				password: password,
				authCode: authCode,
				anisetteHeaders: anisetteHeaders
			)
			let refreshed = AppStoreAccountInfo(
				dsid: account.dsid,
				token: account.token,
				// buyProduct may have corrected the storefront, authenticate can fall back to US
				storeFront: account.storeFront.isEmpty ? result.storeFront : account.storeFront,
				email: account.email,
				passwordToken: result.passwordToken,
				dsPersonId: result.dsPersonId,
				pod: result.pod.isEmpty ? account.pod : result.pod,
				anisetteHeaders: anisetteHeaders
			)
			do {
				try AppStoreKeychain.save(refreshed)
			} catch {
				Logger.misc.error("[AppStoreReauth] saving the renewed account failed: \(error.localizedDescription, privacy: .public)")
			}
			Logger.misc.info("[AppStoreReauth] store session renewed")
			return refreshed
		} catch AppStoreLoginError.verificationCodeRequired {
			Logger.misc.info("[AppStoreReauth] iTunes wants a verification code")
			throw AppStoreReauthError.verificationCodeRequired
		} catch AppStoreLoginError.verificationCodeRejected {
			Logger.misc.error("[AppStoreReauth] iTunes rejected the verification code")
			throw AppStoreReauthError.verificationCodeRejected
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			Logger.misc.error("[AppStoreReauth] renewal failed: \(error.localizedDescription, privacy: .public)")
			throw AppStoreReauthError.failed(error.localizedDescription)
		}
	}
}

enum AppStoreReauthError: Error, LocalizedError {
	case noStoredPassword
	case verificationCodeRequired
	case verificationCodeRejected
	case failed(String)

	var errorDescription: String? {
		switch self {
		case .noStoredPassword:
			return .localized("Your App Store session has expired. Sign in again in Settings.")
		case .verificationCodeRequired:
			return .localized("Apple needs a verification code to renew your App Store session. Sign in again in Settings.")
		case .verificationCodeRejected:
			return .localized("Apple rejected the verification code. Try again with a new code, or sign in again in Settings.")
		case .failed(let reason):
			return .localized("Couldn't renew your App Store session: %@", arguments: reason)
		}
	}
}
