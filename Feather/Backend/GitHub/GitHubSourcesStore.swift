//
//  GitHubSourcesStore.swift
//  Feather
//

import Foundation
import Combine

@MainActor
final class GitHubSourcesStore: ObservableObject {
	static let shared = GitHubSourcesStore()

	private static let _key = "Feather.githubSources"

	@Published private(set) var repositories: [GitHubRepository] = []
	@Published private(set) var latestReleases: [String: GitHubRelease] = [:]

	private init() {
		if
			let data = UserDefaults.standard.data(forKey: Self._key),
			let saved = try? JSONDecoder().decode([GitHubRepository].self, from: data)
		{
			repositories = saved
		}
	}

	func contains(_ repository: GitHubRepository) -> Bool {
		repositories.contains { $0.id == repository.id }
	}

	@discardableResult
	func add(_ repository: GitHubRepository) -> Bool {
		guard !contains(repository) else { return false }
		repositories.append(repository)
		repositories.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		_save()
		return true
	}

	func remove(_ repository: GitHubRepository) {
		repositories.removeAll { $0.id == repository.id }
		latestReleases.removeValue(forKey: repository.id)
		_save()
	}

	func toggle(_ repository: GitHubRepository) {
		if contains(repository) {
			remove(repository)
		} else {
			add(repository)
		}
	}

	func refreshLatest(force: Bool = false) async {
		await withTaskGroup(of: (String, GitHubRelease?).self) { group in
			for repository in repositories where force || latestReleases[repository.id] == nil {
				group.addTask {
					let releases = try? await GitHubClient.shared.releases(for: repository, force: force)
					return (repository.id, releases?.first)
				}
			}
			for await (id, release) in group {
				if let release { latestReleases[id] = release }
			}
		}
	}

	private func _save() {
		if let data = try? JSONEncoder().encode(repositories) {
			UserDefaults.standard.set(data, forKey: Self._key)
		}
	}
}
