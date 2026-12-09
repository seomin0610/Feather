//
//  OnDevicePairingView.swift
//  Feather
//
//  Created by Jeongmin on 18.11.2026.
//

import SwiftUI
import UserNotifications
import IDeviceSwift

struct OnDevicePairingView: View {
	@Environment(\.dismiss) private var _dismiss
	@Environment(\.scenePhase) private var _scenePhase
	@State private var _pin: String?
	@State private var _state: _State = .waiting
	@State private var _attempt = 0

	var onPaired: () -> Void = {}

	private enum _State: Equatable {
		case waiting, paired
		case failed(String)
	}

	private static let _hostName = "Feather"
	private static let _notificationIdentifier = "Feather.onDevicePairing"

	var body: some View {
		NavigationStack {
			GeometryReader { proxy in
				ScrollView {
					_content()
						.frame(maxWidth: .infinity, minHeight: proxy.size.height)
				}
			}
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(_state == .paired ? .localized("Done") : .localized("Cancel")) { _dismiss() }
				}
			}
		}
		.interactiveDismissDisabled(_state == .waiting)
		.task(id: _attempt) { await _pair() }
		.onChange(of: _scenePhase) { phase in
			if phase == .active { _clearNotification() }
			guard phase == .background, _state == .waiting, _pin == nil else { return }
			SettingsGuide.announce()
		}
		.onChange(of: _state) { state in
			guard state != .waiting else { return }
			SettingsGuide.stop()
		}
		.onDisappear {
			SettingsGuide.stop()
			_clearNotification()
		}
	}

	private func _content() -> some View {
		VStack(spacing: 24) {
			Spacer(minLength: 24)

			_header()

			VStack(alignment: .leading, spacing: 18) {
				_step(1, .localized("Open Settings › Privacy & Security › Developer Mode."))
				_step(2, .localized("At the bottom, tap \"Pair with Feather\" and enter your passcode."))
				_step(3, .localized("Enter the code shown here."))
			}
			.frame(maxWidth: 420, alignment: .leading)
			.padding(.horizontal, 32)

			Spacer(minLength: 24)

			_actions()
				.frame(maxWidth: 420)
				.padding(.horizontal, 24)
				.padding(.bottom, 16)
		}
	}

	private func _pair() async {
		#if !targetEnvironment(macCatalyst)
		BackgroundAudioManager.shared.start("pairing")
		defer { BackgroundAudioManager.shared.stop("pairing") }
		#endif
		PairingTask.begin(title: .localized("Pair with Feather"), subtitle: .localized("Privacy & Security › Developer Mode › Pair with Feather"))
		defer { PairingTask.end(success: _state == .paired) }
		_ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])

		do {
			try await HeartbeatManager.shared.pairAsHost(name: Self._hostName) { pin in
				withAnimation { _pin = pin }
				SettingsGuide.show(code: pin, title: .localized("Pairing Code"))
				PairingTask.update(subtitle: "\(String.localized("Pairing Code")): \(pin)", progress: 60)
				_postNotification(pin: pin)
			}
			withAnimation { _state = .paired }
			onPaired()
		} catch is CancellationError {
		} catch {
			withAnimation { _state = .failed(String(describing: error)) }
		}
		if _state == .waiting, !Task.isCancelled {
			withAnimation { _state = .failed(.localized("Pairing stopped before it finished.")) }
		}
		_clearNotification()
	}

	private func _openSettings() {
		if !PairingTask.isRunning {
			SettingsGuide.start(
				title: .localized("Pair with Feather"),
				path: .localized("Privacy & Security › Developer Mode › Pair with Feather"),
				symbol: "link.badge.plus"
			)
		}
		UIApplication.openApp(with: "com.apple.Preferences")
	}

	private func _postNotification(pin: String) {
		guard UIApplication.shared.applicationState != .active else { return }
		let content = UNMutableNotificationContent()
		content.title = .localized("Pairing Code")
		content.subtitle = pin
		content.body = .localized("Enter this code in Settings to pair with Feather.")
		content.sound = .default
		content.interruptionLevel = .timeSensitive
		UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self._notificationIdentifier, content: content, trigger: nil))
	}

	private func _clearNotification() {
		let center = UNUserNotificationCenter.current()
		center.removePendingNotificationRequests(withIdentifiers: [Self._notificationIdentifier])
		center.removeDeliveredNotifications(withIdentifiers: [Self._notificationIdentifier])
	}
}

extension OnDevicePairingView {
	@ViewBuilder
	private func _header() -> some View {
		VStack(spacing: 12) {
			switch _state {
			case .paired:
				Image(systemName: "checkmark.seal.fill")
					.font(.system(size: 72))
					.foregroundStyle(.green)
				Text(.localized("Paired"))
					.font(.system(size: 28, weight: .bold))
				Text(.localized("Feather is paired with this device and can install apps with idevice."))
					.font(.subheadline)
					.foregroundStyle(.secondary)
			case .failed(let message):
				Image(systemName: "xmark.octagon.fill")
					.font(.system(size: 72))
					.foregroundStyle(.red)
				Text(.localized("Pairing Failed"))
					.font(.system(size: 28, weight: .bold))
				Text(verbatim: message)
					.font(.footnote)
					.foregroundStyle(.secondary)
			case .waiting:
				if let _pin {
					Text(verbatim: _pin)
						.font(.system(size: 48, weight: .bold, design: .monospaced))
						.tracking(6)
						.textSelection(.enabled)
					Text(.localized("Enter this code in Settings to pair with Feather."))
						.font(.subheadline)
						.foregroundStyle(.secondary)
				} else {
					Image(systemName: "link.badge.plus")
						.font(.system(size: 72))
						.foregroundStyle(Color.accentColor)
					Text(.localized("Pair on This Device"))
						.font(.system(size: 28, weight: .bold))
					Label(.localized("Waiting for Settings…"), systemImage: "clock")
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
			}
		}
		.multilineTextAlignment(.center)
		.padding(.horizontal, 32)
	}

	private func _step(_ number: Int, _ text: String) -> some View {
		HStack(alignment: .top, spacing: 14) {
			Text(verbatim: "\(number)")
				.font(.subheadline.bold())
				.foregroundStyle(.white)
				.frame(width: 26, height: 26)
				.background(Color.accentColor, in: Circle())
			Text(text)
				.font(.subheadline)
				.fixedSize(horizontal: false, vertical: true)
		}
	}

	@ViewBuilder
	private func _actions() -> some View {
		switch _state {
		case .waiting:
			Button(action: _openSettings) {
				Label(.localized("Open Settings"), systemImage: "gear")
					.font(.headline)
					.foregroundStyle(.white)
					.frame(maxWidth: .infinity)
					.padding(.vertical, 14)
					.background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
			}
			Text(.localized("Developer Mode must be on. Keep Feather running until pairing finishes."))
				.font(.footnote)
				.foregroundStyle(.secondary)
				.multilineTextAlignment(.center)
				.padding(.top, 8)
		case .failed:
			Button {
				_pin = nil
				_state = .waiting
				_attempt += 1
			} label: {
				Text(.localized("Try Again"))
					.font(.headline)
					.foregroundStyle(.white)
					.frame(maxWidth: .infinity)
					.padding(.vertical, 14)
					.background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
			}
		case .paired:
			EmptyView()
		}
	}
}
