//
//  RestoreView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct RestoreView: View {
	@Environment(\.dismiss) private var dismiss

	let prepared: PreparedRestore

	@State private var _preview: BackupPreview?
	@State private var _selection = RestoreSelection()
	@State private var _mode: RestoreMode = .merge
	@State private var _isRestoring = false

	var body: some View {
		NBNavigationView(.localized("Restore"), displayMode: .inline) {
			Form {
				if let preview = _preview {
					_info(preview)
					_modePicker()
					_section(.localized("Sources"), items: preview.sources, selection: $_selection.sources)
					_section(.localized("Certificates"), items: preview.certificates, selection: $_selection.certificates)
					_section(.localized("Imported"), items: preview.importedApps, selection: $_selection.importedApps)
					_section(.localized("Signed"), items: preview.signedApps, selection: $_selection.signedApps)
					_section(
						.localized("Accounts"),
						items: preview.accounts,
						selection: $_selection.accounts,
						footer: .localized("Restoring an account replaces the one signed in now and restarts the app.")
					)
					if preview.settingsCount > 0 {
						_settings(preview)
					}
				} else {
					ProgressView()
						.frame(maxWidth: .infinity)
				}
			}
			.disabled(_isRestoring)
			.toolbar {
				NBToolbarButton(role: .cancel)

				if _isRestoring {
					ToolbarItem(placement: .confirmationAction) {
						ProgressView()
					}
				} else {
					NBToolbarButton(
						.localized("Restore"),
						style: .text,
						placement: .confirmationAction,
						isDisabled: _selection.isEmpty
					) {
						_confirmRestore()
					}
				}
			}
			.interactiveDismissDisabled(_isRestoring)
		}
		.task {
			_load()
		}
		.onDisappear {
			if !_isRestoring {
				Storage.discardPreparedRestore(prepared)
			}
		}
	}

	@ViewBuilder
	private func _info(_ preview: BackupPreview) -> some View {
		Section {
			if let date = preview.createdAt {
				LabeledContent(.localized("Created"), value: date.formatted(date: .abbreviated, time: .shortened))
			}
			if let version = preview.appVersion {
				LabeledContent(.localized("Version"), value: version)
			}
		}
	}

	@ViewBuilder
	private func _modePicker() -> some View {
		Section {
			Picker(.localized("Restore Mode"), selection: $_mode) {
				Text(.localized("Merge")).tag(RestoreMode.merge)
				Text(.localized("Replace")).tag(RestoreMode.replace)
			}
			.pickerStyle(.segmented)
			.listRowBackground(Color.clear)
			.listRowInsets(EdgeInsets())
		} footer: {
			switch _mode {
			case .merge:
				Text(.localized("Selected entries are added to your current data, the ones already in Feather are overwritten. Everything else stays."))
			case .replace:
				Text(.localized("Your current sources, certificates and apps are removed and replaced with the selected entries."))
			}
		}
	}

	@ViewBuilder
	private func _section(
		_ title: String,
		items: [BackupPreview.Item],
		selection: Binding<Set<String>>,
		footer: String? = nil
	) -> some View {
		if !items.isEmpty {
			let restorable = items.filter(\.isAvailable).map(\.id)

			Section {
				ForEach(items) { item in
					_row(item, isSelected: selection.wrappedValue.contains(item.id)) {
						if selection.wrappedValue.contains(item.id) {
							selection.wrappedValue.remove(item.id)
						} else {
							selection.wrappedValue.insert(item.id)
						}
					}
				}
			} header: {
				HStack {
					Text(verbatim: "\(title) (\(selection.wrappedValue.count)/\(items.count))")
					Spacer()
					if !restorable.isEmpty {
						let isAllSelected = selection.wrappedValue.count == restorable.count
						Button(isAllSelected ? .localized("Deselect All") : .localized("Select All")) {
							selection.wrappedValue = isAllSelected ? [] : Set(restorable)
						}
						.font(.footnote)
						.textCase(nil)
					}
				}
			} footer: {
				if let footer {
					Text(footer)
				}
			}
		}
	}

	private func _row(_ item: BackupPreview.Item, isSelected: Bool, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			HStack(spacing: 12) {
				Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
					.font(.title3)
					.foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

				VStack(alignment: .leading, spacing: 2) {
					Text(item.title)
						.foregroundStyle(.primary)
						.lineLimit(1)
					if let detail = item.detail, !detail.isEmpty {
						Text(detail)
							.font(.footnote)
							.foregroundStyle(.secondary)
							.lineLimit(1)
					}
				}

				Spacer(minLength: 0)

				if !item.isAvailable {
					Text(.localized("No Files"))
						.font(.footnote)
						.foregroundStyle(.secondary)
				} else if item.exists {
					Text(.localized("Already Added"))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
			}
		}
		.disabled(!item.isAvailable)
	}

	@ViewBuilder
	private func _settings(_ preview: BackupPreview) -> some View {
		Section {
			Toggle(isOn: $_selection.settings) {
				Label(.localized("Settings"), systemImage: "gearshape")
			}
		} footer: {
			Text(verbatim: .localized("%lld settings, signing options included. Restoring them replaces the current settings and restarts the app.", arguments: preview.settingsCount))
		}
	}

	private func _load() {
		do {
			let preview = try Storage.shared.previewRestore(prepared)
			_selection = RestoreSelection(
				sources: Set(preview.sources.filter(\.isAvailable).map(\.id)),
				certificates: Set(preview.certificates.filter(\.isAvailable).map(\.id)),
				importedApps: Set(preview.importedApps.filter(\.isAvailable).map(\.id)),
				signedApps: Set(preview.signedApps.filter(\.isAvailable).map(\.id)),
				accounts: Set(preview.accounts.filter(\.isAvailable).map(\.id)),
				settings: preview.settingsCount > 0
			)
			_preview = preview
		} catch {
			dismiss()
			UIAlertController.showAlertWithOk(title: .localized("Restore"), message: error.localizedDescription)
		}
	}

	private func _confirmRestore() {
		guard _mode == .replace else {
			_restore()
			return
		}
		let action = UIAlertAction(title: .localized("Replace"), style: .destructive) { _ in
			_restore()
		}
		UIAlertController.showAlertWithCancel(
			title: .localized("Replace"),
			message: .localized("Your current sources, certificates and apps are removed and replaced with the selected entries.")
				+ "\n" + .localized("This action cannot be undone. Would you like to proceed?"),
			style: .alert,
			actions: [action]
		)
	}

	private func _restore() {
		let selection = _selection
		let mode = _mode
		_isRestoring = true

		Task { @MainActor in
			do {
				try await Storage.shared.restore(prepared, selection: selection, mode: mode)
				_finishRestore(selection)
			} catch BackupError.accountsFailed {
				let ok = UIAlertAction(title: .localized("OK"), style: .default) { _ in
					_finishRestore(selection)
				}
				UIAlertController.showAlert(
					title: .localized("Restore"),
					message: BackupError.accountsFailed.localizedDescription,
					actions: [ok]
				)
			} catch {
				_isRestoring = false
				UIAlertController.showAlertWithOk(title: .localized("Restore"), message: error.localizedDescription)
			}
		}
	}

	private func _finishRestore(_ selection: RestoreSelection) {
		Storage.discardPreparedRestore(prepared)

		if selection.settings || !selection.accounts.isEmpty {
			// in-memory copies such as the signing options would otherwise write the old values back
			UIApplication.shared.suspendAndReopen()
		} else {
			_isRestoring = false
			dismiss()
		}
	}
}
