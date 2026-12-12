//
//  AppStoreAccountView.swift
//  Feather
//

import SwiftUI
import NimbleViews
import OSLog

@MainActor
class AppStoreAccountViewModel: ObservableObject {
	@Published var email: String = ""
	@Published var password: String = ""
	@Published var twoFactorCode: String = ""

	@Published var isSigningIn: Bool = false
	@Published var isTwoFactorPresenting: Bool = false
	@Published var isAddingAccount: Bool = false
	@Published var signInCount: Int = 0

	@Published var accounts: [AppStoreAccountInfo] = []
	@Published var activeEmail: String?
	@Published var errorMessage: String?
	@Published var statusMessage: String?

	@Published var anisetteServerURL: String = AnisetteRemoteClient.serverURL
	@Published var hasSAPAssets: Bool = SAPAssetDownloader.hasCachedAssets()

	private let _controller = AppleIDSignInController()

	var accountInfo: AppStoreAccountInfo? {
		accounts.first { $0.email == activeEmail }
	}

	var showsSignInForm: Bool {
		accounts.isEmpty || isAddingAccount
	}

	init() {
		reloadAccounts()
	}

	func reloadAccounts() {
		accounts = AppStoreKeychain.loadAll()
		activeEmail = AppStoreKeychain.load()?.email
	}

	func switchAccount(to email: String) {
		AppStoreKeychain.setActive(email: email)
		reloadAccounts()
	}

	func startAddingAccount() {
		email = ""
		password = ""
		errorMessage = nil
		statusMessage = nil
		isAddingAccount = true
	}

	func cancelAddingAccount() {
		isAddingAccount = false
		password = ""
		errorMessage = nil
		statusMessage = nil
	}

	private func _finishSignIn(_ account: AppStoreAccountInfo) {
		AppStoreKeychain.setActive(email: account.email)
		reloadAccounts()
		isAddingAccount = false
		statusMessage = nil
		email = ""
		password = ""
		signInCount += 1
	}

	func refreshSAPAssets() {
		hasSAPAssets = SAPAssetDownloader.hasCachedAssets()
	}

	func signIn() {
		refreshSAPAssets()
		guard hasSAPAssets else {
			errorMessage = .localized("Download the SAP assets before signing in.")
			return
		}
		guard !email.isEmpty, !password.isEmpty else {
			errorMessage = .localized("Please enter your Apple ID and password.")
			return
		}

		errorMessage = nil
		statusMessage = .localized("Signing in…")
		isSigningIn = true

		Task {
			do {
				let account = try await _controller.signIn(email: email, password: password)
				_finishSignIn(account)
				Logger.misc.info("AppStore: sign-in completed")
			} catch AppStoreLoginError.twoFactorRequired(let authType) {
				statusMessage = nil
				isTwoFactorPresenting = true
				Logger.misc.info("AppStore: 2FA required (\(String(describing: authType)))")
			} catch {
				statusMessage = nil
				errorMessage = error.localizedDescription
				Logger.misc.error("AppStore: sign-in failed — \(error.localizedDescription)")
			}
			isSigningIn = false
		}
	}

	func submitTwoFactorCode() {
		guard !twoFactorCode.isEmpty else { return }

		errorMessage = nil
		statusMessage = .localized("Verifying…")
		isSigningIn = true

		Task {
			do {
				let account = try await _controller.submitTwoFactorCode(twoFactorCode)
				isTwoFactorPresenting = false
				twoFactorCode = ""
				_finishSignIn(account)
			} catch {
				statusMessage = nil
				errorMessage = error.localizedDescription
			}
			isSigningIn = false
		}
	}

	func signOut(_ email: String) {
		AppStoreKeychain.delete(email: email)
		if let next = AppStoreKeychain.load() {
			AppStoreKeychain.setActive(email: next.email)
		}
		reloadAccounts()
		if accounts.isEmpty {
			isAddingAccount = false
		}
		password = ""
		statusMessage = nil
		errorMessage = nil
		Logger.misc.info("AppStore: signed out")
	}

	func saveAnisetteServer() {
		let trimmed = anisetteServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
		AnisetteRemoteClient.serverURL = trimmed.isEmpty
			? AnisetteRemoteClient.defaultServerURL
			: trimmed
		anisetteServerURL = AnisetteRemoteClient.serverURL
	}
}

struct AppStoreAccountView: View {
	@StateObject private var _viewModel = AppStoreAccountViewModel()
	var onSignedIn: (() -> Void)? = nil

	var body: some View {
		NBList(.localized("App Store")) {
			if !_viewModel.accounts.isEmpty {
				_signedInSection()
				_accountsSection()
			}

			if _viewModel.showsSignInForm {
				_signInSection()
			}

			_anisetteSection()
		}
		.onAppear {
			_viewModel.refreshSAPAssets()
			_viewModel.reloadAccounts()
		}
		.onReceive(NotificationCenter.default.publisher(for: AppStoreKeychain.didChangeNotification).receive(on: RunLoop.main)) { _ in
			_viewModel.reloadAccounts()
		}
		.onChange(of: _viewModel.signInCount) { _ in
			onSignedIn?()
		}
		.sheet(isPresented: $_viewModel.isTwoFactorPresenting) {
			_twoFactorSheet()
		}
	}
}

extension AppStoreAccountView {

	@ViewBuilder
	private func _signInSection() -> some View {
		NBSection(.localized("Apple ID")) {
			if !_viewModel.hasSAPAssets {
				NavigationLink(destination: SAPAssetsView()) {
					Label(.localized("Download SAP Assets"), systemImage: "externaldrive.badge.exclamationmark")
						.foregroundStyle(.orange)
				}
			}

			TextField(.localized("Email"), text: $_viewModel.email)
				.textContentType(.emailAddress)
				.keyboardType(.emailAddress)
				.autocapitalization(.none)
				.disableAutocorrection(true)

			SecureField(.localized("Password"), text: $_viewModel.password)
				.textContentType(.password)

			Button {
				_viewModel.signIn()
			} label: {
				HStack {
					Text(.localized("Sign In"))
					Spacer()
					if _viewModel.isSigningIn {
						ProgressView()
					}
				}
			}
			.foregroundColor(_viewModel.hasSAPAssets ? .accentColor : .disabled())
			.disabled(_viewModel.isSigningIn || !_viewModel.hasSAPAssets)

			if !_viewModel.accounts.isEmpty {
				Button(.localized("Cancel")) {
					_viewModel.cancelAddingAccount()
				}
				.disabled(_viewModel.isSigningIn)
			}
		} footer: {
			VStack(alignment: .leading, spacing: 4) {
				if !_viewModel.hasSAPAssets {
					Text(.localized("Download the SAP assets before signing in."))
						.foregroundColor(.orange)
				}
				Text(.localized("Sign in with your Apple ID to download apps from the App Store. Your credentials are sent directly to Apple and stored securely in the Keychain."))

				if let error = _viewModel.errorMessage {
					Text(error)
						.foregroundColor(.red)
				}
				if let status = _viewModel.statusMessage {
					Text(status)
						.foregroundColor(.secondary)
				}
			}
		}
	}

	@ViewBuilder
	private func _signedInSection() -> some View {
		NBSection(.localized("Apple ID")) {
			if let account = _viewModel.accountInfo {
				HStack {
					Label(.localized("Account"), systemImage: "person.circle")
					Spacer()
					Text(account.email)
						.foregroundColor(.secondary)
				}

				HStack {
					Label(.localized("DSID"), systemImage: "number")
					Spacer()
					Text(account.dsid)
						.foregroundColor(.secondary)
						.font(.footnote)
				}

				HStack {
					Label(.localized("Store Front"), systemImage: "storefront")
					Spacer()
					Text(AppStoreStorefront.displayName(for: account.storeFront))
						.foregroundColor(.secondary)
						.font(.footnote)
				}
			}

			if let email = _viewModel.activeEmail {
				Button(role: .destructive) {
					_viewModel.signOut(email)
				} label: {
					Label(.localized("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
				}
			}
		} footer: {
			Text(.localized("You are signed in. Your App Store session is stored in the Keychain."))
		}
	}

	@ViewBuilder
	private func _accountsSection() -> some View {
		NBSection(.localized("Accounts")) {
			ForEach(_viewModel.accounts, id: \.email) { account in
				Button {
					_viewModel.switchAccount(to: account.email)
				} label: {
					AppStoreAccountRow(
						account: account,
						isActive: account.email == _viewModel.activeEmail
					)
				}
				.swipeActions {
					Button(role: .destructive) {
						_viewModel.signOut(account.email)
					} label: {
						Label(.localized("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
					}
				}
			}

			if !_viewModel.isAddingAccount {
				Button {
					_viewModel.startAddingAccount()
				} label: {
					Label(.localized("Add Apple ID"), systemImage: "person.badge.plus")
				}
			}
		} footer: {
			Text(.localized("Apps download with the checked Apple ID, from the App Store of its country. Add an Apple ID from another country to download apps sold only there."))
		}
	}

	@ViewBuilder
	private func _anisetteSection() -> some View {
		NBSection(.localized("Advanced")) {
			VStack(alignment: .leading, spacing: 4) {
				Text(.localized("Anisette Server"))
					.font(.caption)
					.foregroundColor(.secondary)

				TextField(
					AnisetteRemoteClient.defaultServerURL,
					text: $_viewModel.anisetteServerURL
				)
				.keyboardType(.URL)
				.autocapitalization(.none)
				.disableAutocorrection(true)
				.onSubmit {
					_viewModel.saveAnisetteServer()
				}
			}
		} footer: {
			Text(.localized("The anisette server provides machine identity tokens required by Apple. Use the default unless you host your own."))
		}
	}

	@ViewBuilder
	private func _twoFactorSheet() -> some View {
		NavigationStack {
			Form {
				Section {
					Text(.localized("Enter the verification code from your trusted device or SMS."))
						.font(.subheadline)
						.foregroundColor(.secondary)

					TextField(.localized("Verification Code"), text: $_viewModel.twoFactorCode)
						.keyboardType(.numberPad)
						.textContentType(.oneTimeCode)
						.multilineTextAlignment(.center)
						.font(.title2.monospacedDigit())

					Button {
						_viewModel.submitTwoFactorCode()
					} label: {
						HStack {
							Spacer()
							if _viewModel.isSigningIn {
								ProgressView()
									.padding(.trailing, 8)
							}
							Text(.localized("Verify"))
								.fontWeight(.semibold)
							Spacer()
						}
					}
					.disabled(_viewModel.twoFactorCode.isEmpty || _viewModel.isSigningIn)
				}

				if let error = _viewModel.errorMessage {
					Section {
						Text(error)
							.foregroundColor(.red)
							.font(.footnote)
					}
				}
			}
			.navigationTitle(.localized("Two-Factor Authentication"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) {
						_viewModel.isTwoFactorPresenting = false
					}
				}
			}
		}
	}
}

struct AppStoreAccountRow: View {
	let account: AppStoreAccountInfo
	let isActive: Bool

	var body: some View {
		HStack(spacing: 12) {
			if let code = account.countryCode {
				Text(verbatim: AppStoreStorefront.flag(for: code))
					.font(.title2)
			} else {
				Image(systemName: "globe")
					.font(.title3)
					.foregroundStyle(.secondary)
			}

			VStack(alignment: .leading, spacing: 2) {
				Text(verbatim: account.email)
					.foregroundStyle(.primary)
				Text(verbatim: account.countryCode.map(AppStoreStorefront.countryName(for:)) ?? account.storeFront)
					.font(.caption)
					.foregroundStyle(.secondary)
			}

			Spacer()

			if isActive {
				Image(systemName: "checkmark")
					.font(.body.weight(.semibold))
					.foregroundStyle(Color.accentColor)
			}
		}
		.contentShape(Rectangle())
	}
}
