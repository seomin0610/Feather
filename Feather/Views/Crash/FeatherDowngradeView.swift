//
//  FeatherDowngradeView.swift
//  Feather
//

import SwiftUI
import NimbleViews
import NimbleExtensions

struct FeatherDowngradeView: View {
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)],
		animation: .snappy
	) private var _certificates: FetchedResults<CertificatePair>

	@State private var _releases: [GitHubRelease] = []
	@State private var _isLoading = false
	@State private var _error: String?
	@State private var _selectedRelease: GitHubRelease?
	@State private var _selectedCertificate = UserDefaults.standard.integer(forKey: "feather.selectedCert")
	@State private var _isSigning = false

	private var _certificate: CertificatePair? {
		_certificates.indices.contains(_selectedCertificate) ? _certificates[_selectedCertificate] : nil
	}

	var body: some View {
		Form {
			_versionSection()
			_certificateSection()
			_signSection()
		}
		.navigationTitle(.localized("Downgrade Feather"))
		.navigationBarTitleDisplayMode(.inline)
		.disabled(_isSigning)
		.interactiveDismissDisabled(_isSigning)
		.refreshable { await _load(force: true) }
		.task {
			if _releases.isEmpty {
				await _load(force: false)
			}
		}
	}

	@ViewBuilder
	private func _versionSection() -> some View {
		NBSection(.localized("Version")) {
			if let _error {
				Label(_error, systemImage: "exclamationmark.triangle.fill")
					.foregroundStyle(.red)
					.textSelection(.enabled)
				Button(.localized("Retry"), systemImage: "arrow.clockwise") {
					Task { await _load(force: true) }
				}
			} else if _isLoading && _releases.isEmpty {
				HStack(spacing: 10) {
					ProgressView()
					Text(.localized("Loading releases..."))
						.foregroundStyle(.secondary)
				}
			}

			ForEach(_releases) { release in
				_releaseRow(release)
			}
		}
	}

	private func _releaseRow(_ release: GitHubRelease) -> some View {
		let isCurrent = _normalized(release.tag_name) == _normalized(Bundle.main.version)

		return Button {
			_selectedRelease = release
		} label: {
			HStack(spacing: 10) {
				VStack(alignment: .leading, spacing: 3) {
					HStack(spacing: 6) {
						Text(verbatim: release.tag_name)
							.font(.body.weight(.medium))
						if isCurrent {
							_badge(.localized("Current"), color: .accentColor)
						}
						if release.prerelease {
							_badge(.localized("Pre-release"), color: .orange)
						}
					}
					if let date = release.published_at {
						Text(verbatim: date.formatted(date: .abbreviated, time: .omitted))
							.font(.caption)
							.foregroundStyle(.secondary)
					}
				}

				Spacer()

				if _selectedRelease?.id == release.id {
					Image(systemName: "checkmark")
						.font(.body.weight(.semibold))
						.foregroundStyle(Color.accentColor)
				}
			}
			.foregroundStyle(.primary)
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
	}

	@ViewBuilder
	private func _certificateSection() -> some View {
		NBSection(.localized("Certificate")) {
			if _certificates.isEmpty {
				Text(.localized("No Certificate"))
					.font(.footnote)
					.foregroundColor(.disabled())
			}

			ForEach(Array(_certificates.enumerated()), id: \.element.objectID) { index, cert in
				Button {
					_selectedCertificate = index
				} label: {
					HStack(spacing: 10) {
						CertificatesCellView(cert: cert)
						Spacer()
						if index == _selectedCertificate {
							Image(systemName: "checkmark")
								.font(.body.weight(.semibold))
								.foregroundStyle(Color.accentColor)
						}
					}
					.contentShape(Rectangle())
				}
				.buttonStyle(.plain)
			}
		} footer: {
			Text(.localized("Your certificate, its password and the chosen version are sent to signer.waterwave.space, which signs that release of Feather and returns an install link. Nothing is signed on this device."))
		}
	}

	@ViewBuilder
	private func _signSection() -> some View {
		Section {
			Button {
				_sign()
			} label: {
				HStack(spacing: 10) {
					Spacer()
					if _isSigning {
						ProgressView()
						Text(.localized("Signing on Server..."))
					} else {
						Text(.localized("Sign & Install"))
							.fontWeight(.semibold)
					}
					Spacer()
				}
			}
			.disabled(_selectedRelease == nil || _certificate == nil)
		}
	}

	private func _badge(_ title: String, color: Color) -> some View {
		Text(verbatim: title)
			.font(.caption2.weight(.semibold))
			.padding(.horizontal, 6)
			.padding(.vertical, 2)
			.foregroundStyle(color)
			.background(color.opacity(0.15), in: Capsule())
	}

	private func _normalized(_ version: String) -> String {
		version.lowercased().hasPrefix("v") ? String(version.dropFirst()) : version
	}

	@MainActor
	private func _load(force: Bool) async {
		_isLoading = true
		_error = nil

		do {
			_releases = try await GitHubClient.shared.releases(for: CrashReporter.repository, force: force)
			if _releases.isEmpty {
				_error = GitHubError.noInstallableReleases.localizedDescription
			}
		} catch {
			_error = error.localizedDescription
		}

		_isLoading = false
	}

	private func _sign() {
		guard let release = _selectedRelease, let cert = _certificate else { return }

		guard
			let certificate = Storage.shared.getFile(.certificate, from: cert),
			let provisioning = Storage.shared.getFile(.provision, from: cert),
			FileManager.default.fileExists(atPath: certificate.path),
			FileManager.default.fileExists(atPath: provisioning.path)
		else {
			UIAlertController.showAlertWithOk(
				title: .localized("Error"),
				message: .localized("The certificate files couldn't be found. Import the certificate again.")
			)
			return
		}

		let password = cert.password ?? ""
		_isSigning = true

		Task {
			do {
				let manifest = try await FeatherServerInstaller.signFeather(
					version: release.tag_name,
					certificate: certificate,
					provisioning: provisioning,
					password: password
				)

				await MainActor.run {
					_isSigning = false
					UIApplication.shared.open(manifest.installUrl)
					DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
						UIApplication.shared.suspend()
					}
				}
			} catch {
				await MainActor.run {
					_isSigning = false
					UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
				}
			}
		}
	}
}
