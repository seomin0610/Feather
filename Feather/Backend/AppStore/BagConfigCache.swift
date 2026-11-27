//
//  BagConfigCache.swift
//  Feather
//

import Foundation
import OSLog

class BagConfigCache {

	static let shared = BagConfigCache()

	struct BagConfig {
		let buyProductURL: URL
		let downloadURL: URL
		let accountLookupURL: URL
		let volumeStoreURL: URL?
		let storeFront: String
		let raw: [String: Any]

		func url(forKey key: String) -> URL? {
			guard let str = raw[key] as? String else { return nil }
			return URL(string: str)
		}
	}

	private static let _bagBaseURL = "https://init.itunes.apple.com/bag.xml"

	private var _cachedConfig: BagConfig?
	private var _cacheDate: Date?
	private let _cacheTTL: TimeInterval = 3600
	private let _session: URLSession

	init() {
		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 15
		_session = URLSession(configuration: config)
	}

	func getBagConfig(guid: String = "") async throws -> BagConfig {
		if let cached = _cachedConfig, let date = _cacheDate,
		   Date().timeIntervalSince(date) < _cacheTTL {
			return cached
		}

		let urlStr = "\(Self._bagBaseURL)?guid=\(guid)"
		guard let url = URL(string: urlStr) else {
			throw BagConfigError.invalidURL
		}

		Logger.misc.info("[BagConfig] Fetching bag config from \(urlStr)")

		// without the Configurator UA the bag omits authenticateAccount
		var request = URLRequest(url: url)
		request.setValue(
			"Configurator/2.21 (Macintosh; OS X 15.6; 24G84) AppleWebKit/0620.3.4.11.6",
			forHTTPHeaderField: "User-Agent"
		)
		request.setValue("application/xml", forHTTPHeaderField: "Accept")

		let (data, response) = try await _session.data(for: request)

		guard let http = response as? HTTPURLResponse else {
			Logger.misc.error("[BagConfig] non-HTTP response")
			throw BagConfigError.fetchFailed
		}
		guard (200..<300).contains(http.statusCode) else {
			let preview = String(data: data.prefix(300), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.error("[BagConfig] HTTP \(http.statusCode) from \(url.absoluteString, privacy: .public): \(preview, privacy: .public)")
			throw BagConfigError.fetchFailed
		}

		let config: BagConfig
		do {
			config = try _parseBagConfig(data)
		} catch {
			let preview = String(data: data.prefix(300), encoding: .utf8) ?? "<non-utf8>"
			Logger.misc.error("[BagConfig] parse failed (\(data.count) bytes): \(preview, privacy: .public)")
			throw error
		}
		Logger.misc.info("[BagConfig] parsed \(config.raw.count) keys")
		_cachedConfig = config
		_cacheDate = Date()
		return config
	}

	func invalidate() {
		_cachedConfig = nil
		_cacheDate = nil
	}

	private func _parseBagConfig(_ data: Data) throws -> BagConfig {
		let plistData = Self._extractInnerPlist(from: data) ?? data
		guard let plist = try PropertyListSerialization.propertyList(
			from: plistData, format: nil
		) as? [String: Any] else {
			throw BagConfigError.parseFailed
		}

		let topBag: [String: Any] = plist["bag"] as? [String: Any] ?? plist

		var bag = topBag
		if let urlBag = topBag["urlBag"] as? [String: Any] {
			for (k, v) in urlBag {
				bag["urlBag.\(k)"] = v
				if bag[k] == nil { bag[k] = v }
			}
		}

		let buyProductURL: URL = {
			if let str = bag["buyProduct"] as? String, let url = URL(string: str) {
				return url
			}
			return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
		}()

		let downloadURL: URL = {
			if let str = bag["volumeStoreDownloadProduct"] as? String, let url = URL(string: str) {
				return url
			}
			if let str = bag["downloadProduct"] as? String, let url = URL(string: str) {
				return url
			}
			return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
		}()

		let accountLookupURL: URL = {
			if let str = bag["accountLookup"] as? String, let url = URL(string: str) {
				return url
			}
			return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountInfo")!
		}()

		let volumeStoreURL: URL? = {
			if let str = bag["volumeStoreDownloadProduct"] as? String {
				return URL(string: str)
			}
			return nil
		}()

		let storeFront = bag["storeFront"] as? String ?? "143441-1,29"

		return BagConfig(
			buyProductURL: buyProductURL,
			downloadURL: downloadURL,
			accountLookupURL: accountLookupURL,
			volumeStoreURL: volumeStoreURL,
			storeFront: storeFront,
			raw: bag
		)
	}

	private static func _extractInnerPlist(from data: Data) -> Data? {
		guard let startPrefix = "<plist".data(using: .utf8),
			  let endSuffix = "</plist>".data(using: .utf8) else {
			return nil
		}
		guard let startRange = data.range(of: startPrefix) else { return nil }
		guard let endRange = data.range(of: endSuffix, in: startRange.upperBound..<data.endIndex) else { return nil }
		return data.subdata(in: startRange.lowerBound..<endRange.upperBound)
	}
}

enum BagConfigError: Error, LocalizedError {
	case invalidURL
	case fetchFailed
	case parseFailed

	var errorDescription: String? {
		switch self {
		case .invalidURL:
			return .localized("Invalid bag config URL.")
		case .fetchFailed:
			return .localized("Failed to fetch App Store configuration.")
		case .parseFailed:
			return .localized("Failed to parse App Store configuration.")
		}
	}
}
