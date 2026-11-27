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
	@State private var _isBackingUp = false
	@State private var _progress: Double = 0
	@State private var _appsSize: Int64?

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
					.disabled(_isBackingUp)
				} footer: {
					Text(.localized("Certificate passwords are stored in the backup, keep it somewhere safe."))
				}
			}
			.disabled(_isBackingUp)
			.toolbar {
				NBToolbarButton(role: .cancel)
			}
			.interactiveDismissDisabled(_isBackingUp)
			.task {
				_appsSize = await Task.detached(priority: .utility) {
					[FileManager.default.unsigned, FileManager.default.signed].reduce(0) { $0 + Self._size(of: $1) }
				}.value
			}
		}
	}

	private func _backUp() {
		var items: Set<BackupItem> = [.database]
		if _includeCertificates { items.insert(.certificates) }
		if _includeSettings { items.insert(.settings) }
		if _includeApps { items.insert(.apps) }

		_progress = 0
		_isBackingUp = true

		Task { @MainActor in
			do {
				let url = try await Storage.shared.createBackup(including: items) { progress in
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
