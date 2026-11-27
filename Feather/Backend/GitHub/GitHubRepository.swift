//
//  GitHubRepository.swift
//  Feather
//

import Foundation
import NimbleExtensions

struct GitHubRepository: Codable, Hashable, Identifiable {
	let owner: String
	let name: String

	var id: String { slug.lowercased() }
	var slug: String { "\(owner)/\(name)" }
	var webURL: URL { URL(string: "https://github.com/\(slug)")! }
	var avatarURL: URL? { URL(string: "https://github.com/\(owner).png?size=160") }

	init(owner: String, name: String) {
		self.owner = owner
		self.name = name
	}

	init(parsing input: String) throws {
		var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		if text.hasPrefix("git@github.com:") {
			text = "https://github.com/" + text.dropFirst("git@github.com:".count)
		}
		if !text.contains("://") {
			text = text.lowercased().hasPrefix("github.com/") ? "https://" + text : "https://github.com/" + text
		}

		guard
			let url = URL(string: text),
			let host = url.host?.lowercased(),
			host == "github.com" || host == "www.github.com"
		else {
			throw GitHubError.invalidRepository
		}

		let parts = url.path.split(separator: "/").map(String.init)
		guard parts.count >= 2 else { throw GitHubError.invalidRepository }

		var repo = parts[1]
		if repo.lowercased().hasSuffix(".git") { repo.removeLast(4) }

		let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
		let valid = [parts[0], repo].allSatisfy {
			!$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
		}
		guard valid else { throw GitHubError.invalidRepository }

		owner = parts[0]
		name = repo
	}

	static func looksLikeRepository(_ input: String) -> Bool {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		guard
			let url = URL(string: text.contains("://") ? text : "https://" + text),
			let host = url.host?.lowercased(),
			host == "github.com" || host == "www.github.com"
		else {
			return false
		}
		let parts = url.path.split(separator: "/")
		return parts.count == 2 || (parts.count >= 3 && ["releases", "tree", "tags"].contains(String(parts[2])))
	}
}

struct GitHubRepositoryInfo: Decodable {
	let full_name: String
	let description: String?
	let stargazers_count: Int?
	let owner: Owner

	struct Owner: Decodable {
		let avatar_url: URL?
	}
}

struct GitHubRelease: Decodable, Identifiable, Hashable {
	let id: Int64
	let tag_name: String
	let name: String?
	let body: String?
	let draft: Bool
	let prerelease: Bool
	let published_at: Date?
	let html_url: URL?
	let assets: [GitHubAsset]

	var title: String {
		if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
		return tag_name
	}

	var ipaAssets: [GitHubAsset] { assets.filter(\.isInstallable) }
}

struct GitHubAsset: Decodable, Identifiable, Hashable {
	let id: Int64
	let name: String
	let size: Int64
	let download_count: Int?
	let browser_download_url: URL
	let url: URL?

	var isInstallable: Bool {
		let lower = name.lowercased()
		return (lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")) && browser_download_url.scheme == "https"
	}

	var formattedSize: String {
		ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
	}
}

enum GitHubError: LocalizedError {
	case invalidRepository
	case noInstallableReleases
	case rateLimited(reset: Date?)
	case invalidToken
	case forbidden
	case notFound
	case server(Int)

	var isRateLimited: Bool {
		if case .rateLimited = self { return true }
		return false
	}

	var errorDescription: String? {
		switch self {
		case .invalidRepository:
			return String.localized("Enter a repository as owner/name or paste a GitHub link.")
		case .noInstallableReleases:
			return String.localized("No releases with an IPA file were found in this repository.")
		case .rateLimited(let reset):
			let base = GitHubToken.isSet
				? String.localized("GitHub rate limit reached.")
				: String.localized("GitHub rate limit reached. Add a token in Settings → Advanced → GitHub Token to raise the limit.")
			guard let reset else { return base }
			let time = reset.formatted(date: .omitted, time: .shortened)
			return base + " " + String.localized("Resets at %@.", arguments: time)
		case .invalidToken:
			return String.localized("Your GitHub token is invalid or expired. Update it in Settings → Advanced → GitHub Token.")
		case .forbidden:
			return String.localized("Your GitHub token doesn't have access to this repository.")
		case .notFound:
			return GitHubToken.isSet
				? String.localized("Repository not found, or your token can't access it.")
				: String.localized("Repository not found. Private repositories need a token in Settings → Advanced → GitHub Token.")
		case .server(let code):
			return String.localized("GitHub returned an error (%lld).", arguments: code)
		}
	}
}
