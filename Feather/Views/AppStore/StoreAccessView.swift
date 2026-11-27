//
//  StoreAccessView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct StoreAccessView: View {
	@State private var _isSearchPresented = false
	@State private var _isSignInPresented = false
	@State private var _sapStatus: SAPStatus = .unknown
	@State private var _authStatus: AuthStatus = .signedOut
	@State private var _hasSAPAssets = false

	var body: some View {
		Form {
			_statusSection()
			_searchSection()
			_infoSection()
		}
		.navigationTitle(.localized("App Store Download"))
		.sheet(isPresented: $_isSearchPresented) {
			AppStoreSearchView()
		}
		.sheet(isPresented: $_isSignInPresented, onDismiss: {
			Task { await _checkStatuses() }
		}) {
			NavigationStack {
				AppStoreAccountView {
					_isSignInPresented = false
				}
			}
		}
		.task {
			await _checkStatuses()
		}
	}
}

extension StoreAccessView {
	@ViewBuilder
	private func _statusSection() -> some View {
		NBSection(.localized("Status")) {
			HStack {
				Label(.localized("Apple ID"), systemImage: "person.crop.circle")
				Spacer()
				_authBadge()
			}

			HStack {
				Label(.localized("SAP Machine"), systemImage: "cpu")
				Spacer()
				_sapBadge()
			}

			NavigationLink(destination: SAPAssetsView()) {
				HStack {
					Label(.localized("SAP Assets"), systemImage: "externaldrive")
					Spacer()
					_sapAssetBadge()
				}
			}
		} footer: {
			if !_sapFailureFooter.isEmpty {
				Text(_sapFailureFooter)
			}
		}
	}

	@ViewBuilder
	private func _searchSection() -> some View {
		NBSection(.localized("Actions")) {
			Button {
				_isSearchPresented = true
			} label: {
				Label(.localized("Search App Store"), systemImage: "magnifyingglass")
			}
			.foregroundColor(_hasSAPAssets ? .accentColor : .disabled())
			.disabled(!_hasSAPAssets)

			if _authStatus == .signedOut {
				Button {
					_isSignInPresented = true
				} label: {
					Label(.localized("Sign In with Apple ID"), systemImage: "person.badge.plus")
				}
				.foregroundColor(_hasSAPAssets ? .accentColor : .disabled())
				.disabled(!_hasSAPAssets)
			} else {
				NavigationLink(destination: AppStoreAccountView()) {
					Label(.localized("Account Settings"), systemImage: "person.crop.circle")
				}
			}
		} footer: {
			if !_hasSAPAssets {
				Text(.localized("Download the SAP assets before signing in."))
			}
		}
	}

	@ViewBuilder
	private func _infoSection() -> some View {
		NBSection(.localized("Information")) {
			VStack(alignment: .leading, spacing: 8) {
				Label {
					Text(.localized("App Store downloads require an authenticated Apple ID, SAP machine assets, and a valid SAP session."))
				} icon: {
					Image(systemName: "info.circle")
						.foregroundStyle(.blue)
				}
				.font(.subheadline)

				Label {
					Text(.localized("Downloaded apps are FairPlay encrypted. Use the Decrypt feature in the Library to decrypt them after importing."))
				} icon: {
					Image(systemName: "lock.shield")
						.foregroundStyle(.orange)
				}
				.font(.subheadline)
			}
			.padding(.vertical, 4)
		}
	}

	private var _sapFailureFooter: String {
		if case .failed(let reason) = _sapStatus {
			return .localized("SAP Machine failed to load: %@", arguments: reason)
		}
		return ""
	}

	@ViewBuilder
	private func _authBadge() -> some View {
		switch _authStatus {
		case .signedIn:
			Text(.localized("Signed In"))
				.font(.caption)
				.foregroundStyle(.green)
		case .signedOut:
			Text(.localized("Not Signed In"))
				.font(.caption)
				.foregroundStyle(.red)
		case .unknown:
			Text(.localized("Checking..."))
				.font(.caption)
				.foregroundStyle(.secondary)
		}
	}

	@ViewBuilder
	private func _sapBadge() -> some View {
		switch _sapStatus {
		case .ready:
			Text(.localized("Ready"))
				.font(.caption)
				.foregroundStyle(.green)
		case .notReady, .failed:
			Text(.localized("Not Ready"))
				.font(.caption)
				.foregroundStyle(.red)
		case .unknown:
			Text(.localized("Checking..."))
				.font(.caption)
				.foregroundStyle(.secondary)
		}
	}

	@ViewBuilder
	private func _sapAssetBadge() -> some View {
		if _hasSAPAssets {
			Text(.localized("Downloaded"))
				.font(.caption)
				.foregroundStyle(.green)
		} else {
			Text(.localized("Not Downloaded"))
				.font(.caption)
				.foregroundStyle(.orange)
		}
	}

	private func _checkStatuses() async {
		if AppStoreKeychain.load() != nil {
			_authStatus = .signedIn
		} else {
			_authStatus = .signedOut
		}

		_hasSAPAssets = SAPAssetDownloader.hasCachedAssets()

		guard _hasSAPAssets else {
			_sapStatus = .notReady
			return
		}
		_sapStatus = .unknown
		switch await SAPMachineManager.shared.checkReadiness() {
		case .success:
			_sapStatus = .ready
		case .failure(let error):
			_sapStatus = .failed(String(describing: error))
		}
	}
}

extension StoreAccessView {
	enum AuthStatus {
		case signedIn
		case signedOut
		case unknown
	}

	enum SAPStatus: Equatable {
		case ready
		case notReady
		case failed(String)
		case unknown
	}
}
