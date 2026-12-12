//
//  AppStoreSearchView.swift
//  Feather
//

import SwiftUI
import NukeUI
import NimbleViews

struct AppStoreSearchView: View {
	@StateObject private var _viewModel = AppStoreSearchViewModel()
	@AppStorage("Feather.appStore.searchCountry") private var _countryOverride = ""
	@State private var _accountCountry = AppStoreSearchViewModel.accountCountry()
	@State private var _searchText = ""
	@State private var _selectedApp: AppSearchResult?
	@State private var _isCountryPickerPresented = false

	private var _country: String {
		_countryOverride.isEmpty ? _accountCountry : _countryOverride
	}

	var body: some View {
		NBNavigationView(.localized("App Store")) {
			NBListAdaptable {
				if _viewModel.isSearching {
					Section {
						HStack {
							Spacer()
							ProgressView()
								.padding()
							Spacer()
						}
					}
				}

				if let error = _viewModel.errorMessage {
					Section {
						Label(error, systemImage: "exclamationmark.triangle")
							.font(.subheadline)
							.foregroundStyle(.red)
					}
				}

				if !_viewModel.results.isEmpty {
					NBSection(
						.localized("Results"),
						secondary: "\(_viewModel.results.count)"
					) {
						ForEach(_viewModel.results) { app in
							AppStoreSearchCellView(
								app: app,
								onDownload: {
									_selectedApp = app
								}
							)
						}
					}
				}

				if
					!_viewModel.isSearching,
					_viewModel.results.isEmpty,
					_viewModel.errorMessage == nil,
					_viewModel.hasSearched
				{
					Section {
						HStack {
							Spacer()
							VStack(spacing: 8) {
								Image(systemName: "magnifyingglass")
									.font(.largeTitle)
									.foregroundStyle(.secondary)
								Text(.localized("No results found."))
									.font(.subheadline)
									.foregroundStyle(.secondary)
							}
							.padding()
							Spacer()
						}
					}
				}
			}
			.searchable(text: $_searchText, placement: .platform(), prompt: Text(.localized("Name, App ID or link")))
			.onSubmit(of: .search) {
				_viewModel.search(term: _searchText, country: _country)
			}
			.toolbar {
				ToolbarItem(placement: .topBarTrailing) {
					Button {
						_isCountryPickerPresented = true
					} label: {
						Text(verbatim: "\(AppStoreStorefront.flag(for: _country)) \(_country.uppercased())")
					}
					.accessibilityLabel(Text(.localized("App Store Country")))
				}
			}
			.sheet(isPresented: $_isCountryPickerPresented) {
				AppStoreCountryPickerView(
					accountCountry: _accountCountry,
					selection: $_countryOverride
				)
			}
			.onReceive(NotificationCenter.default.publisher(for: AppStoreKeychain.didChangeNotification).receive(on: RunLoop.main)) { _ in
				_accountCountry = AppStoreSearchViewModel.accountCountry()
			}
			.onChange(of: _country) { country in
				if _viewModel.hasSearched, !_searchText.isEmpty {
					_viewModel.search(term: _searchText, country: country)
				}
			}
			.scrollDismissesKeyboard(.interactively)
			.overlay {
				if !_viewModel.hasSearched, _viewModel.results.isEmpty {
					if #available(iOS 17, *) {
						ContentUnavailableView {
							Label(.localized("Search the App Store"), systemImage: "magnifyingglass")
						} description: {
							Text(verbatim: .localized("Search the %@ App Store by name, App ID, bundle ID or App Store link.", arguments: AppStoreStorefront.countryName(for: _country)))
						}
					}
				}
			}
			.sheet(item: $_selectedApp) { app in
				AppStoreDownloadView(app: app)
					.presentationDetents([.medium, .large])
					.presentationDragIndicator(.visible)
			}
		}
	}
}

struct AppStoreSearchCellView: View {
	let app: AppSearchResult
	let onDownload: () -> Void

	var body: some View {
		HStack(spacing: 14) {
			if let iconURL = app.icon {
				LazyImage(url: iconURL) { state in
					if let image = state.image {
						image
							.resizable()
							.scaledToFill()
					} else {
						RoundedRectangle(cornerRadius: 12)
							.fill(Color.gray.opacity(0.2))
					}
				}
				.frame(width: 50, height: 50)
				.clipShape(RoundedRectangle(cornerRadius: 12))
			} else {
				RoundedRectangle(cornerRadius: 12)
					.fill(Color.gray.opacity(0.2))
					.frame(width: 50, height: 50)
					.overlay {
						Image(systemName: "app.dashed")
							.foregroundStyle(.secondary)
					}
			}

			VStack(alignment: .leading, spacing: 3) {
				Text(verbatim: app.name)
					.font(.headline)
					.lineLimit(1)
				Text(verbatim: app.isUnlisted ? .localized("Not listed in this App Store") : app.developer)
					.font(.caption)
					.foregroundStyle(.secondary)
					.lineLimit(1)
				HStack(spacing: 6) {
					if !app.version.isEmpty {
						Text(verbatim: "v\(app.version)")
							.font(.caption2)
							.foregroundStyle(.tertiary)
					}
					if app.fileSizeBytes > 0 {
						Text(verbatim: _formattedSize(app.fileSizeBytes))
							.font(.caption2)
							.foregroundStyle(.tertiary)
					}
				}
			}

			Spacer()

			Button {
				onDownload()
			} label: {
				Text(verbatim: app.price)
					.font(.caption.bold())
					.padding(.horizontal, 12)
					.padding(.vertical, 6)
					.background(Color(uiColor: .tertiarySystemFill))
					.clipShape(Capsule())
			}
			.buttonStyle(.borderless)
		}
		.padding(.vertical, 4)
	}

	private func _formattedSize(_ bytes: Int64) -> String {
		let formatter = ByteCountFormatter()
		formatter.countStyle = .file
		return formatter.string(fromByteCount: bytes)
	}
}

class AppStoreSearchViewModel: ObservableObject {
	@Published var results: [AppSearchResult] = []
	@Published var isSearching = false
	@Published var errorMessage: String?
	@Published var hasSearched = false

	private let _service = AppStoreSearchService.shared
	private var _searchTask: Task<Void, Never>?

	static func accountCountry() -> String {
		let codes = Set(AppStoreStorefront.countryCodes)
		let candidates = [AppStoreKeychain.load()?.countryCode, Locale.current.region?.identifier]
		return candidates
			.compactMap { $0?.uppercased() }
			.first(where: codes.contains)?
			.lowercased() ?? "us"
	}

	func search(term: String, country: String) {
		_searchTask?.cancel()
		errorMessage = nil
		hasSearched = true

		guard !term.trimmingCharacters(in: .whitespaces).isEmpty else {
			results = []
			return
		}

		isSearching = true

		_searchTask = Task { @MainActor in
			do {
				let searchResults = try await _service.results(for: term, country: country)
				if !Task.isCancelled {
					results = searchResults
					isSearching = false
				}
			} catch {
				if !Task.isCancelled {
					errorMessage = error.localizedDescription
					isSearching = false
				}
			}
		}
	}
}
