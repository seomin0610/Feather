//
//  SigningView.swift
//  Feather
//
//  Created by samara on 14.04.2025.
//

import SwiftUI
import PhotosUI
import NimbleViews

// MARK: - View
struct SigningView: View {
	@Environment(\.dismiss) var dismiss
	@StateObject private var _optionsManager = OptionsManager.shared
	
	@State private var _temporaryOptions: Options = OptionsManager.shared.options
	@State private var _temporaryCertificate: Int
	@State private var _isAltPickerPresenting = false
	@State private var _isFilePickerPresenting = false
	@State private var _isImagePickerPresenting = false
	@State private var _isSigning = false
	@State private var _signingProgress: Double = 0
	@State private var _isModifyExpanded = false
	@State private var _selectedPhoto: PhotosPickerItem? = nil
	@State var appIcon: UIImage?
	
	// MARK: Fetch
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)],
		animation: .snappy
	) private var certificates: FetchedResults<CertificatePair>
	
	private func _selectedCert() -> CertificatePair? {
		guard certificates.indices.contains(_temporaryCertificate) else { return nil }
		return certificates[_temporaryCertificate]
	}
	
	var app: AppInfoPresentable
	/// Always installs after signing, regardless of the saved option.
	var signAndInstall: Bool
	/// The remote CLI is doing the signing, this is only here to show it happening.
	var remoteSigning: Bool

	init(app: AppInfoPresentable, signAndInstall: Bool = false, remoteSigning: Bool = false) {
		self.app = app
		self.signAndInstall = signAndInstall
		self.remoteSigning = remoteSigning
		let storedCert = UserDefaults.standard.integer(forKey: "feather.selectedCert")
		__temporaryCertificate = State(initialValue: storedCert)
		// locks the form and the start button for work this screen isn't running
		__isSigning = State(initialValue: remoteSigning)
	}
		
	// MARK: Body
	var body: some View {
		NBNavigationView("", displayMode: .inline) {
			Form {
				_customizationOptions(for: app)
				_cert()
				_customizationProperties(for: app)
				
				// horrible
				Rectangle()
					.foregroundStyle(.clear)
					.frame(height: 30)
					.listRowBackground(EmptyView())
			}
			.overlay {
				VStack(spacing: 0) {
					Spacer()
					NBVariableBlurView()
						.frame(height: UIDevice.current.userInterfaceIdiom == .pad ? 60 : 80)
						.rotationEffect(.degrees(180))
						.overlay {
							Button {
								_start()
							} label: {
								Group {
									if _isSigning {
										_progressBar()
									} else {
										NBSheetButton(
											title: signAndInstall ? .localized("Sign & Install") : .localized("Start Signing"),
											style: .prominent
										)
									}
								}
								.padding()
							}
							.buttonStyle(.plain)
							.offset(y: UIDevice.current.userInterfaceIdiom == .pad ? -20 : -40)
						}
				}
				.ignoresSafeArea(edges: .bottom)
			}

			.toolbar {
				NBToolbarButton(role: .dismiss)
				ToolbarItem(placement: .principal) {
					Image("Glyph")
						.resizable()
						.scaledToFit()
						.frame(height: 38)
				}
				NBToolbarButton(
					.localized("Reset"),
					style: .text,
					placement: .topBarTrailing
				) {
					_temporaryOptions = OptionsManager.shared.options
					appIcon = nil
				}
			}
			.sheet(isPresented: $_isAltPickerPresenting) { SigningAlternativeIconView(app: app, appIcon: $appIcon, isModifing: .constant(true)) }
			.sheet(isPresented: $_isFilePickerPresenting) {
				FileImporterRepresentableView(
					allowedContentTypes:  [.image],
					onDocumentsPicked: { urls in
						guard let selectedFileURL = urls.first else { return }
						self.appIcon = UIImage.fromFile(selectedFileURL)?.resizeToSquare()
					}
				)
				.ignoresSafeArea()
			}
			.photosPicker(isPresented: $_isImagePickerPresenting, selection: $_selectedPhoto)
			.onChange(of: _selectedPhoto) { newValue in
				guard let newValue else { return }
				
				Task {
					if let data = try? await newValue.loadTransferable(type: Data.self),
					   let image = UIImage(data: data)?.resizeToSquare() {
						appIcon = image
					}
				}
			}
			.disabled(_isSigning)
			.animation(.smooth, value: _isSigning)
		}
		.onReceive(NotificationCenter.default.publisher(for: Notification.Name("Feather.remoteSigning"))) { notification in
			if remoteSigning, notification.object == nil {
				dismiss()
			}
		}
		.onAppear {
			// ppq protection
			if
				_optionsManager.options.ppqProtection,
				let identifier = app.identifier,
				let cert = _selectedCert(),
				cert.ppQCheck
			{
				_temporaryOptions.appIdentifier = "\(identifier).\(_optionsManager.options.ppqString)"
			}
			
			if
				let currentBundleId = app.identifier,
				let newBundleId = _temporaryOptions.identifiers[currentBundleId]
			{
				_temporaryOptions.appIdentifier = newBundleId
			}
			
			if
				let currentName = app.name,
				let newName = _temporaryOptions.displayNames[currentName]
			{
				_temporaryOptions.appName = newName
			}
		}
	}
}

// MARK: - Extension: View
extension SigningView {
	@ViewBuilder
	private func _customizationOptions(for app: AppInfoPresentable) -> some View {
		NBSection(.localized("Customization")) {
			Menu {
				Button(.localized("Select Alternative Icon"), systemImage: "app.dashed") { _isAltPickerPresenting = true }
				Button(.localized("Choose from Files"), systemImage: "folder") { _isFilePickerPresenting = true }
				Button(.localized("Choose from Photos"), systemImage: "photo") { _isImagePickerPresenting = true }
			} label: {
				if let icon = appIcon {
					Image(uiImage: icon)
						.appIconStyle()
				} else {
					FRAppIconView(app: app, size: 56)
				}
			}
			
			_infoCell(.localized("Name"), desc: _temporaryOptions.appName ?? app.name) {
				SigningPropertiesView(
					title: .localized("Name"),
					initialValue: _temporaryOptions.appName ?? (app.name ?? ""),
					bindingValue: $_temporaryOptions.appName
				)
			}
			_infoCell(.localized("Identifier"), desc: _temporaryOptions.appIdentifier ?? app.identifier) {
				SigningPropertiesView(
					title: .localized("Identifier"),
					initialValue: _temporaryOptions.appIdentifier ?? (app.identifier ?? ""),
					bindingValue: $_temporaryOptions.appIdentifier
				)
			}
			_infoCell(.localized("Version"), desc: _temporaryOptions.appVersion ?? app.version) {
				SigningPropertiesView(
					title: .localized("Version"),
					initialValue: _temporaryOptions.appVersion ?? (app.version ?? ""),
					bindingValue: $_temporaryOptions.appVersion
				)
			}
		}
	}
	
	@ViewBuilder
	private func _cert() -> some View {
		NBSection(.localized("Signing Section")) {
			if let cert = _selectedCert() {
				NavigationLink {
					CertificatesView(selectedCert: $_temporaryCertificate)
				} label: {
					CertificatesCellView(
						cert: cert
					)
				}
			} else {
				Text(.localized("No Certificate"))
					.font(.footnote)
					.foregroundColor(.disabled())
			}
		}
	}
	
	@ViewBuilder
	private func _customizationProperties(for app: AppInfoPresentable) -> some View {
		NBSection(.localized("Advanced")) {
			Button {
				withAnimation(.smooth) { _isModifyExpanded.toggle() }
			} label: {
				HStack {
					Label {
						Text(.localized("Modify"))
							.foregroundColor(_isSigning ? .disabled() : .primary)
					} icon: {
						Image(systemName: "wrench.and.screwdriver")
							.foregroundColor(_isSigning ? .disabled() : .accentColor)
					}
					Spacer()
					Image(systemName: "chevron.right")
						.font(.footnote.weight(.semibold))
						.foregroundColor(_isSigning ? .disabled() : Color(uiColor: .tertiaryLabel))
						.rotationEffect(.degrees(_isModifyExpanded ? 90 : 0))
				}
				.contentShape(Rectangle())
			}
			.buttonStyle(.plain)
			.disabled(_isSigning)
			
			if _isModifyExpanded {
				NavigationLink {
					SigningDylibView(
						app: app,
						options: $_temporaryOptions.optional()
					)
				} label: {
					Label(.localized("Existing Dylibs"), systemImage: "shippingbox")
						.padding(.leading, 28)
				}
				
				NavigationLink {
					SigningFrameworksView(
						app: app,
						options: $_temporaryOptions.optional()
					)
				} label: {
					Label(.localized("Frameworks & PlugIns"), systemImage: "square.stack.3d.up")
						.padding(.leading, 28)
				}
			
				NavigationLink {
					SigningEntitlementsView(
						bindingValue: $_temporaryOptions.appEntitlementsFile
					)
				} label: {
					Label(.localized("Entitlements") + " (BETA)", systemImage: "key")
						.padding(.leading, 28)
				}
				
				NavigationLink {
					SigningTweaksView(
						options: $_temporaryOptions
					)
				} label: {
					Label(.localized("Tweaks"), systemImage: "puzzlepiece.extension")
						.padding(.leading, 28)
				}
			}
			
			NavigationLink {
				Form { SigningOptionsView(
					options: $_temporaryOptions,
					temporaryOptions: _optionsManager.options
				)}
				.navigationTitle(.localized("Properties"))
			} label: {
				Label {
					Text(.localized("Properties"))
						.foregroundColor(_isSigning ? .disabled() : .primary)
				} icon: {
					Image(systemName: "slider.horizontal.3")
						.foregroundColor(_isSigning ? .disabled() : .accentColor)
				}
			}
		}
	}
	
	@ViewBuilder
	private func _progressBar() -> some View {
		ZStack {
			Capsule().fill(Color(uiColor: .quaternarySystemFill))
			GeometryReader { proxy in
				Capsule()
					.fill(Color.accentColor.opacity(0.35))
					.frame(width: proxy.size.width * _signingProgress)
			}
			.clipShape(Capsule())
			Text("\(Int(_signingProgress * 100))%")
				.font(.body.weight(.semibold).monospacedDigit())
				.foregroundStyle(.secondary)
				.contentTransition(.numericText())
		}
		.frame(height: 50)
	}
	
	@ViewBuilder
	private func _infoCell<V: View>(_ title: String, desc: String?, @ViewBuilder destination: () -> V) -> some View {
		NavigationLink {
			destination()
		} label: {
			LabeledContent(title) {
				Text(desc ?? .localized("Unknown"))
			}
		}
	}
}

// MARK: - Extension: View (import)
extension SigningView {
	private func _start() {
		guard
			_selectedCert() != nil || _temporaryOptions.signingOption != .default
		else {
			UIAlertController.showAlertWithOk(
				title: .localized("No Certificate"),
				message: .localized("Please go to settings and import a valid certificate"),
				isCancel: true
			)
			return
		}

		let issues = AppCompatibility.issues(
			for: app,
			certificate: _selectedCert(),
			options: _temporaryOptions
		)
		let blocking = issues.filter(\.isBlocking)

		if !blocking.isEmpty {
			UIAlertController.showAlertWithOk(
				title: .localized("Can't Sign"),
				message: blocking.map(\.message).joined(separator: "\n\n"),
				isCancel: true
			)
			return
		}

		if !issues.isEmpty {
			let signAnyway = UIAlertAction(title: .localized("Sign Anyway"), style: .destructive) { _ in
				_confirmIdentifierAndSign()
			}
			let cancel = UIAlertAction(title: .localized("Cancel"), style: .cancel)

			UIAlertController.showAlert(
				title: .localized("Before Signing"),
				message: issues.map(\.message).joined(separator: "\n\n"),
				actions: [signAnyway, cancel]
			)
			return
		}

		_confirmIdentifierAndSign()
	}

	private func _confirmIdentifierAndSign() {
		// Feather must keep its bundle identifier to update itself, so ask before signing with the PPQ suffix
		if
			let identifier = app.identifier,
			identifier == Bundle.main.bundleIdentifier,
			_temporaryOptions.appIdentifier == "\(identifier).\(_optionsManager.options.ppqString)"
		{
			let disable = UIAlertAction(title: .localized("Turn Off PPQ Protection"), style: .default) { _ in
				var options = _temporaryOptions
				options.appIdentifier = nil
				_temporaryOptions = options
				_sign(using: options)
			}
			let keep = UIAlertAction(title: .localized("Keep PPQ Protection"), style: .default) { _ in
				_sign(using: _temporaryOptions)
			}
			let cancel = UIAlertAction(title: .localized("Cancel"), style: .cancel)

			UIAlertController.showAlert(
				title: .localized("PPQ Protection"),
				message: .localized("To update %@, its bundle identifier must stay the same. If PPQ protection is kept, it will be installed as a separate app.", arguments: Bundle.main.name),
				actions: [disable, keep, cancel]
			)
			return
		}

		_sign(using: _temporaryOptions)
	}

	private func _sign(using options: Options) {
		let generator = UIImpactFeedbackGenerator(style: .light)
		generator.impactOccurred()
		_isSigning = true
		
		FR.signPackageFile(
			app,
			using: options,
			icon: appIcon,
			certificate: _selectedCert(),
			onProgress: { progress in
				withAnimation(.smooth) { _signingProgress = min(max(progress, 0), 1) }
			}
		) { error in
			if let error {
				let ok = UIAlertAction(title: .localized("Dismiss"), style: .cancel) { _ in
					dismiss()
				}
				
				UIAlertController.showAlert(
					title: .localized("Error"),
					message: error.localizedDescription,
					actions: [ok]
				)
			} else {
				if
					_temporaryOptions.post_deleteAppAfterSigned,
					!app.isSigned
				{
					Storage.shared.deleteApp(for: app)
				}
				
				let shouldInstall = _temporaryOptions.post_installAppAfterSigned || signAndInstall

				withAnimation(.easeOut(duration: 0.15)) { _signingProgress = 1 }
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
					if shouldInstall {
						DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
							NotificationCenter.default.post(name: Notification.Name("Feather.installApp"), object: nil)
						}
					}
					dismiss()
				}
			}
		}
	}
}
