//
//  BackupRestoreView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct BackupRestoreView: View {
	@State private var _isImportingDatabasePresenting = false
	@State private var _isBackupPresenting = false
	@State private var _isPreparingRestore = false
	@State private var _preparedRestore: PreparedRestore?
	@State private var _lockedRestore: PreparedRestore?
	@State private var _isPassphrasePresenting = false
	@State private var _passphrase = ""
	@State private var _passphraseMessage = ""

	var body: some View {
		NBList(.localized("Backup & Restore")) {
			_backup()
		}
		.sheet(isPresented: $_isImportingDatabasePresenting) {
			FileImporterRepresentableView(
				allowedContentTypes: [.data],
				onDocumentsPicked: { urls in
					_isImportingDatabasePresenting = false
					guard let url = urls.first else { return }
					_restore(from: url)
				}
			)
			.ignoresSafeArea()
		}
		.sheet(isPresented: $_isBackupPresenting) {
			BackupView()
		}
		.sheet(item: $_preparedRestore) { prepared in
			RestoreView(prepared: prepared)
		}
		.alert(.localized("Encrypted Backup"), isPresented: $_isPassphrasePresenting) {
			SecureField(.localized("Password"), text: $_passphrase)
			Button(.localized("Cancel"), role: .cancel) {
				_cancelUnlock()
			}
			Button(.localized("Continue")) {
				_unlock()
			}
			.disabled(_passphrase.isEmpty)
		} message: {
			Text(_passphraseMessage)
		}
	}
}

extension BackupRestoreView {
	@ViewBuilder
	private func _backup() -> some View {
		Section {
			Button(.localized("Back Up"), systemImage: "externaldrive.badge.plus") {
				_isBackupPresenting = true
			}
			Button {
				_isImportingDatabasePresenting = true
			} label: {
				HStack {
					Label(.localized("Restore"), systemImage: "arrow.counterclockwise")
					Spacer()
					if _isPreparingRestore {
						ProgressView()
					}
				}
			}
			.disabled(_isPreparingRestore)

			if Storage.hasFeatherPlusData {
				Button(.localized("Migrate from FeatherPlus"), systemImage: "arrow.down.doc") {
					ResetView.resetAlert(
						title: .localized("Migrate from FeatherPlus"),
						message: .localized("FeatherPlus data was found. Migrating replaces the current apps, certificates and sources with it and restarts the app.")
					) {
						UserDefaults.standard.set(true, forKey: Storage.pendingFeatherPlusMigrationKey)
					}
				}
			}
		} footer: {
			Text(.localized("A backup holds your lists of apps, certificates and sources, the certificate files and settings, and optionally the app files. When restoring you can see what the backup holds and pick what to bring back. Database files exported by older versions can still be restored."))
		}
	}

	private func _restore(from url: URL) {
		guard let kind = Storage.fileKind(at: url) else {
			UIAlertController.showAlertWithOk(
				title: .localized("Restore"),
				message: .localized("This file isn't a Feather backup or database.")
			)
			return
		}

		_isPreparingRestore = true
		Task { @MainActor in
			do {
				let prepared = switch kind {
				case .backup: try await Storage.prepareRestore(from: url)
				case .database: try await Storage.prepareDatabaseRestore(from: url)
				}
				_isPreparingRestore = false
				try? await Task.sleep(nanoseconds: 500_000_000)
				if prepared.isLocked {
					_lockedRestore = prepared
					_passphrase = ""
					_passphraseMessage = .localized("This backup is encrypted. Enter its password.")
					_isPassphrasePresenting = true
				} else {
					_preparedRestore = prepared
				}
			} catch {
				_isPreparingRestore = false
				UIAlertController.showAlertWithOk(title: .localized("Restore"), message: error.localizedDescription)
			}
		}
	}

	private func _unlock() {
		guard let locked = _lockedRestore else { return }
		let passphrase = _passphrase
		_passphrase = ""
		_isPreparingRestore = true

		Task { @MainActor in
			do {
				let prepared = try await Storage.unlockRestore(locked, passphrase: passphrase)
				_lockedRestore = nil
				_isPreparingRestore = false
				_preparedRestore = prepared
			} catch BackupError.wrongPassphrase {
				_isPreparingRestore = false
				_passphraseMessage = .localized("The password is incorrect.")
				_isPassphrasePresenting = true
			} catch {
				_isPreparingRestore = false
				_cancelUnlock()
				UIAlertController.showAlertWithOk(title: .localized("Restore"), message: error.localizedDescription)
			}
		}
	}

	private func _cancelUnlock() {
		_passphrase = ""
		if let locked = _lockedRestore {
			Storage.discardPreparedRestore(locked)
		}
		_lockedRestore = nil
	}
}
