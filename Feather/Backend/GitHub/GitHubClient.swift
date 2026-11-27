//
//  GitHubClient.swift
//  Feather
//

import Foundation

actor GitHubClient {
	static let shared = GitHubClient()

	struct RateLimit: Decodable {
		let limit: Int
		let remaining: Int
		let reset: Date
	}

	struct User: Decodable {
		let login: String
		let avatar_url: URL?
	}

	private struct CacheEntry<T> {
		let value: T
		let date: Date
	}

	private var _releaseCache: [String: CacheEntry<[GitHubRelease]>] = [:]
	private var _infoCache: [String: CacheEntry<GitHubRepositoryInfo>] = [:]
	private let _cacheLifetime: TimeInterval = 300

	private let _decoder: JSONDecoder = {
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .iso8601
		return decoder
	}()

	private let _noRedirectSession = URLSession(
		configuration: .ephemeral,
		delegate: _NoRedirectDelegate(),
		delegateQueue: nil
	)

	private var _cachedToken: String?

	func clearCache() {
		_releaseCache.removeAll()
		_infoCache.removeAll()
	}

	private func _invalidateIfTokenChanged() {
		let token = GitHubToken.current
		if token != _cachedToken {
			clearCache()
			_cachedToken = token
		}
	}

	func releases(for repository: GitHubRepository, force: Bool = false) async throws -> [GitHubRelease] {
		_invalidateIfTokenChanged()
		if !force, let cached = _releaseCache[repository.id], Date().timeIntervalSince(cached.date) < _cacheLifetime {
			return cached.value
		}

		let data = try await _get("repos/\(repository.slug)/releases?per_page=40")
		let releases = try _decoder.decode([GitHubRelease].self, from: data)
			.filter { !$0.draft && !$0.ipaAssets.isEmpty }
			.sorted { ($0.published_at ?? .distantPast) > ($1.published_at ?? .distantPast) }

		_releaseCache[repository.id] = CacheEntry(value: releases, date: Date())
		return releases
	}

	func info(for repository: GitHubRepository, force: Bool = false) async throws -> GitHubRepositoryInfo {
		_invalidateIfTokenChanged()
		if !force, let cached = _infoCache[repository.id], Date().timeIntervalSince(cached.date) < _cacheLifetime {
			return cached.value
		}

		let data = try await _get("repos/\(repository.slug)")
		let info = try _decoder.decode(GitHubRepositoryInfo.self, from: data)
		_infoCache[repository.id] = CacheEntry(value: info, date: Date())
		return info
	}

	func downloadURL(for asset: GitHubAsset) async throws -> URL {
		guard let token = GitHubToken.current, let apiURL = asset.url else {
			return asset.browser_download_url
		}

		var request = URLRequest(url: apiURL)
		request.timeoutInterval = 30
		request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
		_applyHeaders(to: &request, token: token, accept: false)

		let (_, response) = try await _noRedirectSession.data(for: request)
		let http = response as? HTTPURLResponse
		let status = http?.statusCode ?? 0

		if
			(300..<400).contains(status),
			let location = http?.value(forHTTPHeaderField: "Location"),
			let url = URL(string: location)
		{
			return url
		}

		try _check(status: status, response: http)
		return asset.browser_download_url
	}

	func downloadURL(forReleaseLink url: URL) async -> URL {
		guard GitHubToken.isSet, let link = GitHubURL.releaseAsset(in: url) else { return url }

		let release: String
		if let tag = link.tag {
			guard let encoded = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) else { return url }
			release = "tags/\(encoded)"
		} else {
			release = "latest"
		}

		do {
			let data = try await _get("repos/\(link.repository.slug)/releases/\(release)")
			let found = try _decoder.decode(GitHubRelease.self, from: data)
			guard let asset = found.assets.first(where: { $0.name == link.name }) else { return url }
			return try await downloadURL(for: asset)
		} catch {
			return url
		}
	}

	func rateLimit() async throws -> RateLimit {
		struct Response: Decodable {
			struct Resources: Decodable { let core: RateLimit }
			let resources: Resources
		}
		let decoder = JSONDecoder()
		decoder.dateDecodingStrategy = .secondsSince1970
		return try decoder.decode(Response.self, from: try await _get("rate_limit")).resources.core
	}

	func user(token: String) async throws -> User {
		try _decoder.decode(User.self, from: try await _get("user", token: token))
	}

	private func _get(_ path: String, token: String? = GitHubToken.current) async throws -> Data {
		var request = URLRequest(url: URL(string: "https://api.github.com/\(path)")!)
		request.timeoutInterval = 30
		_applyHeaders(to: &request, token: token)

		let (data, response) = try await URLSession.shared.data(for: request)
		let http = response as? HTTPURLResponse
		try _check(status: http?.statusCode ?? 0, response: http)
		return data
	}

	private func _applyHeaders(to request: inout URLRequest, token: String?, accept: Bool = true) {
		if accept {
			request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		}
		request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
		request.setValue("Feather-iOS", forHTTPHeaderField: "User-Agent")
		if let token {
			request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		}
	}

	private func _check(status: Int, response: HTTPURLResponse?) throws {
		switch status {
		case 200..<300:
			return
		case 401:
			throw GitHubError.invalidToken
		case 403, 429:
			let remaining = response?.value(forHTTPHeaderField: "x-ratelimit-remaining")
			if status == 429 || remaining == "0" {
				let reset = response?
					.value(forHTTPHeaderField: "x-ratelimit-reset")
					.flatMap(TimeInterval.init)
					.map(Date.init(timeIntervalSince1970:))
				throw GitHubError.rateLimited(reset: reset)
			}
			throw GitHubError.forbidden
		case 404:
			throw GitHubError.notFound
		default:
			throw GitHubError.server(status)
		}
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
