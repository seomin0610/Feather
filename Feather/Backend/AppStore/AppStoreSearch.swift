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
	let country: String
	var isUnlisted = false

	var storeCountry: String? {
		isUnlisted ? nil : country
	}

	static func unlisted(id: String, country: String) -> AppSearchResult {
		AppSearchResult(
			id: id,
			name: .localized("App ID %@", arguments: id),
			bundleId: "",
			icon: nil,
			version: "",
			price: .localized("Get"),
			developer: "",
			description: "",
			fileSizeBytes: 0,
			country: country,
			isUnlisted: true
		)
	}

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
		return try _parseSearchResults(data, country: country)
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
		let results = try _parseSearchResults(data, country: country)
		return results.first
	}

	func results(for input: String, country: String) async throws -> [AppSearchResult] {
		switch AppStoreSearchQuery(input) {
		case .term(let term):
			return try await search(term: term, country: country)
		case .link(let adamId, let linkCountry):
			let lookupCountry = linkCountry ?? country
			if let app = try await lookup(adamId: adamId, country: lookupCountry) {
				return [app]
			}
			return [.unlisted(id: adamId, country: lookupCountry)]
		case .adamId(let adamId):
			async let match = lookup(adamId: adamId, country: country)
			async let others = search(term: adamId, country: country)
			let found = try await match
			let rest = (try? await others) ?? []
			return [found ?? .unlisted(id: adamId, country: country)] + rest.filter { $0.id != adamId }
		case .bundleId(let bundleId):
			async let match = lookup(bundleId: bundleId, country: country)
			async let others = search(term: bundleId, country: country)
			let found = try? await match
			do {
				let rest = try await others
				guard let found else { return rest }
				return [found] + rest.filter { $0.id != found.id }
			} catch {
				if let found { return [found] }
				throw error
			}
		}
	}

	private func _validateResponse(_ response: URLResponse) throws {
		guard let http = response as? HTTPURLResponse else {
			throw AppStoreSearchError.invalidResponse
		}
		guard (200..<300).contains(http.statusCode) else {
			throw AppStoreSearchError.httpError(http.statusCode)
		}
	}

	private func _parseSearchResults(_ data: Data, country: String) throws -> [AppSearchResult] {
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
					if price == 0 { return .localized("Free") }
					return item["formattedPrice"] as? String ?? String(format: "%.2f", price)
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
				fileSizeBytes: (item["fileSizeBytes"] as? String).flatMap { Int64($0) } ?? 0,
				country: country
			)
		}
	}
}

enum AppStoreSearchQuery: Equatable {
	case term(String)
	case adamId(String)
	case link(adamId: String, country: String?)
	case bundleId(String)

	init(_ input: String) {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)

		if
			let components = URLComponents(string: text)
				?? text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URLComponents.init(string:)),
			let host = components.host?.lowercased(),
			host == "apple.com" || host.hasSuffix(".apple.com"),
			let adamId = Self._adamId(in: components)
		{
			let first = components.path.split(separator: "/").first.map(String.init)?.lowercased()
			let country = first.flatMap { $0.count == 2 && $0.allSatisfy(\.isLetter) ? $0 : nil }
			self = .link(adamId: adamId, country: country)
			return
		}

		if text.count >= 6, text.allSatisfy({ $0.isASCII && $0.isNumber }) {
			self = .adamId(text)
			return
		}

		let parts = text.split(separator: ".", omittingEmptySubsequences: false)
		if
			parts.count >= 3,
			parts.allSatisfy({ !$0.isEmpty }),
			text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) })
		{
			self = .bundleId(text)
			return
		}

		self = .term(text)
	}

	private static func _adamId(in components: URLComponents) -> String? {
		func digits(_ value: Substring) -> String? {
			!value.isEmpty && value.allSatisfy({ $0.isASCII && $0.isNumber }) ? String(value) : nil
		}
		for part in components.path.split(separator: "/").reversed() where part.hasPrefix("id") {
			if let id = digits(part.dropFirst(2)) { return id }
		}
		if let value = components.queryItems?.first(where: { $0.name == "id" })?.value {
			return digits(Substring(value))
		}
		return nil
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
