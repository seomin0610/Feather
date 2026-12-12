//
//  BackupView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct BackupView: View {
	@Environment(\.dismiss) private var dismiss

	@State private var _includeCertificates = true
	@State private var _includeSettings = true
	@State private var _includeApps = false
	@State private var _encrypt = false
	@State private var _passphrase = ""
	@State private var _passphraseConfirmation = ""
	@State private var _accounts: Set<BackupAccount> = []
	@State private var _appStoreEmail: String?
	@State private var _hasAppStorePassword = false
	@State private var _hasGitHubToken = false
	@State private var _isBackingUp = false
	@State private var _progress: Double = 0
	@State private var _appsSize: Int64?

	private var _hasAccounts: Bool {
		_appStoreEmail != nil || _hasGitHubToken
	}

	private var _isPassphraseReady: Bool {
		BackupCrypto.isValidPassphrase(_passphrase) && _passphrase == _passphraseConfirmation
	}

	var body: some View {
		NBNavigationView(.localized("Back Up"), displayMode: .inline) {
			Form {
				NBSection(.localized("Contents")) {
					Toggle(isOn: .constant(true)) {
						Label(.localized("Database"), systemImage: "cylinder.split.1x2")
					}
					.disabled(true)
					Toggle(isOn: $_includeCertificates) {
						Label(.localized("Certificate Files"), systemImage: "checkmark.seal")
					}
					Toggle(isOn: $_includeSettings) {
						Label(.localized("Settings"), systemImage: "gearshape")
					}
				} footer: {
					Text(.localized("The database holds your lists of apps, certificates and sources. Certificate files are the .p12 and .mobileprovision files used for signing, without them restored certificates are removed."))
				}

				Section {
					Toggle(isOn: $_includeApps) {
						Label(.localized("App Files"), systemImage: "app.badge")
					}
				} footer: {
					if let size = _appsSize {
						Text(verbatim: .localized("Imported and signed apps, currently %@. Without them restored apps are removed unless they are already on this device.", arguments: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))
					} else {
						Text(.localized("Imported and signed apps. Without them restored apps are removed unless they are already on this device."))
					}
				}

				_encryption()
				_accountsSection()

				Section {
					Button {
						_backUp()
					} label: {
						HStack {
							Label(.localized("Create Backup"), systemImage: "externaldrive.badge.plus")
							Spacer()
							if _isBackingUp {
								ProgressView(value: _progress)
									.frame(width: 60)
							}
						}
					}
					.disabled(_isBackingUp || (_encrypt && !_isPassphraseReady))
				} footer: {
					if !_encrypt {
						Text(.localized("Certificate passwords are stored in the backup, keep it somewhere safe."))
					}
				}
			}
			.disabled(_isBackingUp)
			.toolbar {
				NBToolbarButton(role: .cancel)
			}
			.interactiveDismissDisabled(_isBackingUp)
			.task {
				let appStoreEmails = AppStoreKeychain.loadAll().map(\.email)
				_appStoreEmail = appStoreEmails.isEmpty ? nil : appStoreEmails.joined(separator: ", ")
				_hasAppStorePassword = appStoreEmails.contains { AppStoreKeychain.loadPassword(for: $0) != nil }
				_hasGitHubToken = GitHubToken.isSet
				_appsSize = await Task.detached(priority: .utility) {
					[FileManager.default.unsigned, FileManager.default.signed].reduce(0) { $0 + Self._size(of: $1) }
				}.value
			}
		}
	}

	@ViewBuilder
	private func _encryption() -> some View {
		Section {
			Toggle(isOn: Binding(
				get: { _encrypt },
				set: { isOn in
					_encrypt = isOn
					if !isOn {
						_accounts = []
					}
				}
			)) {
				Label(.localized("Encrypt Backup"), systemImage: "lock")
			}

			if _encrypt {
				SecureField(.localized("Password"), text: $_passphrase)
				SecureField(.localized("Confirm Password"), text: $_passphraseConfirmation)
			}
		} footer: {
			if !_encrypt {
				Text(.localized("Encrypting protects the certificate passwords in the backup and lets you include your App Store account and GitHub token."))
			} else if !_passphrase.isEmpty && !BackupCrypto.isValidPassphrase(_passphrase) {
				Text(verbatim: .localized("Use at least %lld characters.", arguments: BackupCrypto.minimumPassphraseLength))
			} else if !_passphraseConfirmation.isEmpty && _passphrase != _passphraseConfirmation {
				Text(.localized("The passwords don't match."))
			} else {
				Text(.localized("The database, certificate files, settings and accounts are encrypted with this password, app files aren't. Without the password the backup can't be restored."))
			}
		}
	}

	@ViewBuilder
	private func _accountsSection() -> some View {
		if _encrypt && _hasAccounts {
			NBSection(.localized("Accounts")) {
				if let email = _appStoreEmail {
					Toggle(isOn: _accountBinding(
						.appStore,
						title: .localized("Include App Store Account?"),
						message: .localized("The App Store session for %@ is saved in the backup. Anyone with the backup and its password can download apps with this account.", arguments: email)
					)) {
						Label {
							VStack(alignment: .leading, spacing: 2) {
								Text(.localized("App Store Account"))
								Text(email)
									.font(.footnote)
									.foregroundStyle(.secondary)
							}
						} icon: {
							Image(systemName: "person.crop.circle")
						}
					}

					if _hasAppStorePassword && _accounts.contains(.appStore) {
						Toggle(isOn: _accountBinding(
							.appStorePassword,
							title: .localized("Include Apple ID Password?"),
							message: .localized("The Apple ID password for %@ is saved in the backup. Anyone with the backup and its password can sign in to this Apple ID.", arguments: email)
						)) {
							Label(.localized("Apple ID Password"), systemImage: "key")
						}
					}
				}

				if _hasGitHubToken {
					Toggle(isOn: _accountBinding(
						.gitHub,
						title: .localized("Include GitHub Token?"),
						message: .localized("Your GitHub token is saved in the backup. Anyone with the backup and its password can use your GitHub account with it.")
					)) {
						Label(.localized("GitHub Token"), systemImage: "chevron.left.forwardslash.chevron.right")
					}
				}
			} footer: {
				if _appStoreEmail != nil {
					Text(.localized("Only what you turn on is saved in the backup."))
						+ Text(verbatim: " ")
						+ Text(.localized("Without the Apple ID password, a restored App Store session can't be renewed once it expires."))
				} else {
					Text(.localized("Only what you turn on is saved in the backup."))
				}
			}
		}
	}

	private func _accountBinding(_ account: BackupAccount, title: String, message: String) -> Binding<Bool> {
		Binding(
			get: { _accounts.contains(account) },
			set: { isOn in
				guard isOn else {
					_accounts.remove(account)
					if account == .appStore {
						_accounts.remove(.appStorePassword)
					}
					return
				}

				let include = UIAlertAction(title: .localized("Include"), style: .destructive) { _ in
					_accounts.insert(account)
				}
				UIAlertController.showAlertWithCancel(
					title: title,
					message: message,
					style: .alert,
					actions: [include]
				)
			}
		)
	}

	private func _backUp() {
		var items: Set<BackupItem> = [.database]
		if _includeCertificates { items.insert(.certificates) }
		if _includeSettings { items.insert(.settings) }
		if _includeApps { items.insert(.apps) }
		let accounts = _encrypt ? _accounts : []
		let passphrase = _encrypt ? _passphrase : nil

		_progress = 0
		_isBackingUp = true

		Task { @MainActor in
			do {
				let url = try await Storage.shared.createBackup(including: items, accounts: accounts, passphrase: passphrase) { progress in
					Task { @MainActor in _progress = progress }
				}
				_isBackingUp = false
				_share(url)
			} catch {
				_isBackingUp = false
				UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
			}
		}
	}

	private func _share(_ url: URL) {
		guard let presenter = UIApplication.topViewController() else { return }

		let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
		controller.completionWithItemsHandler = { _, _, _, _ in
			dismiss()
		}
		if let popover = controller.popoverPresentationController {
			popover.sourceView = presenter.view
			popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
			popover.permittedArrowDirections = []
		}
		presenter.present(controller, animated: true)
	}

	private static func _size(of url: URL) -> Int64 {
		guard let enumerator = FileManager.default.enumerator(
			at: url,
			includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
		) else {
			return 0
		}

		var total: Int64 = 0
		for case let file as URL in enumerator {
			guard
				let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]),
				values.isRegularFile == true
			else {
				continue
			}
			total += Int64(values.totalFileAllocatedSize ?? 0)
		}
		return total
	}
}
