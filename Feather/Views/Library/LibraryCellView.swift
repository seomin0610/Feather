//
//  LibraryAppIconView.swift
//  Feather
//
//  Created by samara on 11.04.2025.
//

import SwiftUI
import NimbleExtensions
import NimbleViews

// MARK: - View
struct LibraryCellView: View {
	@Environment(\.horizontalSizeClass) private var horizontalSizeClass
	@Environment(\.editMode) private var editMode
	@ObservedObject private var updateManager = UpdateManager.shared
	@ObservedObject private var downloadManager = DownloadManager.shared
	@State private var _signedUpdateConfirmation: AppUpdate?
	@State private var _isSignedUpdateConfirmationPresented = false
	@State private var _isEncrypted = false

	var certInfo: Date.ExpirationInfo? {
		Storage.shared.getCertificate(from: app)?.expiration?.expirationInfo()
	}
	
	var certRevoked: Bool {
		Storage.shared.getCertificate(from: app)?.revoked == true
	}
	
	var app: AppInfoPresentable
	@Binding var selectedInfoAppPresenting: AnyApp?
	@Binding var selectedSigningAppPresenting: AnyApp?
	@Binding var selectedInstallAppPresenting: AnyApp?
	@Binding var selectedDecryptAppPresenting: AnyApp?
	@Binding var selectedAppUUIDs: Set<String>
	
	// MARK: Selections
	private var _isSelected: Bool {
		guard let uuid = app.uuid else { return false }
		return selectedAppUUIDs.contains(uuid)
	}
	
	private func _toggleSelection() {
		guard let uuid = app.uuid else { return }
		if selectedAppUUIDs.contains(uuid) {
			selectedAppUUIDs.remove(uuid)
		} else {
			selectedAppUUIDs.insert(uuid)
		}
	}
	
	// MARK: Body
	var body: some View {
		let isRegular = horizontalSizeClass != .compact
		let isEditing = editMode?.wrappedValue == .active
		
		HStack(spacing: 18) {
			if isEditing && isRegular {
				Button {
					_toggleSelection()
				} label: {
					Image(systemName: _isSelected ? "checkmark.circle.fill" : "circle")
						.foregroundColor(_isSelected ? .accentColor : .secondary)
						.font(.title2)
				}
				.buttonStyle(.borderless)
			}
			
			_appIcon(for: app)
			
			NBTitleWithSubtitleView(
				title: app.name ?? .localized("Unknown"),
				subtitle: _desc,
				linelimit: 0
			)
			
			if !isEditing {
				_buttonActions(for: app)
			}
		}
		.padding(isRegular ? 12 : 0)
		.background(
			isRegular
				? RoundedRectangle(cornerRadius: 18, style: .continuous)
				.fill(_isSelected && isEditing ? Color.accentColor.opacity(0.1) : Color(.quaternarySystemFill))
				: nil
		)
		.contentShape(Rectangle())
		.gesture(
			TapGesture().onEnded { if isEditing { _toggleSelection() } },
			including: isEditing && !isRegular ? .subviews : .all
		)
		.swipeActions {
			if !isEditing {
				_actions(for: app)
			}
		}
		.contextMenu {
			if !isEditing {
				_contextActions(for: app)
			}
		}
		.task(id: "\(app.uuid ?? "")-\(selectedDecryptAppPresenting == nil)") {
			guard !app.isSigned, selectedDecryptAppPresenting == nil else { return }
			_isEncrypted = await Self._checkEncrypted(app)
		}
		.confirmationDialog(
			.localized("Update Available"),
			isPresented: $_isSignedUpdateConfirmationPresented,
			titleVisibility: .visible
		) {
			Button(.localized("Install Current Version"), systemImage: "square.and.arrow.down") {
				selectedInstallAppPresenting = AnyApp(base: app)
			}
			if let update = _signedUpdateConfirmation {
				Button(.localized("Download Update"), systemImage: "arrow.down.circle") {
					_startUpdateDownload(update)
				}
			}
			Button(.localized("Cancel"), role: .cancel) {}
		} message: {
			if let update = _signedUpdateConfirmation {
				Text(verbatim: "\(update.appName) \(update.remoteVersion)")
			}
		}
	}
	
	private var _desc: String {
		if let version = app.version, let id = app.identifier {
			return "\(version) • \(id)"
		} else {
			return .localized("Unknown")
		}
	}
}


// MARK: - Extension: View
extension LibraryCellView {
	private func _appIcon(for app: AppInfoPresentable) -> some View {
		let hasUpdate = updateManager.update(for: app) != nil
		let showsLock = _isEncrypted && !app.isSigned
		return FRAppIconView(app: app, size: 57)
			.overlay(alignment: .topTrailing) {
				if hasUpdate {
					_iconBadge("arrow.down.circle.fill", tint: .accentColor)
						.offset(x: 5, y: -5)
						.accessibilityLabel(.localized("Update Available"))
				} else if showsLock {
					_iconBadge("lock.circle.fill", tint: .orange)
						.offset(x: 5, y: -5)
						.accessibilityLabel(.localized("Encrypted"))
				}
			}
			.overlay(alignment: .topLeading) {
				if hasUpdate && showsLock {
					_iconBadge("lock.circle.fill", tint: .orange)
						.offset(x: -5, y: -5)
						.accessibilityLabel(.localized("Encrypted"))
				}
			}
	}
	
	private func _iconBadge(_ systemName: String, tint: Color) -> some View {
		Image(systemName: systemName)
			.font(.system(size: 18, weight: .semibold))
			.symbolRenderingMode(.palette)
			.foregroundStyle(.white, tint)
			.background(
				Circle()
					.fill(Color(.systemBackground))
					.frame(width: 20, height: 20)
			)
	}
	
	@ViewBuilder
	private func _actions(for app: AppInfoPresentable) -> some View {
		Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
			Storage.shared.deleteApp(for: app)
		}
	}
	
	@ViewBuilder
	private func _contextActions(for app: AppInfoPresentable) -> some View {
		if let update = updateManager.update(for: app) {
			Section {
				Button(.localized("Update"), systemImage: "arrow.down.circle") {
					if app.isSigned {
						_signedUpdateConfirmation = update
						_isSignedUpdateConfirmationPresented = true
					} else {
						_startUpdateDownload(update)
					}
				}
			}
		}
		
		Section {
			if app.isSigned {
				if let id = app.identifier {
					Button(.localized("Open"), systemImage: "app.badge.checkmark") {
						UIApplication.openApp(with: id)
					}
				}
				Button(.localized("Install"), systemImage: "square.and.arrow.down") {
					selectedInstallAppPresenting = AnyApp(base: app)
				}
				Button(.localized("Re-sign"), systemImage: "signature") {
					selectedSigningAppPresenting = AnyApp(base: app)
				}
			} else {
				Button(.localized("Sign"), systemImage: "signature") {
					selectedSigningAppPresenting = AnyApp(base: app)
				}
				Button(.localized("Install"), systemImage: "square.and.arrow.down") {
					selectedInstallAppPresenting = AnyApp(base: app)
				}
			}
		}
		
		Section {
			if !app.isSigned && _isEncrypted {
				Button(.localized("Decrypt"), systemImage: "lock.open") {
					selectedDecryptAppPresenting = AnyApp(base: app)
				}
			}
			Button(.localized("Export"), systemImage: "square.and.arrow.up") {
				selectedInstallAppPresenting = AnyApp(base: app, archive: true)
			}
			Button(.localized("Get Info"), systemImage: "info.circle") {
				selectedInfoAppPresenting = AnyApp(base: app)
			}
		}
		
		Section {
			_actions(for: app)
		}
	}
	
	@MainActor
	private static func _checkEncrypted(_ app: AppInfoPresentable) async -> Bool {
		guard let bundle = Storage.shared.getAppDirectory(for: app) else { return false }
		return await Task.detached(priority: .utility) {
			guard
				let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any],
				let executable = info["CFBundleExecutable"] as? String
			else { return false }
			return LCMachOIsEncrypted(bundle.appendingPathComponent(executable).path)
		}.value
	}
	
	@ViewBuilder
	private func _buttonActions(for app: AppInfoPresentable) -> some View {
		Group {
			if let update = updateManager.update(for: app) {
				if let download = updateManager.download(for: update) {
					UpdateDownloadProgressView(download: download)
				} else if app.isSigned {
					Button {
						_signedUpdateConfirmation = update
						_isSignedUpdateConfirmationPresented = true
					} label: {
						FRExpirationPillView(
							title: .localized("Update"),
							revoked: false,
							expiration: nil
						)
					}
				} else {
					Button {
						_startUpdateDownload(update)
					} label: {
						FRExpirationPillView(
							title: .localized("Update"),
							revoked: false,
							expiration: nil
						)
					}
				}
			} else if app.isSigned {
				Button {
					selectedInstallAppPresenting = AnyApp(base: app)
				} label: {
					FRExpirationPillView(
						title: .localized("Install"),
						revoked: certRevoked,
						expiration: certInfo
					)
				}
			} else {
				Button {
					selectedSigningAppPresenting = AnyApp(base: app)
				} label: {
					FRExpirationPillView(
						title: .localized("Sign"),
						revoked: false,
						expiration: nil
					)
				}
			}
		}
		.buttonStyle(.borderless)
	}
	
	private func _startUpdateDownload(_ update: AppUpdate) {
		updateManager.startUpdate(update)
	}
}
