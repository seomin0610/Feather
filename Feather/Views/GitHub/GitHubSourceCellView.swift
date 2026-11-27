//
//  GitHubSourceCellView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct GitHubSourceCellView: View {
	@Environment(\.horizontalSizeClass) private var horizontalSizeClass
	@ObservedObject private var _store = GitHubSourcesStore.shared

	var repository: GitHubRepository
	var isCard = false

	private var _subtitle: String {
		guard let latest = _store.latestReleases[repository.id] else {
			return "github.com/\(repository.slug)"
		}
		var parts = [latest.tag_name]
		if let date = latest.published_at {
			parts.append(date.formatted(.relative(presentation: .named)))
		}
		return parts.joined(separator: ", ") + "\n" + repository.slug
	}

	var body: some View {
		let isRegular = isCard && horizontalSizeClass != .compact

		FRIconCellView(
			title: repository.name,
			subtitle: _subtitle,
			iconUrl: repository.avatarURL
		)
		.padding(isRegular ? 12 : 0)
		.background(
			isRegular
				? RoundedRectangle(cornerRadius: 18, style: .continuous)
				.fill(Color(.quaternarySystemFill))
				: nil
		)
		.swipeActions {
			Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
				_store.remove(repository)
			}
		}
		.contextMenu {
			Button(.localized("Copy"), systemImage: "doc.on.clipboard") {
				UIPasteboard.general.string = repository.webURL.absoluteString
			}
			Button(.localized("Open in GitHub"), systemImage: "safari") {
				UIApplication.shared.open(repository.webURL)
			}
			Divider()
			Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
				_store.remove(repository)
			}
		}
	}
}
