//
//  GitHubAppOrigin.swift
//  Feather
//

import Foundation

struct GitHubAppOrigin: Codable, Equatable {
	let repository: GitHubRepository
	let tag: String
	let assetName: String
	let publishedAt: Date?
	let prerelease: Bool

	init(repository: GitHubRepository, release: GitHubRelease, asset: GitHubAsset) {
		self.repository = repository
		self.tag = release.tag_name
		self.assetName = asset.name
		self.publishedAt = release.published_at
		self.prerelease = release.prerelease
	}

	var displayVersion: String { Self.displayVersion(for: tag) }

	static func displayVersion(for tag: String) -> String {
		guard
			let first = tag.first, first == "v" || first == "V",
			let second = tag.dropFirst().first, second.isNumber
		else {
			return tag
		}
		return String(tag.dropFirst())
	}

	func matchingAsset(in release: GitHubRelease) -> GitHubAsset? {
		let assets = release.ipaAssets
		if let exact = assets.first(where: { $0.name == assetName }) {
			return exact
		}
		let pattern = Self._pattern(of: assetName, tag: tag)
		if let match = assets.first(where: { Self._pattern(of: $0.name, tag: release.tag_name) == pattern }) {
			return match
		}
		return assets.count == 1 ? assets.first : nil
	}

	private static func _pattern(of name: String, tag: String) -> String {
		var result = name.lowercased()
		for token in [tag, displayVersion(for: tag)] where !token.isEmpty {
			result = result.replacingOccurrences(of: token.lowercased(), with: "")
		}
		return result.replacingOccurrences(
			of: #"v?\d+(\.\d+)+"#,
			with: "",
			options: .regularExpression
		)
	}
}

enum GitHubAppOrigins {
	private static let _key = "Feather.githubAppOrigins"

	static func all() -> [String: GitHubAppOrigin] {
		guard
			let data = UserDefaults.standard.data(forKey: _key),
			let origins = try? JSONDecoder().decode([String: GitHubAppOrigin].self, from: data)
		else {
			return [:]
		}
		return origins
	}

	static func set(_ origin: GitHubAppOrigin?, for bundleIdentifier: String) {
		var origins = all()
		guard origins[bundleIdentifier] != origin else { return }
		origins[bundleIdentifier] = origin
		if let data = try? JSONEncoder().encode(origins) {
			UserDefaults.standard.set(data, forKey: _key)
		}
	}
}
