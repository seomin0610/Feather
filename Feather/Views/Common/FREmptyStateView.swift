//
//  FREmptyStateView.swift
//  Feather
//

import SwiftUI
import NimbleExtensions

struct FREmptyStateView<Actions: View>: View {
	let title: String
	let systemImage: String
	let description: String
	let actions: Actions

	init(
		_ title: String,
		systemImage: String,
		description: String,
		@ViewBuilder actions: () -> Actions = { EmptyView() }
	) {
		self.title = title
		self.systemImage = systemImage
		self.description = description
		self.actions = actions()
	}

	var body: some View {
		if #available(iOS 17, *) {
			ContentUnavailableView {
				Label(title, systemImage: systemImage)
			} description: {
				Text(description)
			} actions: {
				actions
			}
		} else {
			VStack(spacing: 12) {
				Image(systemName: systemImage)
					.font(.system(size: 48))
					.foregroundStyle(.secondary)
				Text(title)
					.font(.title2.bold())
				Text(description)
					.font(.subheadline)
					.foregroundStyle(.secondary)
					.multilineTextAlignment(.center)
				actions
			}
			.padding(.horizontal, 32)
			.frame(maxWidth: .infinity, maxHeight: .infinity)
		}
	}
}

extension FREmptyStateView where Actions == EmptyView {
	static var search: FREmptyStateView<EmptyView> {
		FREmptyStateView(
			.localized("No Results"),
			systemImage: "magnifyingglass",
			description: .localized("Check the spelling or try a new search.")
		)
	}
}
