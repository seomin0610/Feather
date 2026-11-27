//
//  GitHubImportView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct GitHubImportView: View {
	@ObservedObject private var _store = GitHubSourcesStore.shared

	@State private var _input = ""
	@State private var _path: [GitHubRepository] = []
	@State private var _error: String?
	@FocusState private var _isFocused: Bool

	var body: some View {
		NavigationStack(path: $_path) {
			Form {
				Section {
					HStack {
						Image("GitHubMark")
							.renderingMode(.template)
							.resizable()
							.frame(width: 18, height: 18)
							.foregroundStyle(.secondary)
						TextField(.localized("owner/repository or GitHub link"), text: $_input)
							.textInputAutocapitalization(.never)
							.autocorrectionDisabled()
							.keyboardType(.URL)
							.submitLabel(.search)
							.focused($_isFocused)
							.onSubmit(_open)
						if !_input.isEmpty {
							Button {
								_input = ""
							} label: {
								Image(systemName: "xmark.circle.fill")
									.foregroundStyle(.tertiary)
							}
							.buttonStyle(.borderless)
						}
					}

					Button(.localized("Paste from Clipboard"), systemImage: "doc.on.clipboard") {
						if let text = UIPasteboard.general.string {
							_input = text
							_open()
						}
					}

					Button(.localized("Find Releases"), systemImage: "magnifyingglass") {
						_open()
					}
					.disabled(_input.trimmingCharacters(in: .whitespaces).isEmpty)
				} footer: {
					if let _error {
						Text(_error).foregroundStyle(.red)
					} else {
						Text(.localized("Only public repositories with .ipa files attached to their releases are supported."))
					}
				}

				if !_store.repositories.isEmpty {
					NBSection(.localized("Saved Repositories"), secondary: _store.repositories.count.description) {
						ForEach(_store.repositories) { repository in
							NavigationLink(value: repository) {
								GitHubSourceCellView(repository: repository)
							}
						}
					}
				}
			}
			.navigationTitle(.localized("Import from GitHub"))
			.navigationBarTitleDisplayMode(.inline)
			.navigationDestination(for: GitHubRepository.self) { repository in
				GitHubReleasesView(repository: repository)
			}
			.toolbar {
				NBToolbarButton(role: .close)
			}
			.onAppear { _isFocused = _store.repositories.isEmpty }
			.task { await _store.refreshLatest() }
		}
	}

	private func _open() {
		do {
			let repository = try GitHubRepository(parsing: _input)
			_error = nil
			_isFocused = false
			_path.append(repository)
		} catch {
			_error = error.localizedDescription
		}
	}
}
