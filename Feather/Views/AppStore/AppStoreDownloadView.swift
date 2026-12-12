//
//  AppStoreDownloadView.swift
//  Feather
//

import SwiftUI
import Combine
import NukeUI
import NimbleViews

struct AppStoreDownloadView: View {
	@Environment(\.dismiss) private var dismiss
	@StateObject private var _viewModel = AppStoreDownloadViewModel()
	@StateObject private var _versionList: AppStoreVersionListViewModel

	let app: AppSearchResult

	init(app: AppSearchResult) {
		self.app = app
		self.__versionList = StateObject(wrappedValue: AppStoreVersionListViewModel(adamId: app.id, storeCountry: app.storeCountry))
	}

	var body: some View {
		NBNavigationView("", displayMode: .inline) {
			Form {
				_appInfoSection()
				_progressSection()
				_actionsSection()
			}
			.toolbar {
				NBToolbarButton(role: .dismiss)
			}
			.onAppear {
				_viewModel.refreshReadiness()
			}
			.alert(.localized("Verification Code"), isPresented: $_viewModel.isVerificationCodePresenting) {
				TextField(.localized("Verification Code"), text: $_viewModel.verificationCode)
					.keyboardType(.numberPad)
					.textContentType(.oneTimeCode)
				Button(.localized("Cancel"), role: .cancel) {
					_viewModel.verificationCode = ""
				}
				Button(.localized("Verify")) {
					_viewModel.submitVerificationCode(app: app)
				}
			} message: {
				Text(.localized("Your App Store session expired and Apple needs a verification code to renew it. Enter the code sent to your trusted device, or get one in the Settings app under your name → Sign-In & Security."))
			}
		}
	}
}

extension AppStoreDownloadView {
	@ViewBuilder
	private func _appInfoSection() -> some View {
		NBSection(.localized("App")) {
			HStack(spacing: 14) {
				if let iconURL = app.icon {
					LazyImage(url: iconURL) { state in
						if let image = state.image {
							image
								.resizable()
								.scaledToFill()
						} else {
							RoundedRectangle(cornerRadius: 12)
								.fill(Color.gray.opacity(0.2))
						}
					}
					.frame(width: 50, height: 50)
					.clipShape(RoundedRectangle(cornerRadius: 12))
				} else {
					RoundedRectangle(cornerRadius: 12)
						.fill(Color.gray.opacity(0.2))
						.frame(width: 50, height: 50)
				}

				VStack(alignment: .leading, spacing: 4) {
					Text(verbatim: app.name)
						.font(.headline)
					if !app.bundleId.isEmpty {
						Text(verbatim: app.bundleId)
							.font(.caption)
							.foregroundStyle(.secondary)
					}
					if !app.developer.isEmpty {
						Text(verbatim: app.developer)
							.font(.caption2)
							.foregroundStyle(.tertiary)
					}
				}
			}

			if _viewModel.accounts.count > 1 {
				Picker(selection: Binding(
					get: { _viewModel.activeEmail ?? "" },
					set: { _viewModel.switchAccount(to: $0) }
				)) {
					ForEach(_viewModel.accounts, id: \.email) { account in
						Text(verbatim: account.countryCode.map { "\(AppStoreStorefront.flag(for: $0)) \(account.email)" } ?? account.email)
							.tag(account.email)
					}
				} label: {
					Label(.localized("Apple ID"), systemImage: "person.crop.circle")
				}
				.pickerStyle(.menu)
				.disabled(_viewModel.phase == .running)
			}

			NavigationLink {
				AppStoreVersionPickerView(
					versionList: _versionList,
					selection: $_viewModel.selectedVersion
				)
			} label: {
				HStack {
					Label(.localized("Version"), systemImage: "clock.arrow.circlepath")
					Spacer()
					Text(verbatim: _selectedVersionText)
						.foregroundStyle(.secondary)
				}
			}
			.disabled(!_viewModel.canStart || _viewModel.phase == .running)
		}
	}

	private var _selectedVersionText: String {
		guard let choice = _viewModel.selectedVersion else {
			return app.version.isEmpty ? .localized("Latest") : .localized("Latest (%@)", arguments: app.version)
		}
		return choice.version ?? _versionList.infos[choice.id]?.version ?? "ID \(choice.id)"
	}

	@ViewBuilder
	private func _progressSection() -> some View {
		NBSection(.localized("Status")) {
			VStack(alignment: .leading, spacing: 12) {
				_stepRow(
					.localized("Purchase"),
					step: .purchase,
					systemImage: "cart"
				)
				_stepRow(
					.localized("Download"),
					step: .download,
					systemImage: "arrow.down.circle"
				)
				_stepRow(
					.localized("Sinf Injection"),
					step: .sinfInjection,
					systemImage: "lock.shield"
				)
				_stepRow(
					.localized("Import to Library"),
					step: .importToLibrary,
					systemImage: "square.and.arrow.down"
				)

				if _viewModel.phase != .idle {
					Divider()

					HStack {
						_phaseIcon()
						Text(verbatim: _viewModel.statusText)
							.font(.subheadline)
					}

					if _viewModel.phase == .running {
						ProgressView(value: _viewModel.progress)
							.progressViewStyle(.linear)

						if _viewModel.currentStep == .download, let detail = _viewModel.downloadDetail {
							Text(verbatim: detail)
								.font(.caption.monospacedDigit())
								.foregroundStyle(.secondary)
						}
					}
				}
			}
			.padding(.vertical, 4)
		}
	}

	@ViewBuilder
	private func _actionsSection() -> some View {
		NBSection(.localized("Actions")) {
			switch _viewModel.phase {
			case .idle:
				Button {
					_viewModel.startDownload(app: app)
				} label: {
					Label(.localized("Download & Import"), systemImage: "arrow.down.app")
				}
				.disabled(!_viewModel.canStart)

				if let reason = _viewModel.blockedReason {
					Label(reason, systemImage: "person.crop.circle.badge.exclamationmark")
						.font(.subheadline)
						.foregroundStyle(.secondary)
				}

			case .running:
				Button(role: .destructive) {
					_viewModel.cancel()
				} label: {
					Label(.localized("Cancel"), systemImage: "xmark.circle")
				}

			case .completed:
				Label(
					.localized("App has been downloaded and imported to your library."),
					systemImage: "checkmark.seal.fill"
				)
				.font(.subheadline)
				.foregroundStyle(.green)

				Button {
					dismiss()
				} label: {
					Label(.localized("Done"), systemImage: "checkmark.circle")
				}

			case .failed:
				if let error = _viewModel.errorMessage {
					Label(error, systemImage: "xmark.octagon")
						.font(.subheadline)
						.foregroundStyle(.red)
				}

				if let account = _viewModel.suggestedAccount {
					Button {
						_viewModel.switchAccountAndRetry(account, app: app)
					} label: {
						Label(String.localized("Switch to %@ and Retry", arguments: account.email), systemImage: "person.2.circle")
					}
				} else if _viewModel.isRegionFailure {
					NavigationLink {
						AppStoreAccountView()
					} label: {
						Label(.localized("Add Apple ID"), systemImage: "person.badge.plus")
					}
				}

				Button {
					_viewModel.startDownload(app: app)
				} label: {
					Label(.localized("Retry"), systemImage: "arrow.clockwise")
				}
			}
		}
	}

	@ViewBuilder
	private func _stepRow(_ title: String, step: AppStoreDownloadViewModel.Step, systemImage: String) -> some View {
		HStack(spacing: 10) {
			Image(systemName: systemImage)
				.frame(width: 20)
				.foregroundStyle(_stepColor(step))

			Text(verbatim: title)
				.font(.subheadline)
				.foregroundStyle(_stepColor(step))

			Spacer()

			if _viewModel.currentStep == step && _viewModel.phase == .running {
				ProgressView()
					.controlSize(.small)
			} else if _viewModel.completedSteps.contains(step) {
				Image(systemName: "checkmark.circle.fill")
					.foregroundStyle(.green)
					.font(.caption)
			}
		}
	}

	private func _stepColor(_ step: AppStoreDownloadViewModel.Step) -> Color {
		if _viewModel.completedSteps.contains(step) {
			return .green
		}
		if _viewModel.currentStep == step && _viewModel.phase == .running {
			return .accentColor
		}
		return .secondary
	}

	@ViewBuilder
	private func _phaseIcon() -> some View {
		switch _viewModel.phase {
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

class AppStoreDownloadViewModel: ObservableObject {
	enum Phase {
		case idle
		case running
		case completed
		case failed
	}

	enum Step: Hashable {
		case purchase
		case download
		case sinfInjection
		case importToLibrary
	}

	@Published var phase: Phase = .idle
	@Published var progress: Double = 0
	@Published var statusText: String = ""
	@Published var errorMessage: String?
	@Published var currentStep: Step?
	@Published var completedSteps: Set<Step> = []
	@Published var canStart: Bool = false
	@Published var blockedReason: String?
	@Published var isVerificationCodePresenting: Bool = false
	@Published var verificationCode: String = ""
	@Published var selectedVersion: AppStoreVersionChoice? {
		didSet {
			if selectedVersion != oldValue {
				_resetFinishedRun()
			}
		}
	}
	@Published var accounts: [AppStoreAccountInfo] = []
	@Published var activeEmail: String?
	@Published var suggestedAccount: AppStoreAccountInfo?
	@Published var isRegionFailure = false
	@Published var downloadDetail: String?

	private var _downloadTask: Task<Void, Never>?
	private let _downloader = AppStoreDownloader()
	private var _renewalObserver: AnyCancellable?
	private var _accountObserver: AnyCancellable?
	private let _backgroundHolder = "appstore.\(UUID().uuidString)"

	init() {
		_reloadAccounts()
		refreshReadiness()
		_accountObserver = NotificationCenter.default.publisher(for: AppStoreKeychain.didChangeNotification)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				guard let self else { return }
				self._reloadAccounts()
				self.refreshReadiness()
				self._resetFinishedRun()
			}
		_renewalObserver = _downloader.$isRenewingSession
			.removeDuplicates()
			.dropFirst()
			.receive(on: DispatchQueue.main)
			.sink { [weak self] renewing in
				guard let self, self.phase == .running, self.currentStep == .purchase else { return }
				self.statusText = renewing
					? .localized("Renewing App Store session...")
					: .localized("Acquiring license...")
			}
	}

	func switchAccount(to email: String) {
		guard email != activeEmail else { return }
		AppStoreKeychain.setActive(email: email)
	}

	func switchAccountAndRetry(_ account: AppStoreAccountInfo, app: AppSearchResult) {
		AppStoreKeychain.setActive(email: account.email)
		_reloadAccounts()
		refreshReadiness()
		startDownload(app: app)
	}

	private func _reloadAccounts() {
		accounts = AppStoreKeychain.loadAll()
		activeEmail = AppStoreKeychain.load()?.email
	}

	private func _resetFinishedRun() {
		guard phase == .completed || phase == .failed else { return }
		phase = .idle
		progress = 0
		statusText = ""
		errorMessage = nil
		currentStep = nil
		completedSteps = []
		suggestedAccount = nil
		isRegionFailure = false
	}

	func refreshReadiness() {
		guard let account = AppStoreKeychain.load() else {
			canStart = false
			blockedReason = .localized("Sign in to your Apple ID in Settings to download apps.")
			return
		}
		if account.passwordToken.isEmpty || account.dsPersonId.isEmpty {
			canStart = false
			blockedReason = .localized("Your sign-in predates the iTunes authenticate step. Sign out and sign in again in Settings.")
			return
		}
		if !SAPAssetDownloader.hasCachedAssets() {
			canStart = false
			blockedReason = .localized("SAP assets have not been downloaded yet. Open Settings → SAP Assets.")
			return
		}
		canStart = true
		blockedReason = nil
	}

	func startDownload(app: AppSearchResult) {
		_downloadTask?.cancel()
		phase = .running
		progress = 0
		statusText = .localized("Preparing...")
		errorMessage = nil
		suggestedAccount = nil
		isRegionFailure = false
		completedSteps = []
		currentStep = nil
		_keepRunningInBackground(true)

		_downloadTask = Task { @MainActor in
			do {
				try await _runDownloadFlow(app: app)

				guard !Task.isCancelled else { return }

				phase = .completed
				progress = 1.0
				statusText = .localized("Complete!")
				currentStep = nil
				_keepRunningInBackground(false)
			} catch is CancellationError {
			} catch {
				guard !Task.isCancelled else { return }
				phase = .failed
				_keepRunningInBackground(false)
				errorMessage = error.localizedDescription
				statusText = error.localizedDescription
				switch error {
				case AppStoreDownloadError.verificationCodeRequired:
					verificationCode = ""
					isVerificationCodePresenting = true
				case AppStoreDownloadError.regionMismatch(_, let storeCountry):
					isRegionFailure = true
					suggestedAccount = accounts.first {
						$0.email != activeEmail && $0.countryCode?.lowercased() == storeCountry
					}
				case AppStoreDownloadError.notInAccountRegion:
					isRegionFailure = true
				default:
					break
				}
			}
		}
	}

	func submitVerificationCode(app: AppSearchResult) {
		let code = verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
		verificationCode = ""
		guard !code.isEmpty, let account = AppStoreKeychain.load() else { return }

		_downloadTask?.cancel()
		phase = .running
		errorMessage = nil
		statusText = .localized("Renewing App Store session...")
		_keepRunningInBackground(true)

		_downloadTask = Task { @MainActor in
			do {
				_ = try await AppStoreReauthenticator.shared.refreshedAccount(replacing: account, authCode: code)
			} catch {
				guard !Task.isCancelled else { return }
				phase = .failed
				_keepRunningInBackground(false)
				errorMessage = error.localizedDescription
				statusText = error.localizedDescription
				return
			}
			guard !Task.isCancelled else { return }
			startDownload(app: app)
		}
	}

	func cancel() {
		_downloadTask?.cancel()
		_downloadTask = nil
		phase = .idle
		currentStep = nil
		statusText = .localized("Cancelled.")
		_keepRunningInBackground(false)
	}

	private func _keepRunningInBackground(_ enabled: Bool) {
		#if !targetEnvironment(macCatalyst)
		if enabled {
			BackgroundAudioManager.shared.start(_backgroundHolder)
		} else {
			BackgroundAudioManager.shared.stop(_backgroundHolder)
		}
		#endif
	}

	private func _reportDownload(received: Int64, expected: Int64) {
		guard phase == .running, currentStep == .download, expected > 0 else { return }
		progress = 0.25 + 0.45 * min(Double(received) / Double(expected), 1)
		downloadDetail = "\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))"
		if received >= expected {
			statusText = .localized("Verifying download...")
		}
	}

	private func _runDownloadFlow(app: AppSearchResult) async throws {
		guard
			let accountInfo = AppStoreKeychain.load(),
			!accountInfo.passwordToken.isEmpty,
			!accountInfo.dsPersonId.isEmpty
		else {
			throw AppStoreDownloadError.purchaseFailed(.localized("Sign in to your Apple ID in Settings first."))
		}

		let sapSession = AppStoreSAPSession()

		currentStep = .purchase
		statusText = .localized("Acquiring license...")
		progress = 0.05
		let purchaseResult = try await _downloader.purchase(
			adamId: app.id,
			versionId: selectedVersion?.id,
			storeCountry: app.storeCountry,
			accountInfo: accountInfo,
			sapSession: sapSession
		)
		try Task.checkCancellation()
		completedSteps.insert(.purchase)
		progress = 0.25

		currentStep = .download
		statusText = .localized("Downloading IPA...")
		downloadDetail = nil
		let downloadResult = try await _downloader.download(
			purchaseResult: purchaseResult,
			accountInfo: accountInfo
		) { [weak self] received, expected in
			Task { @MainActor [weak self] in
				self?._reportDownload(received: received, expected: expected)
			}
		}
		try Task.checkCancellation()
		completedSteps.insert(.download)
		progress = 0.7

		currentStep = .sinfInjection
		statusText = .localized("Injecting sinf files...")
		let injectedIPA = try AppStoreSinfInjector.combine(
			ipaURL: downloadResult.ipaURL,
			sinfs: downloadResult.sinfs,
			iTunesMetadata: downloadResult.iTunesMetadata
		)
		try Task.checkCancellation()
		completedSteps.insert(.sinfInjection)
		progress = 0.85

		currentStep = .importToLibrary
		statusText = .localized("Importing to library...")
		try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
			FR.handlePackageFile(injectedIPA) { error in
				if let error { cont.resume(throwing: error) }
				else { cont.resume() }
			}
		}
		completedSteps.insert(.importToLibrary)
	}
}
