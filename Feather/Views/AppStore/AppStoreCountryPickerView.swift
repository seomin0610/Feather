//
//  AppStoreCountryPickerView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct AppStoreCountryPickerView: View {
	@Environment(\.dismiss) private var dismiss
	let accountCountry: String
	@Binding var selection: String

	@State private var _searchText = ""

	private static let _codes: [String] = AppStoreStorefront.countryCodes
		.map { $0.lowercased() }
		.sorted {
			AppStoreStorefront.countryName(for: $0)
				.localizedStandardCompare(AppStoreStorefront.countryName(for: $1)) == .orderedAscending
		}

	var body: some View {
		NBNavigationView(.localized("App Store Country"), displayMode: .inline) {
			List {
				if _searchText.isEmpty {
					Section {
						_row(
							code: accountCountry,
							title: .localized("Same as Apple ID"),
							subtitle: AppStoreStorefront.countryName(for: accountCountry),
							isSelected: selection.isEmpty
						) {
							selection = ""
						}
					} footer: {
						Text(.localized("Apps download with your Apple ID, so they only download if they're also sold in your Apple ID's country."))
					}
				}

				Section {
					ForEach(_filteredCodes, id: \.self) { code in
						_row(
							code: code,
							title: AppStoreStorefront.countryName(for: code),
							subtitle: code.uppercased(),
							isSelected: selection == code
						) {
							selection = code
						}
					}
				}
			}
			.searchable(text: $_searchText, prompt: Text(.localized("Country or code")))
			.toolbar {
				NBToolbarButton(role: .dismiss)
			}
		}
	}

	private var _filteredCodes: [String] {
		let query = _searchText.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !query.isEmpty else { return Self._codes }
		return Self._codes.filter {
			$0.localizedCaseInsensitiveContains(query)
				|| AppStoreStorefront.countryName(for: $0).localizedCaseInsensitiveContains(query)
		}
	}

	@ViewBuilder
	private func _row(
		code: String,
		title: String,
		subtitle: String,
		isSelected: Bool,
		action: @escaping () -> Void
	) -> some View {
		Button {
			action()
			dismiss()
		} label: {
			HStack(spacing: 12) {
				Text(verbatim: AppStoreStorefront.flag(for: code))
					.font(.title2)
				VStack(alignment: .leading, spacing: 2) {
					Text(verbatim: title)
					Text(verbatim: subtitle)
						.font(.caption)
						.foregroundStyle(.secondary)
				}
				Spacer()
				if isSelected {
					Image(systemName: "checkmark")
						.font(.body.weight(.semibold))
						.foregroundStyle(Color.accentColor)
				}
			}
			.foregroundStyle(.primary)
			.contentShape(Rectangle())
		}
	}
}
