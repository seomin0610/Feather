//
//  AppStoreSearch.swift
//  Feather
//

import Foundation
import OSLog

struct AppSearchResult: Identifiable, Equatable {
	let id: String
	let name: String
	let bundleId: String
	let icon: URL?
	let version: String
	let price: String
	let developer: String
	let description: String
	let fileSizeBytes: Int64

	static func == (lhs: AppSearchResult, rhs: AppSearchResult) -> Bool {
		lhs.id == rhs.id
	}
}

class AppStoreSearchService {
	static let shared = AppStoreSearchService()

	private let _session: URLSession
	private let _decoder = JSONDecoder()

	private static let _searchBaseURL = "https://itunes.apple.com/search"
	private static let _lookupBaseURL = "https://itunes.apple.com/lookup"

	init() {
		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 15
		_session = URLSession(configuration: config)
	}

	func search(term: String, country: String = "us", limit: Int = 25) async throws -> [AppSearchResult] {
		guard !term.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }

		var components = URLComponents(string: Self._searchBaseURL)!
		components.queryItems = [
			URLQueryItem(name: "term", value: term),
			URLQueryItem(name: "entity", value: "software"),
			URLQueryItem(name: "country", value: country),
			URLQueryItem(name: "limit", value: "\(min(limit, 200))"),
		]

		guard let url = components.url else {
			throw AppStoreSearchError.invalidURL
		}

		Logger.misc.info("[AppStoreSearch] Searching: \(term)")
		let (data, response) = try await _session.data(from: url)
		try _validateResponse(response)
		return try _parseSearchResults(data)
	}

	func lookup(bundleId: String? = nil, adamId: String? = nil, country: String = "us") async throws -> AppSearchResult? {
		var components = URLComponents(string: Self._lookupBaseURL)!
		var queryItems: [URLQueryItem] = [
			URLQueryItem(name: "country", value: country),
		]

		if let bundleId {
			queryItems.append(URLQueryItem(name: "bundleId", value: bundleId))
		} else if let adamId {
			queryItems.append(URLQueryItem(name: "id", value: adamId))
		} else {
			return nil
		}

		components.queryItems = queryItems

		guard let url = components.url else {
			throw AppStoreSearchError.invalidURL
		}

		Logger.misc.info("[AppStoreSearch] Looking up: \(bundleId ?? adamId ?? "?")")
		let (data, response) = try await _session.data(from: url)
		try _validateResponse(response)
		let results = try _parseSearchResults(data)
		return results.first
	}

	private func _validateResponse(_ response: URLResponse) throws {
		guard let http = response as? HTTPURLResponse else {
			throw AppStoreSearchError.invalidResponse
		}
		guard (200..<300).contains(http.statusCode) else {
			throw AppStoreSearchError.httpError(http.statusCode)
		}
	}

	private func _parseSearchResults(_ data: Data) throws -> [AppSearchResult] {
		guard
			let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
			let results = json["results"] as? [[String: Any]]
		else {
			throw AppStoreSearchError.parseError
		}

		return results.compactMap { item -> AppSearchResult? in
			guard
				let trackId = item["trackId"] as? Int,
				let trackName = item["trackName"] as? String,
				let bundleId = item["bundleId"] as? String
			else {
				return nil
			}

			let iconURL: URL? = {
				if let urlStr = item["artworkUrl512"] as? String {
					return URL(string: urlStr)
				}
				if let urlStr = item["artworkUrl100"] as? String {
					return URL(string: urlStr)
				}
				return nil
			}()

			let priceStr: String = {
				if let price = item["price"] as? Double {
					return price == 0 ? .localized("Free") : String(format: "$%.2f", price)
				}
				return .localized("Unknown")
			}()

			return AppSearchResult(
				id: "\(trackId)",
				name: trackName,
				bundleId: bundleId,
				icon: iconURL,
				version: item["version"] as? String ?? "",
				price: priceStr,
				developer: item["artistName"] as? String ?? "",
				description: item["description"] as? String ?? "",
				fileSizeBytes: (item["fileSizeBytes"] as? String).flatMap { Int64($0) } ?? 0
			)
		}
	}
}

enum AppStoreSearchError: Error, LocalizedError {
	case invalidURL
	case invalidResponse
	case httpError(Int)
	case parseError

	var errorDescription: String? {
		switch self {
		case .invalidURL:
			return .localized("Invalid search URL.")
		case .invalidResponse:
			return .localized("Invalid response from App Store.")
		case .httpError(let code):
			return .localized("App Store returned HTTP %@.", arguments: "\(code)")
		case .parseError:
			return .localized("Failed to parse App Store response.")
		}
	}
}
