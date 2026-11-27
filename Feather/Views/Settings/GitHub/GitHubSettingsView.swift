//
//  GitHubSettingsView.swift
//  Feather
//

import SwiftUI
import NimbleViews
import NukeUI

struct GitHubSettingsView: View {
	@State private var _savedToken: String? = GitHubToken.current
	@State private var _input = ""
	@State private var _user: GitHubClient.User?
	@State private var _rateLimit: GitHubClient.RateLimit?
	@State private var _isWorking = false
	@State private var _error: String?

	private static let _fineGrainedURL = URL(string: "https://github.com/settings/personal-access-tokens/new")!
	private static let _classicURL = URL(string: "https://github.com/settings/tokens/new?scopes=repo&description=Feather")!

	var body: some View {
		Form {
			if let token = _savedToken {
				_accountSection(token)
			} else {
				_tokenEntrySection
			}

			_rateLimitSection

			NBSection(.localized("Create a Token")) {
				Link(destination: Self._fineGrainedURL) {
					Label(.localized("Fine-grained Token (Recommended)"), systemImage: "key.horizontal")
				}
				Link(destination: Self._classicURL) {
					Label(.localized("Classic Token"), systemImage: "key")
				}
			} footer: {
				Text(.localized("Public repositories only: a fine-grained token with no permissions is enough. For private repositories, give it access to those repositories with \"Contents: Read-only\", or use a classic token with the \"repo\" scope."))
			}
		}
		.navigationTitle(.localized("GitHub"))
		.navigationBarTitleDisplayMode(.inline)
		.task { await _refresh() }
		.refreshable { await _refresh() }
	}

	private var _tokenEntrySection: some View {
		NBSection(.localized("Personal Access Token")) {
			SecureField("github_pat_… / ghp_…", text: $_input)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()
				.textContentType(.password)
				.onSubmit { Task { await _save() } }

			Button {
				if let text = UIPasteboard.general.string {
					_input = text.trimmingCharacters(in: .whitespacesAndNewlines)
				}
			} label: {
				Label(.localized("Paste from Clipboard"), systemImage: "doc.on.clipboard")
			}

			Button {
				Task { await _save() }
			} label: {
				HStack {
					Text(.localized("Save"))
					if _isWorking {
						Spacer()
						ProgressView()
					}
				}
			}
			.disabled(_input.trimmingCharacters(in: .whitespaces).isEmpty || _isWorking)
		} footer: {
			if let _error {
				Text(_error).foregroundStyle(.red)
			} else {
				Text(.localized("Without a token GitHub allows 60 requests an hour per network. With one it's 5,000, and private repositories you can access will work. The token is stored in the keychain on this device only."))
			}
		}
	}

	private func _accountSection(_ token: String) -> some View {
		NBSection(.localized("Account")) {
			HStack(spacing: 12) {
				LazyImage(url: _user?.avatar_url) { state in
					if let image = state.image {
						image.resizable().aspectRatio(contentMode: .fill)
					} else {
						Image("GitHubMark")
							.renderingMode(.template)
							.resizable()
							.padding(8)
							.foregroundStyle(.secondary)
					}
				}
				.frame(width: 40, height: 40)
				.background(Color(.quaternarySystemFill))
				.clipShape(Circle())

				VStack(alignment: .leading, spacing: 2) {
					Text(_user?.login ?? String.localized("Checking…"))
						.font(.headline)
					Text(GitHubToken.masked(token))
						.font(.caption.monospaced())
						.foregroundStyle(.secondary)
				}
			}

			Button(.localized("Remove Token"), systemImage: "trash", role: .destructive) {
				GitHubToken.clear()
				_savedToken = nil
				_user = nil
				Task { await _refresh() }
			}
		} footer: {
			if let _error {
				Text(_error).foregroundStyle(.red)
			}
		}
	}

	@ViewBuilder
	private var _rateLimitSection: some View {
		if let limit = _rateLimit {
			NBSection(.localized("Rate Limit")) {
				VStack(alignment: .leading, spacing: 8) {
					HStack {
						Text(.localized("Remaining"))
						Spacer()
						Text("\(limit.remaining.formatted()) / \(limit.limit.formatted())")
							.monospacedDigit()
							.foregroundStyle(.secondary)
					}
					ProgressView(value: Double(limit.remaining), total: Double(max(limit.limit, 1)))
						.tint(limit.remaining < limit.limit / 10 ? .orange : .accentColor)
				}
				LabeledContent(.localized("Resets At")) {
					Text(limit.reset, format: .dateTime.hour().minute())
				}
			}
		}
	}

	private func _save() async {
		let token = _input.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !token.isEmpty else { return }

		_isWorking = true
		_error = nil
		defer { _isWorking = false }

		do {
			let user = try await GitHubClient.shared.user(token: token)
			guard GitHubToken.save(token) else {
				_error = String.localized("Couldn't save the token to the keychain.")
				return
			}
			_savedToken = token
			_user = user
			_input = ""
			UINotificationFeedbackGenerator().notificationOccurred(.success)
			_rateLimit = try? await GitHubClient.shared.rateLimit()
		} catch {
			UINotificationFeedbackGenerator().notificationOccurred(.error)
			_error = error.localizedDescription
		}
	}

	private func _refresh() async {
		_error = nil
		if let token = _savedToken {
			do {
				_user = try await GitHubClient.shared.user(token: token)
			} catch {
				_error = error.localizedDescription
			}
		}
		_rateLimit = try? await GitHubClient.shared.rateLimit()
	}
}
