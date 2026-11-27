//
//  GitHubURL.swift
//  Feather
//

import Foundation

enum GitHubURL {
	struct ReleaseAsset {
		let repository: GitHubRepository
		let tag: String?
		let name: String
	}

	/// A file in a repository at a branch, tag or commit.
	struct File {
		let repository: GitHubRepository
		let ref: String
		let path: [String]
	}

	private static func _isGitHub(_ host: String?) -> Bool {
		guard let host = host?.lowercased() else { return false }
		return host == "github.com" || host == "www.github.com"
	}

	static func rawFileURL(for url: URL) -> URL? {
		let host = url.host?.lowercased()
		if host == "raw.githubusercontent.com" {
			return url
		}
		guard _isGitHub(host) else { return nil }

		let parts = url.path.split(separator: "/").map(String.init)
		guard parts.count >= 5, parts[2] == "raw" || parts[2] == "blob" else { return nil }

		var components = URLComponents()
		components.scheme = "https"
		components.host = "raw.githubusercontent.com"
		components.path = "/" + ([parts[0], parts[1]] + parts[3...]).joined(separator: "/")
		return components.url
	}

	/// raw.githubusercontent.com/<owner>/<repo>/[refs/heads/|refs/tags/]<ref>/<path>, or the same file as a github.com blob/raw link.
	/// A ref with a slash in it can't be told apart from the path, so it's read as its first part.
	static func file(in url: URL) -> File? {
		guard let raw = rawFileURL(for: url) else { return nil }

		var parts = raw.path.split(separator: "/").map(String.init)
		guard parts.count >= 4 else { return nil }
		let owner = parts.removeFirst()
		let name = parts.removeFirst()
		if parts.count >= 4, parts[0] == "refs", parts[1] == "heads" || parts[1] == "tags" {
			parts.removeFirst(2)
		}
		let ref = parts.removeFirst()

		// these go into an API path with the token, so nothing may walk out of the repository
		let valid = ([owner, name, ref] + parts).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
		guard valid else { return nil }

		return File(repository: GitHubRepository(owner: owner, name: name), ref: ref, path: parts)
	}

	/// What to try, in order, when reading a file such as a source: the contents API first (not cached, so a new release shows right away),
	/// then the plain raw link (public files stay readable if the token has expired), then the raw link with the token (refs the API can't split).
	/// Without a token, or for anything not on GitHub, it's the URL alone.
	static func requests(for url: URL) -> [URLRequest] {
		let plain = URLRequest(url: url)
		guard let rawURL = rawFileURL(for: url), let token = GitHubToken.current else { return [plain] }

		var requests: [URLRequest] = []
		if let contents = contentsRequest(for: url, token: token) {
			requests.append(contents)
		}
		requests.append(URLRequest(url: rawURL))

		var authorized = URLRequest(url: rawURL)
		_authorize(&authorized, token: token)
		requests.append(authorized)
		return requests
	}

	/// The file as raw bytes from the contents API.
	static func contentsRequest(for url: URL, token: String) -> URLRequest? {
		guard let file = file(in: url) else { return nil }

		var components = URLComponents()
		components.scheme = "https"
		components.host = "api.github.com"
		components.path = "/repos/\(file.repository.slug)/contents/" + file.path.joined(separator: "/")
		components.queryItems = [URLQueryItem(name: "ref", value: file.ref)]
		guard let apiURL = components.url else { return nil }

		var request = URLRequest(url: apiURL)
		_authorize(&request, token: token)
		request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
		request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
		return request
	}

	private static func _authorize(_ request: inout URLRequest, token: String) {
		request.timeoutInterval = 30
		request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		request.setValue("Feather-iOS", forHTTPHeaderField: "User-Agent")
	}

	static func releaseAsset(in url: URL) -> ReleaseAsset? {
		guard _isGitHub(url.host) else { return nil }

		let parts = url.path.split(separator: "/").map(String.init)
		guard parts.count >= 5, parts[2] == "releases" else { return nil }

		let repository = GitHubRepository(owner: parts[0], name: parts[1])
		if parts.count == 6, parts[3] == "download" {
			return ReleaseAsset(repository: repository, tag: parts[4], name: parts[5])
		}
		if parts.count == 6, parts[3] == "latest", parts[4] == "download" {
			return ReleaseAsset(repository: repository, tag: nil, name: parts[5])
		}
		return nil
	}
}
