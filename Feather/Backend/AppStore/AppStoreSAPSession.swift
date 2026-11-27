//
//  AppStoreSAPSession.swift
//  Feather
//

import Foundation
import OSLog

protocol SAPMachineProtocol {
	func sign(_ data: [UInt8]) throws -> [UInt8]
}

class AppStoreSAPSession {

	private static let _defaultStoreFront = "143441-1,29"

	private let _session: URLSession

	init() {
		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 30
		_session = URLSession(configuration: config)
	}

	func postStoreRequest(
		_ data: [UInt8],
		url: URL?,
		accountInfo: AppStoreAccountInfo,
		includeStoreFront: Bool = true
	) async throws -> [UInt8] {
		let targetURL = Self._podURL(
			url ?? URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!,
			pod: accountInfo.pod
		)

		var request = URLRequest(url: targetURL)
		request.httpMethod = "POST"
		request.httpBody = Data(data)
		request.setValue("application/x-apple-plist", forHTTPHeaderField: "Content-Type")

		guard !accountInfo.passwordToken.isEmpty, !accountInfo.dsPersonId.isEmpty else {
			throw AppStoreSAPError.sessionExpired
		}
		request.setValue(accountInfo.dsPersonId, forHTTPHeaderField: "X-Dsid")
		request.setValue(accountInfo.dsPersonId, forHTTPHeaderField: "iCloud-DSID")
		request.setValue(accountInfo.passwordToken, forHTTPHeaderField: "X-Token")

		if includeStoreFront {
			request.setValue(
				accountInfo.storeFront.isEmpty ? Self._defaultStoreFront : accountInfo.storeFront,
				forHTTPHeaderField: "X-Apple-Store-Front"
			)
		}

		// no anisette: the store reads X-Apple-AMD* as a machine proof

		request.setValue(AppStoreActionSigner.userAgent, forHTTPHeaderField: "User-Agent")

		Logger.misc.info("[SAPSession] Posting store request to \(targetURL)")

		let (responseData, response) = try await _session.data(for: request)

		guard let http = response as? HTTPURLResponse else {
			throw AppStoreSAPError.invalidResponse
		}

		guard (200..<300).contains(http.statusCode) else {
			let preview = String(data: responseData.prefix(400), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.error("[SAPSession] HTTP \(http.statusCode) from \(targetURL.host ?? "?", privacy: .public): \(preview, privacy: .public)")
			throw AppStoreSAPError.httpError(http.statusCode)
		}

		return [UInt8](responseData)
	}
}

extension AppStoreSAPSession {
	fileprivate static func _podURL(_ url: URL, pod: String) -> URL {
		guard
			!pod.isEmpty, pod.allSatisfy(\.isNumber),
			url.host?.lowercased() == "buy.itunes.apple.com",
			var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
		else { return url }
		components.host = "p\(pod)-buy.itunes.apple.com"
		return components.url ?? url
	}
}

enum AppStoreSAPError: Error, LocalizedError {
	case signFailed(Error)
	case invalidResponse
	case httpError(Int)
	case sessionExpired

	var errorDescription: String? {
		switch self {
		case .signFailed(let underlying):
			return .localized("SAP signing failed: %@", arguments: underlying.localizedDescription)
		case .invalidResponse:
			return .localized("Invalid response from App Store server.")
		case .httpError(let code):
			return .localized("App Store server returned HTTP %@.", arguments: "\(code)")
		case .sessionExpired:
			return .localized("SAP session has expired. Please re-authenticate.")
		}
	}
}
