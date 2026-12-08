//
//  AppInspectorSections.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct AppInspectorSections: View {
	var app: AppInfoPresentable
	@State private var _inspection: AppInspection?

	private static let _palette: [Color] = [.accentColor, .orange, .purple, .green, .pink, .teal, .gray]

	var body: some View {
		if let inspection = _inspection {
			_sizeSection(inspection)
			_compatibilitySection(inspection)
			_permissionsSection(inspection)
			_featuresSection(inspection)
		} else {
			Section {
				HStack {
					Spacer()
					ProgressView()
					Spacer()
				}
			}
			.task {
				guard let bundle = Storage.shared.getAppDirectory(for: app) else { return }
				let result = await Task.detached(priority: .userInitiated) { AppInspector.inspect(bundle) }.value
				withAnimation(.smooth) { _inspection = result }
			}
		}
	}

	private func _bytes(_ value: Int64) -> String {
		ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
	}

	@ViewBuilder
	private func _sizeSection(_ inspection: AppInspection) -> some View {
		if inspection.watchApp != nil {
			NBSection(.localized("Size")) {
				_sizeRows(inspection)
			} footer: {
				Text(.localized("You can make the app smaller by removing the Apple Watch app in the signing options."))
			}
		} else {
			NBSection(.localized("Size")) {
				_sizeRows(inspection)
			}
		}
	}

	@ViewBuilder
	private func _sizeRows(_ inspection: AppInspection) -> some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(_bytes(inspection.totalBytes))
				.font(.title2.weight(.semibold))
			GeometryReader { proxy in
				HStack(spacing: 2) {
					ForEach(Array(inspection.sizeBreakdown.enumerated()), id: \.element.id) { index, slice in
						Rectangle()
							.fill(Self._palette[index % Self._palette.count])
							.frame(width: max(3, proxy.size.width * CGFloat(slice.bytes) / CGFloat(max(1, inspection.totalBytes))))
					}
				}
				.clipShape(Capsule())
			}
			.frame(height: 12)
		}
		.padding(.vertical, 4)

		ForEach(Array(inspection.sizeBreakdown.enumerated()), id: \.element.id) { index, slice in
			LabeledContent {
				Text(_bytes(slice.bytes))
			} label: {
				Label {
					Text(slice.label)
				} icon: {
					Image(systemName: slice.systemImage)
						.foregroundStyle(Self._palette[index % Self._palette.count])
				}
			}
		}
	}

	@ViewBuilder
	private func _compatibilitySection(_ inspection: AppInspection) -> some View {
		if inspection.isEncrypted {
			NBSection(.localized("Compatibility")) {
				_compatibilityRows(inspection)
			} footer: {
				Text(.localized("Encrypted apps won't open after signing. Decrypt it first or use a decrypted IPA."))
			}
		} else {
			NBSection(.localized("Compatibility")) {
				_compatibilityRows(inspection)
			}
		}
	}

	@ViewBuilder
	private func _compatibilityRows(_ inspection: AppInspection) -> some View {
		if !inspection.devices.isEmpty {
			LabeledContent(.localized("Made For"), value: ListFormatter.localizedString(byJoining: inspection.devices))
		}
		if !inspection.architectures.isEmpty {
			LabeledContent(.localized("Architectures"), value: inspection.architectures.joined(separator: ", "))
		}
		if let sdk = inspection.builtWithSDK {
			LabeledContent(.localized("Built For"), value: sdk)
		}
		if let xcode = inspection.builtWithXcode {
			LabeledContent(.localized("Built With"), value: xcode)
		}
		LabeledContent(.localized("App Store Encryption")) {
			HStack(spacing: 6) {
				Image(systemName: inspection.isEncrypted ? "lock.fill" : "lock.open")
				Text(inspection.isEncrypted ? String.localized("Encrypted") : String.localized("Decrypted"))
			}
			.foregroundStyle(inspection.isEncrypted ? .red : .green)
		}
	}

	@ViewBuilder
	private func _permissionsSection(_ inspection: AppInspection) -> some View {
		NBSection(.localized("Permissions It Can Ask For")) {
			if inspection.permissions.isEmpty {
				Text(.localized("This app doesn't ask for any permissions."))
					.foregroundStyle(.secondary)
			} else {
				ForEach(inspection.permissions) { permission in
					VStack(alignment: .leading, spacing: 2) {
						Text(.localized(permission.name))
						if !permission.reason.isEmpty {
							Text(permission.reason)
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
					}
				}
			}
		}
	}

	@ViewBuilder
	private func _featuresSection(_ inspection: AppInspection) -> some View {
		if inspection.languages.isEmpty {
			NBSection(.localized("Features")) {
				_featureRows(inspection)
			}
		} else {
			NBSection(.localized("Features")) {
				_featureRows(inspection)
			} footer: {
				Text(ListFormatter.localizedString(byJoining: inspection.languages))
			}
		}
	}

	@ViewBuilder
	private func _featureRows(_ inspection: AppInspection) -> some View {
		LabeledContent(.localized("Shows in Files"), value: inspection.supportsFiles ? String.localized("Yes") : String.localized("No"))
		if !inspection.backgroundModes.isEmpty {
			LabeledContent(.localized("Runs in Background For"), value: ListFormatter.localizedString(byJoining: inspection.backgroundModes.map { String.localized($0) }))
		}
		if !inspection.urlSchemes.isEmpty {
			LabeledContent(.localized("Link Schemes"), value: inspection.urlSchemes.map { "\($0)://" }.joined(separator: ", "))
		}
		LabeledContent(.localized("Languages"), value: "\(inspection.languages.count)")
	}
}
