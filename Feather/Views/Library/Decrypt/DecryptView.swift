//
//  DecryptView.swift
//  Feather
//

import SwiftUI
import Network
import NimbleViews
import IDeviceSwift

struct DecryptView: View {
	@Environment(\.dismiss) var dismiss

	var app: AppInfoPresentable

	@State private var _status: Status = .idle
	@State private var _progress: Double = 0
	@State private var _statusText: String = .localized("Detecting Encryption")
	@State private var _slices: [EncryptionSliceInfo] = []
	@State private var _helperReady = false
	@State private var _helperApp: DecryptHelperApp?
	@State private var _installingHelper: DecryptHelperApp?
	@State private var _waitingForCallback = false
	@State private var _retrieving = false
	@State private var _decryptionDone = false
	@State private var _selectedCertificateIndex: Int = 0
	@State private var _handler: DecryptHandler?
	@State private var _callbackObserver: Any?
	@State private var _hasPairingFile = false
	@State private var _isVpnConnected = false
	@State private var _isLocalDevVpnInstalled = false
	@State private var _isWifiConnected = false
	@State private var _wifiMonitor: NWPathMonitor?
	@State private var _isCheckingRequirements = false
	@State private var _useAppGroup = DecryptHandler.appGroupContainer != nil

	private var _certificates: [CertificatePair] {
		Storage.shared.getAllCertificates()
	}

	private var _selectedCertificate: CertificatePair? {
		let certs = _certificates
		guard certs.indices.contains(_selectedCertificateIndex) else { return nil }
		return certs[_selectedCertificateIndex]
	}

	var body: some View {
		NBNavigationView("", displayMode: .inline) {
			Form {
				_appInfoSection()
				_statusSection()
				if _canPrepare {
					_methodSection()
				}
				if !_decryptionDone && !_useAppGroup {
					_connectionSection()
				}
				if !_slices.isEmpty {
					_encryptionInfoSection()
				}
				if !_useAppGroup && (_status == .idle || _canPrepare) {
					_certificateSection()
				}
				Rectangle()
					.foregroundStyle(.clear)
					.frame(height: 30)
					.listRowBackground(EmptyView())
			}
			.overlay {
				if _hasBottomBar {
					VStack(spacing: 0) {
						Spacer()
						NBVariableBlurView()
							.frame(height: UIDevice.current.userInterfaceIdiom == .pad ? 60 : 80)
							.rotationEffect(.degrees(180))
							.overlay {
								_bottomBar()
									.padding()
									.offset(y: UIDevice.current.userInterfaceIdiom == .pad ? -20 : -40)
							}
					}
					.ignoresSafeArea(edges: .bottom)
				}
			}
			.animation(.smooth, value: _status)
			.toolbar {
				NBToolbarButton(role: .dismiss)
				ToolbarItem(placement: .principal) {
					Image("Glyph")
						.resizable()
						.scaledToFit()
						.frame(height: 38)
				}
			}
		}
		.sheet(item: $_installingHelper, onDismiss: _helperInstallDismissed) { helper in
			InstallPreviewView(app: helper, appUrl: helper.bundleURL)
				.presentationDetents([.height(200)])
				.presentationDragIndicator(.visible)
		}
		.onAppear {
			_startDetection()
			_startWifiMonitor()
			_refreshConnection()
		}
		.onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
			_refreshConnection()
		}
		.onDisappear {
			_wifiMonitor?.cancel()
			_wifiMonitor = nil
			if let observer = _callbackObserver {
				NotificationCenter.default.removeObserver(observer)
				_callbackObserver = nil
			}
		}
	}
}

extension DecryptView {
	@ViewBuilder
	private func _appInfoSection() -> some View {
		NBSection(.localized("App")) {
			HStack(spacing: 14) {
				FRAppIconView(app: app, size: 50)
				VStack(alignment: .leading, spacing: 4) {
					Text(verbatim: app.name ?? .localized("Unknown"))
						.font(.headline)
					Text(verbatim: app.identifier ?? .localized("Unknown"))
						.font(.caption)
						.foregroundStyle(.secondary)
				}
			}
		}
	}

	@ViewBuilder
	private func _statusSection() -> some View {
		NBSection(.localized("Status")) {
			VStack(alignment: .leading, spacing: 12) {
				HStack {
					_statusIcon()
					Text(verbatim: _statusText)
						.font(.subheadline)
				}

				if _waitingForCallback {
					Text(.localized("Waiting for DecryptHelper to finish decryption. Open the helper app on your device to start."))
						.font(.caption)
						.foregroundStyle(.secondary)
				} else if _decryptionDone {
					Text(.localized("Decryption complete. The encrypted binary has been replaced with the decrypted copy."))
						.font(.caption)
						.foregroundStyle(.secondary)
				}
			}
			.padding(.vertical, 4)
		}
	}

	@ViewBuilder
	private func _methodSection() -> some View {
		Section {
			Picker(.localized("Method"), selection: $_useAppGroup) {
				Text(verbatim: "App Group").tag(true)
				Text(verbatim: "DecryptHelper").tag(false)
			}
		} header: {
			Text(.localized("Decryption Method"))
		} footer: {
			if !_useAppGroup {
				Text(.localized("Installs a separate DecryptHelper app. Needs a pairing file, LocalDevVPN and Wi-Fi."))
			} else if DecryptHandler.appGroupContainer == nil {
				Text(.localized("No App Group available. Sign Feather with a profile that has App Groups, or use DecryptHelper."))
			} else {
				Text(.localized("Decrypts inside Feather through the App Group."))
			}
		}
	}

	@ViewBuilder
	private func _connectionSection() -> some View {
		Section {
			_connectionRow(
				.localized("Pairing File"),
				systemImage: "doc.badge.gearshape",
				ok: _hasPairingFile,
				status: _hasPairingFile ? .localized("Found") : .localized("Not Found")
			)
			_connectionRow(
				"LocalDevVPN",
				systemImage: "network.badge.shield.half.filled",
				ok: _isVpnConnected,
				status: _isVpnConnected
					? .localized("Connected")
					: (_isLocalDevVpnInstalled ? .localized("Not Connected") : .localized("Not Installed"))
			)
			_connectionRow(
				"Wi-Fi",
				systemImage: "wifi",
				ok: _isWifiConnected,
				status: _isWifiConnected ? .localized("Connected") : .localized("Not Connected")
			)
			if !_isVpnConnected {
				if _isLocalDevVpnInstalled {
					Button(.localized("Connect to LocalDevVPN"), systemImage: "link") {
						UIApplication.open("localdevvpn://enable?scheme=feather")
					}
				} else {
					Button(.localized("Download LocalDevVPN"), systemImage: "arrow.down.app") {
						UIApplication.open("https://apps.apple.com/us/app/localdevvpn/id6755608044")
					}
				}
			}
			Button(.localized("Check Again"), systemImage: "arrow.clockwise") {
				_refreshConnection()
			}
		} header: {
			Text(.localized("Connection Check"))
		} footer: {
			Text(.localized("A pairing file, LocalDevVPN and Wi-Fi are needed to get the decrypted binary back from DecryptHelper."))
		}
	}

	@ViewBuilder
	private func _connectionRow(_ title: String, systemImage: String, ok: Bool, status: String) -> some View {
		LabeledContent {
			HStack(spacing: 6) {
				Text(verbatim: status)
				Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
					.foregroundStyle(ok ? .green : .red)
			}
		} label: {
			Label {
				Text(verbatim: title)
			} icon: {
				Image(systemName: systemImage)
			}
		}
	}

	@ViewBuilder
	private func _encryptionInfoSection() -> some View {
		NBSection(.localized("Encryption Info")) {
			ForEach(Array(_slices.enumerated()), id: \.offset) { index, slice in
				VStack(alignment: .leading, spacing: 4) {
					Text(verbatim: .localized("Slice %@", arguments: "\(index)"))
						.font(.subheadline.weight(.medium))
					LabeledContent("cryptoff") {
						Text(verbatim: String(format: "0x%X", slice.cryptoff))
							.font(.caption.monospaced())
					}
					LabeledContent("cryptsize") {
						Text(verbatim: String(format: "0x%X", slice.cryptsize))
							.font(.caption.monospaced())
					}
					LabeledContent("cryptid") {
						Text(verbatim: "\(slice.cryptid)")
							.font(.caption.monospaced())
							.foregroundStyle(slice.isEncrypted ? .red : .green)
					}
				}
			}
		}
	}

	@ViewBuilder
	private func _certificateSection() -> some View {
		NBSection(.localized("Certificate")) {
			if _certificates.isEmpty {
				Text(verbatim: .localized("No certificates available. Import a certificate to sign the DecryptHelper."))
					.font(.subheadline)
					.foregroundStyle(.secondary)
			} else {
				Picker(.localized("Certificate"), selection: $_selectedCertificateIndex) {
					ForEach(Array(_certificates.enumerated()), id: \.offset) { index, cert in
						let decoded = Storage.shared.getProvisionFileDecoded(for: cert)
						Text(verbatim: cert.nickname ?? decoded?.Name ?? .localized("Unknown"))
							.tag(index)
					}
				}
			}
		}
	}

	private var _canPrepare: Bool {
		(_status == .completed || _status == .failed) && !_decryptionDone && !_helperReady && _slices.contains(where: { $0.isEncrypted })
	}

	private var _isBusy: Bool {
		_retrieving || (_status == .running && !_waitingForCallback) || _isCheckingRequirements
	}

	private var _hasBottomBar: Bool {
		_decryptionDone || _isBusy || _helperApp != nil || _canPrepare
	}

	@ViewBuilder
	private func _bottomBar() -> some View {
		if _decryptionDone {
			Button {
				dismiss()
			} label: {
				NBSheetButton(title: .localized("Done"), style: .prominent)
			}
			.buttonStyle(.plain)
		} else if _isBusy {
			_progressBar()
		} else if let helper = _helperApp {
			Button {
				_presentHelperInstall(helper)
			} label: {
				NBSheetButton(
					title: _waitingForCallback ? .localized("Reinstall DecryptHelper") : .localized("Install DecryptHelper"),
					style: .prominent
				)
			}
			.buttonStyle(.plain)
		} else if _canPrepare {
			Button {
				if _useAppGroup {
					_startAppGroupDecryption()
				} else {
					_prepareIfReady()
				}
			} label: {
				NBSheetButton(title: _useAppGroup ? .localized("Decrypt") : .localized("Prepare DecryptHelper"), style: .prominent)
			}
			.buttonStyle(.plain)
		}
	}

	private func _progressBar() -> some View {
		ZStack {
			if _isCheckingRequirements {
				Capsule().fill(Color.accentColor)
				ProgressView()
					.tint(.white)
			} else {
				Capsule().fill(Color(uiColor: .systemBackground))
				Capsule().fill(Color.accentColor.opacity(0.15))
				_progressLabel()
					.foregroundStyle(Color.accentColor)
				GeometryReader { proxy in
					ZStack {
						Color.accentColor
						_progressLabel()
							.foregroundStyle(.white)
					}
					.mask(alignment: .leading) {
						Rectangle()
							.frame(width: proxy.size.width * _progress)
					}
				}
				.clipShape(Capsule())
			}
		}
		.frame(height: 50)
	}

	private func _progressLabel() -> some View {
		Text("\(Int(_progress * 100))%")
			.font(.body.weight(.semibold).monospacedDigit())
			.contentTransition(.numericText())
	}

	private var _unmetRequirements: [String] {
		var reasons: [String] = []
		if !_hasPairingFile {
			reasons.append(.localized("Import a pairing file first."))
		}
		if !_isVpnConnected {
			reasons.append(.localized("Connect to LocalDevVPN first."))
		}
		if !_isWifiConnected {
			reasons.append(.localized("Connect to Wi-Fi first."))
		}
		if let cert = _selectedCertificate {
			if cert.revoked {
				reasons.append(.localized("The selected certificate is revoked."))
			} else if let expiration = cert.expiration, expiration < Date() {
				reasons.append(.localized("The selected certificate has expired."))
			}
		} else {
			reasons.append(.localized("Import a certificate to sign the DecryptHelper."))
		}
		return reasons
	}

	@ViewBuilder
	private func _statusIcon() -> some View {
		switch _status {
		case .idle:
			Image(systemName: "circle")
				.foregroundStyle(.secondary)
		case .running:
			ProgressView()
				.controlSize(.small)
		case .completed:
			Image(systemName: "checkmark.circle.fill")
				.foregroundStyle(.green)
		case .failed:
			Image(systemName: "xmark.circle.fill")
				.foregroundStyle(.red)
		}
	}
}

extension DecryptView {
	private func _startWifiMonitor() {
		guard _wifiMonitor == nil else { return }
		let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
		monitor.pathUpdateHandler = { path in
			let connected = path.status == .satisfied
			DispatchQueue.main.async {
				_isWifiConnected = connected
			}
		}
		monitor.start(queue: DispatchQueue(label: "Feather.decryptWifiMonitor"))
		_wifiMonitor = monitor
	}

	private func _refreshConnection() {
		_hasPairingFile = FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile())
		if let url = URL(string: "localdevvpn://") {
			_isLocalDevVpnInstalled = UIApplication.shared.canOpenURL(url)
		}
		DispatchQueue.global(qos: .userInitiated).async {
			let connected = HeartbeatManager.shared.checkSocketConnection().isConnected
			DispatchQueue.main.async {
				withAnimation(.smooth) {
					_isVpnConnected = connected
				}
			}
		}
	}

	private func _startDetection() {
		_status = .running
		_statusText = .localized("Detecting Encryption")
		_progress = 0.1

		Task.detached {
			let handler = DecryptHandler(app: app)
			do {
				let slices = try await handler.detectEncryption()
				await MainActor.run {
					withAnimation(.smooth) {
						_slices = slices
						_progress = 1.0
						if slices.contains(where: { $0.isEncrypted }) {
							_status = .completed
							_statusText = .localized("Encryption detected.")
						} else {
							_status = .completed
							_statusText = .localized("No encrypted slices found.")
						}
					}
				}
			} catch {
				await MainActor.run {
					withAnimation(.smooth) {
						_status = .failed
						_statusText = error.localizedDescription
					}
				}
			}
		}
	}

	private func _prepareIfReady() {
		_isCheckingRequirements = true
		_hasPairingFile = FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile())
		DispatchQueue.global(qos: .userInitiated).async {
			let connected = HeartbeatManager.shared.checkSocketConnection().isConnected
			DispatchQueue.main.async {
				_isCheckingRequirements = false
				withAnimation(.smooth) {
					_isVpnConnected = connected
				}
				let reasons = _unmetRequirements
				guard reasons.isEmpty else {
					UIAlertController.showAlertWithOk(
						title: .localized("Can't Prepare DecryptHelper"),
						message: reasons.joined(separator: "\n\n"),
						isCancel: true
					)
					return
				}
				_startDecryption()
			}
		}
	}

	private func _startAppGroupDecryption() {
		_status = .running
		_statusText = .localized("Copying App")
		_progress = 0.0

		FR.decryptInAppGroup(
			app,
			onProgress: { progress, subtitle in
				withAnimation(.smooth) {
					_progress = min(max(progress, 0), 1)
					_statusText = subtitle
				}
			},
			completion: _finish
		)
	}

	private func _finish(_ result: Result<[String], Error>) {
		withAnimation(.smooth) {
			_retrieving = false
			switch result {
			case .success(let stillEncrypted):
				_decryptionDone = true
				_status = .completed
				_progress = 1.0
				_statusText = stillEncrypted.isEmpty
					? .localized("Decryption complete!")
					: .localized("Decrypted, but these binaries are still encrypted: %@", arguments: stillEncrypted.joined(separator: ", "))
			case .failure(let error):
				_status = .failed
				_statusText = error.localizedDescription
			}
		}
	}

	private func _startDecryption() {
		_status = .running
		_statusText = .localized("Preparing DecryptHelper")
		_progress = 0.0

		FR.decryptPackageFile(
			app,
			certificate: _selectedCertificate,
			onProgress: { progress, subtitle in
				withAnimation(.smooth) {
					_progress = min(max(progress, 0), 1)
					_statusText = subtitle
				}
			}
		) { result in
			switch result {
			case .success(let prepareResult):
				withAnimation(.smooth) {
					_slices = prepareResult.slices
					_handler = prepareResult.handler
					_helperReady = true
					if let helper = prepareResult.helperApp {
						_helperApp = helper
						_status = .completed
						_statusText = .localized("DecryptHelper is ready. Install it, then open it on your device.")
						_presentHelperInstall(helper)
					} else {
						_status = .failed
						_statusText = .localized("DecryptHelper template is not available.")
					}
				}
			case .failure(let error):
				withAnimation(.smooth) {
					_status = .failed
					_statusText = error.localizedDescription
				}
			}
		}
	}

	private func _presentHelperInstall(_ helper: DecryptHelperApp) {
		_installingHelper = helper
		if !_retrieving, !_decryptionDone {
			_startWaitingForCallback()
		}
	}

	private func _helperInstallDismissed() {
		guard !_waitingForCallback, !_retrieving, !_decryptionDone else { return }
		_startWaitingForCallback()
	}

	private func _startWaitingForCallback() {
		if let observer = _callbackObserver {
			NotificationCenter.default.removeObserver(observer)
		}
		withAnimation(.smooth) {
			_waitingForCallback = true
			_status = .running
			_progress = 0.0
			_statusText = .localized("Waiting for DecryptHelper callback...")
		}

		_callbackObserver = NotificationCenter.default.addObserver(
			forName: Notification.Name("Feather.decryptHelperCallback"),
			object: nil,
			queue: .main
		) { notification in
			let success = notification.userInfo?["success"] as? Bool ?? false
			let bundleId = notification.userInfo?["bundleId"] as? String

			if let observer = _callbackObserver {
				NotificationCenter.default.removeObserver(observer)
				_callbackObserver = nil
			}

			if success {
				_startRetrieval(helperBundleId: bundleId)
			} else {
				withAnimation(.smooth) {
					_waitingForCallback = false
					_status = .failed
					_statusText = .localized("DecryptHelper reported a decryption failure.")
				}
			}
		}
	}

	private func _startRetrieval(helperBundleId: String?) {
		withAnimation(.smooth) {
			_waitingForCallback = false
			_retrieving = true
			_status = .running
			_progress = 0.5
			_statusText = .localized("Retrieving decrypted binary...")
		}

		guard let handler = _handler else {
			withAnimation(.smooth) {
				_retrieving = false
				_status = .failed
				_statusText = .localized("No handler available for retrieval.")
			}
			return
		}

		FR.retrieveDecryptedBinary(
			handler: handler,
			helperBundleId: helperBundleId,
			onProgress: { progress, subtitle in
				withAnimation(.smooth) {
					_progress = min(max(progress, 0), 1)
					_statusText = subtitle
				}
			},
			completion: _finish
		)
	}

	enum Status {
		case idle
		case running
		case completed
		case failed
	}
}
