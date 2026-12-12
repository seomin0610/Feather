//
//  InstallPreview.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import SwiftUI
import NimbleViews
import NimbleExtensions
import IDeviceSwift
import OSLog
import Zip

// MARK: - View
struct InstallPreviewView: View {
	@Environment(\.dismiss) var dismiss

	@AppStorage("Feather.useShareSheetForArchiving") private var _useShareSheet: Bool = false
	@AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@State private var _isWebviewPresenting = false
	@State private var progressTask: Task<Void, Never>?
	@State private var _stallTask: Task<Void, Never>?
	
	var app: AppInfoPresentable
	private var _taskId: String { "FeatherInstall_\(app.uuid ?? "")" }
	@StateObject var viewModel: InstallerStatusViewModel
	@StateObject var installer: ServerInstaller
	
	@State var isSharing: Bool
	var appUrl: URL?
	
	init(app: AppInfoPresentable, isSharing: Bool = false, appUrl: URL? = nil) {
		self.app = app
		self.isSharing = isSharing
		self.appUrl = appUrl
		let viewModel = InstallerStatusViewModel(isIdevice: UserDefaults.standard.integer(forKey: "Feather.installationMethod") == 1)
		self._viewModel = StateObject(wrappedValue: viewModel)
		self._installer = StateObject(wrappedValue: try! ServerInstaller(app: app, viewModel: viewModel))
	}
	
	// MARK: Body
	var body: some View {
		let cornerRadius = {
			if #available(iOS 26.0, *) {
				28.0
			} else {
				10.5
			}
		}()
		
		ZStack {
			InstallProgressView(app: app, viewModel: viewModel)
			_status()
			_button()
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
		.background(Color(UIColor.secondarySystemBackground))
		.cornerRadius(cornerRadius)
		.padding()
		.sheet(isPresented: $_isWebviewPresenting) {
			SafariRepresentableView(url: installer.pageEndpoint).ignoresSafeArea()
		}
		.onChange(of: viewModel.packageProgress) { progress in
			LiveTask.update(_taskId, progress: progress, subtitle: .localized("Packaging"), stage: 0)
		}
		.onChange(of: viewModel.installProgress) { progress in
			LiveTask.update(_taskId, progress: progress, subtitle: _installsThroughServer ? .localized("Preparing Self-Update") : .localized("Installing"), stage: 1)
		}
		.onReceive(viewModel.$status) { newStatus in
			Logger.install.notice("Status: \(String(describing: newStatus), privacy: .public)")

			switch newStatus {
			case .completed: LiveTask.update(_taskId, progress: 1.0, subtitle: .localized("Installing"))
			case .broken: LiveTask.stop(_taskId)
			default: break
			}
			
			if _installationMethod == 0 {
				_watchForStall(newStatus)
				
				if case .broken(let error) = newStatus {
					_showFailure(error.localizedDescription)
				}
				
				if case .ready = newStatus {
					if installer.serverMethod == 0 {
						UIApplication.shared.open(URL(string: installer.iTunesLink)!)
					} else if installer.serverMethod == 1 {
						_isWebviewPresenting = true
					}
				}
				
				if case .sendingPayload = newStatus, installer.serverMethod == 1 {
					_isWebviewPresenting = false
				}
				
				switch newStatus {
				case .sendingPayload where !_installsThroughServer, .installing:
					if progressTask == nil {
						progressTask = startInstallProgressPolling(
							bundleID: app.identifier!,
							viewModel: viewModel
						)
					}
				default:
					break
				}
				
				switch newStatus {
				case .completed, .broken(_):
					progressTask?.cancel()
					progressTask = nil
					installer.clean()
					#if !targetEnvironment(macCatalyst)
					BackgroundAudioManager.shared.stop("install")
					#endif
				default:
					break
				}
			}
		}
		.onAppear {
			LiveTask.start(
				_taskId,
				title: app.name ?? Bundle.main.name,
				subtitle: .localized("Packaging"),
				goal: .localized("Install Complete"),
				stages: [.localized("Packaging"), .localized("Installing")]
			)
			_install()
		}
		
		#if !targetEnvironment(macCatalyst)
		.onAppear {
			BackgroundAudioManager.shared.start("install")
		}
		#endif
		
		.onDisappear {
			LiveTask.stop(_taskId)
			progressTask?.cancel()
			progressTask = nil
			_stallTask?.cancel()
			_stallTask = nil
			
			#if !targetEnvironment(macCatalyst)
			BackgroundAudioManager.shared.stop("install")
			#endif
		}
	}
	
	@ViewBuilder
	private func _status() -> some View {
		Label(_statusLabel, systemImage: viewModel.statusImage)
			.padding()
			.labelStyle(.titleAndIcon)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
			.animation(.smooth, value: viewModel.statusImage)
	}
	
	@ViewBuilder
	private func _button() -> some View {
		ZStack {
			if viewModel.isCompleted, !_installsThroughServer {
				Button {
					dismiss()
					UIApplication.openApp(with: app.identifier ?? "")
				} label: {
					NBButton(.localized("Open"), style: .text)
				}
				.padding()
				.compatTransition()
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
		.animation(.easeInOut(duration: 0.3), value: viewModel.isCompleted)
	}
	
	// Feather can't serve itself to itself, so its own installs go through the signer server
	private var _installsThroughServer: Bool {
		!isSharing
			&& _installationMethod == 0
			&& app.identifier == Bundle.main.bundleIdentifier
	}

	private var _statusLabel: String {
		guard _installsThroughServer else { return viewModel.statusLabel }

		switch viewModel.status {
		case .sendingPayload:
			return .localized("Preparing Self-Update (%lld%%)", arguments: Int(viewModel.installProgress * 100))
		case .completed:
			return .localized("Tap Install once Feather closes")
		default:
			return viewModel.statusLabel
		}
	}

	private func _install() {
		let installsThroughServer = _installsThroughServer

		if
			!isSharing,
			!installsThroughServer,
			_installationMethod == 0,
			installer.serverMethod == 0,
			!LocalCertificateAuthority.isTrusted()
		{
			_showUntrustedCertificate()
			return
		}

		_logInstallContext()

		// the signer upload is limited by the network, so it's always worth compressing
		let compression: ZipCompression? = installsThroughServer
			? .DefaultCompression
			: (isSharing ? ArchiveHandler.exportCompression : nil)

		Task.detached {
			let handler = await ArchiveHandler(app: app, viewModel: viewModel, appUrl: appUrl)
			let servesPackage = await MainActor.run { !isSharing && !installsThroughServer && _installationMethod == 0 }
			
			do {
				try await handler.move()
				
				let packageUrl = try await handler.archive(compression: compression)
				
				if await !isSharing {
					if installsThroughServer {
						try await _installThroughServer(packageUrl)
					} else if await _installationMethod == 0 {
						await MainActor.run {
							installer.packageUrl = packageUrl
							viewModel.status = .ready
						}
						
						await MainActor.run {
							switch viewModel.status {
							case .sendingPayload, .installing:
								if progressTask == nil {
									progressTask = startInstallProgressPolling(
										bundleID: app.identifier!,
										viewModel: viewModel
									)
								}
							default:
								break
							}
						}
					} else if await _installationMethod == 1 {
						let handler = await InstallationProxy(viewModel: viewModel)
						try await handler.install(at: packageUrl, suspend: app.identifier == Bundle.main.bundleIdentifier!)
					}
				} else {
					let package = try await handler.moveToArchive(packageUrl, shouldOpen: !_useShareSheet)
					
					if await !_useShareSheet {
						await MainActor.run {
							dismiss()
						}
					} else {
						if let package {
							await MainActor.run {
								dismiss()
								UIActivityViewController.show(activityItems: [package])
							}
						}
					}
				}
				
				if !servesPackage {
					try? await handler.clean()
				}
			} catch {
				Logger.install.error("Install failed: \(String(describing: error), privacy: .public)")
				try? await handler.clean()
				await progressTask?.cancel()
				
				await MainActor.run {
					UIAlertController.showAlertWithOk(
						title: .localized("Install"),
						message: String(describing: error),
						action: {
							HeartbeatManager.shared.start(true)
							dismiss()
						}
					)
				}
			}
		}
	}
	
	private func _watchForStall(_ status: InstallerStatusViewModel.InstallerStatus) {
		_stallTask?.cancel()
		_stallTask = nil
		
		let message: String
		switch status {
		case .ready:
			message = .localized("iOS didn't request the app. The install prompt may have been cancelled, or the device couldn't reach the install server. Try updating the SSL certificates in Settings › Server & SSL.")
		case .sendingManifest:
			message = .localized("iOS read the install manifest but never downloaded the app. The install prompt may have been cancelled, or the app's signature isn't valid for this device.")
		default:
			return
		}
		
		_stallTask = Task { @MainActor in
			// the install prompt and the Safari sheet keep the user away from this screen, so only count time spent back here
			var activeSeconds = 0
			while activeSeconds < 15 {
				try? await Task.sleep(nanoseconds: 1_000_000_000)
				if Task.isCancelled { return }
				if UIApplication.shared.applicationState == .active && !_isWebviewPresenting {
					activeSeconds += 1
				}
			}
			
			_showFailure(message)
		}
	}
	
	private func _showUntrustedCertificate() {
		UIAlertController.showAlert(
			title: .localized("Local Certificate Not Trusted"),
			message: .localized("Fully Local needs Feather's own certificate. Install the profile, then turn on full trust for \"Feather Local CA\" in Settings > General > About > Certificate Trust Settings, or switch to Semi Local in Installation settings."),
			actions: [
				UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in dismiss() },
				UIAlertAction(title: .localized("Install Certificate Profile"), style: .default) { _ in
					dismiss()
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
						try? LocalCertificateAuthority.openProfile()
					}
				}
			]
		)
	}

	private func _showFailure(_ message: String) {
		UIAlertController.showAlertWithOk(
			title: .localized("Install"),
			message: message,
			action: {
				dismiss()
			}
		)
	}
	
	/// Uploads the package to the signer server, opens the OTA install link, then leaves the app so it can be replaced.
	private func _installThroughServer(_ packageUrl: URL) async throws {
		await MainActor.run {
			viewModel.status = .sendingPayload
		}

		let manifest = try await FeatherServerInstaller.upload(ipa: packageUrl) { progress in
			Task { @MainActor in
				viewModel.installProgress = progress
			}
		}

		Logger.misc.info("Server manifest ready, remaining today: \(manifest.remainingToday ?? -1)")

		await MainActor.run {
			viewModel.installProgress = 1.0
			viewModel.status = .completed(.success(()))
			UIApplication.shared.open(manifest.installUrl)

			DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
				UIApplication.shared.suspend()
			}
		}
	}

	private func startInstallProgressPolling(
		bundleID: String,
		viewModel: InstallerStatusViewModel
	) -> Task<Void, Never> {

		let version = app.version
		let stalledMessage: String = .localized("iOS stopped installing the app. If a copy is already installed, delete it and try again.")

		return Task.detached(priority: .utility) {
			var deliveredAt: Date?
			var startedAt: Date?
			var peak = 0.0
			var last = 0.0
			var lastUpload = 0.0
			var lastChange = Date()
			var zeroSince: Date?
			var lastLogged: String?

			while !Task.isCancelled {
				let progressObject = UIApplication.installProgress(for: bundleID)
				let raw = progressObject ?? 0.0
				let now = Date()

				let logged = progressObject.map { String(format: "%.2f", $0) } ?? "none"
				if logged != lastLogged {
					Logger.install.notice("Install progress: \(logged, privacy: .public)")
					lastLogged = logged
				}

				let upload = await MainActor.run {
					let value = Self._normalizeInstallProgress(raw, upload: viewModel.uploadProgress)
					if value > viewModel.installProgress { viewModel.installProgress = value }
					return viewModel.uploadProgress
				}
				let delivered = upload >= 1
				if delivered, deliveredAt == nil { deliveredAt = now }

				if startedAt == nil, raw > 0, delivered || raw > 0.6 { startedAt = now }
				if raw != last || upload != lastUpload {
					last = raw
					lastUpload = upload
					lastChange = now
				}
				peak = max(peak, raw)
				zeroSince = raw == 0 ? zeroSince ?? now : nil

				var endReason: String?
				if startedAt != nil, let zeroSince, now.timeIntervalSince(zeroSince) > 2 {
					endReason = "progress ended"
				} else if startedAt == nil, let deliveredAt, now.timeIntervalSince(deliveredAt) > 20 {
					endReason = "progress hidden"
				} else if startedAt != nil || !delivered, now.timeIntervalSince(lastChange) > 120 {
					endReason = "stalled"
				}

				if let endReason {
					let installed = Self._installedVersion(bundleID)
					Logger.install.notice("Install watch ended (\(endReason, privacy: .public)), peak=\(peak), installed=\(installed ?? "none", privacy: .public)")

					if endReason == "stalled", installed == nil || installed != version {
						await MainActor.run {
							viewModel.status = .broken(NSError(domain: "Install", code: -1, userInfo: [NSLocalizedDescriptionKey: stalledMessage]))
						}
					} else {
						await MainActor.run {
							viewModel.installProgress = 1.0
							viewModel.status = .completed(.success(()))
						}
					}
					break
				}

				let isLongInstall = startedAt.map { now.timeIntervalSince($0) > 5 } ?? false
				try? await Task.sleep(nanoseconds: isLongInstall ? 250_000_000 : 50_000_000)
			}
		}
	}

	nonisolated private static func _normalizeInstallProgress(_ rawProgress: Double, upload: Double) -> Double {
		min(1.0, max(0.0, max(upload * 0.6, rawProgress) / 0.9))
	}

	nonisolated private static func _installedVersion(_ bundleID: String) -> String? {
		let selector = NSSelectorFromString("applicationProxyForIdentifier:")

		guard
			let proxyClass = NSClassFromString("LSApplicationProxy") as? NSObject.Type,
			proxyClass.responds(to: selector),
			let proxy = proxyClass.perform(selector, with: bundleID)?.takeUnretainedValue() as? NSObject,
			proxy.responds(to: NSSelectorFromString("isInstalled")),
			(proxy.value(forKey: "isInstalled") as? Bool) == true,
			proxy.responds(to: NSSelectorFromString("shortVersionString"))
		else {
			return nil
		}

		return proxy.value(forKey: "shortVersionString") as? String
	}

	private func _logInstallContext() {
		let identifier = app.identifier ?? "-"
		let signingTeam = (app as? Signed)?.certificate
			.flatMap { Storage.shared.getProvisionFileDecoded(for: $0)?.TeamIdentifier.first } ?? "-"
		let ipFix = UserDefaults.standard.bool(forKey: "Feather.ipFix")

		Logger.install.notice("Install \(identifier, privacy: .public) \(app.version ?? "-", privacy: .public) team=\(signingTeam, privacy: .public) method=\(_installationMethod) server=\(installer.serverMethod) ipFix=\(ipFix) compression=\(ArchiveHandler.compression.rawValue)")
		Logger.install.notice("On device: \(Self._installedAppInfo(identifier), privacy: .public)")
	}

	private static func _installedAppInfo(_ bundleID: String) -> String {
		let selector = NSSelectorFromString("applicationProxyForIdentifier:")

		guard
			let proxyClass = NSClassFromString("LSApplicationProxy") as? NSObject.Type,
			proxyClass.responds(to: selector),
			let proxy = proxyClass.perform(selector, with: bundleID)?.takeUnretainedValue() as? NSObject
		else {
			return "unavailable"
		}

		return ["isInstalled", "teamID", "signerIdentity", "shortVersionString", "bundleVersion"]
			.map { key in
				let value = proxy.responds(to: NSSelectorFromString(key)) ? proxy.value(forKey: key).map { "\($0)" } : nil
				return "\(key)=\(value ?? "-")"
			}
			.joined(separator: " ")
	}
}
