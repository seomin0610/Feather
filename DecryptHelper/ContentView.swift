//
//  ContentView.swift
//  DecryptHelper
//

import SwiftUI
import Foundation
import OSLog

struct ContentView: View {
	enum Phase: Equatable {
		case idle
		case running
		case completed(slices: UInt32)
		case failed(message: String)
	}

	@State private var embedded: EmbeddedAppInfo? = EmbeddedAppInfo.read()
	@State private var phase: Phase = .idle
	@State private var logLines: [String] = []

	private let log = Logger(subsystem: "com.tetherless.decrypthelper", category: "UI")

	var body: some View {
		NavigationStack {
			VStack(spacing: 24) {
				if let embedded {
					header(for: embedded)
					statusArea
					Spacer()
					actionArea(for: embedded)
				} else {
					missingEmbeddedView
				}
			}
			.padding(24)
			.frame(maxWidth: .infinity, maxHeight: .infinity)
			.navigationTitle("DecryptHelper")
			.navigationBarTitleDisplayMode(.inline)
		}
	}

	private func header(for app: EmbeddedAppInfo) -> some View {
		VStack(spacing: 12) {
			if let icon = app.icon {
				Image(uiImage: icon)
					.resizable()
					.interpolation(.high)
					.frame(width: 96, height: 96)
					.clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
					.shadow(radius: 6, y: 2)
			} else {
				RoundedRectangle(cornerRadius: 20, style: .continuous)
					.fill(.secondary.opacity(0.2))
					.frame(width: 96, height: 96)
					.overlay(Image(systemName: "app.dashed").font(.largeTitle).foregroundStyle(.secondary))
			}

			VStack(spacing: 2) {
				Text(app.name).font(.title2).bold()
				if let version = app.version {
					Text("Version \(version)").font(.subheadline).foregroundStyle(.secondary)
				}
				if let bid = app.bundleIdentifier {
					Text(bid).font(.caption.monospaced()).foregroundStyle(.tertiary)
				}
			}
		}
	}

	private var statusArea: some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack(spacing: 8) {
				phaseIcon
				Text(phaseTitle).font(.headline)
				Spacer()
			}

			if !logLines.isEmpty {
				ScrollView {
					VStack(alignment: .leading, spacing: 4) {
						ForEach(Array(logLines.enumerated()), id: \.offset) { _, line in
							Text(line).font(.caption.monospaced()).foregroundStyle(.secondary)
						}
					}
					.frame(maxWidth: .infinity, alignment: .leading)
				}
				.frame(maxHeight: 120)
			}
		}
		.padding()
		.background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary.opacity(0.5)))
	}

	@ViewBuilder
	private var phaseIcon: some View {
		switch phase {
		case .idle:
			Image(systemName: "circle.dashed").foregroundStyle(.secondary)
		case .running:
			ProgressView().controlSize(.small)
		case .completed:
			Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
		case .failed:
			Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
		}
	}

	private var phaseTitle: String {
		switch phase {
		case .idle:
			return NSLocalizedString("Ready", comment: "")
		case .running:
			return NSLocalizedString("Decrypting", comment: "")
		case .completed(let slices):
			return String(
				format: NSLocalizedString("Decrypted %lld slice(s)", comment: ""),
				Int64(slices)
			)
		case .failed(let message):
			return message
		}
	}

	@ViewBuilder
	private func actionArea(for app: EmbeddedAppInfo) -> some View {
		switch phase {
		case .idle:
			primaryButton(title: "Start Decryption", systemImage: "lock.open.fill") {
				start(app: app)
			}
		case .running:
			primaryButton(title: "Working…", systemImage: "hourglass", disabled: true) {}
		case .completed:
			primaryButton(title: "Return to Feather", systemImage: "arrowshape.turn.up.left.fill") {
				returnToFeather(success: true)
			}
		case .failed:
			VStack(spacing: 10) {
				primaryButton(title: "Retry", systemImage: "arrow.clockwise") {
					start(app: app)
				}
				Button {
					returnToFeather(success: false)
				} label: {
					Text("Return to Feather").frame(maxWidth: .infinity)
				}
				.buttonStyle(.bordered)
				.controlSize(.large)
			}
		}
	}

	private func primaryButton(title: LocalizedStringKey, systemImage: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			HStack {
				Image(systemName: systemImage)
				Text(title).bold()
			}
			.frame(maxWidth: .infinity)
		}
		.buttonStyle(.borderedProminent)
		.controlSize(.large)
		.disabled(disabled)
	}

	private var missingEmbeddedView: some View {
		VStack(spacing: 16) {
			Image(systemName: "questionmark.folder")
				.font(.system(size: 56))
				.foregroundStyle(.secondary)
			Text("No embedded app found").font(.title3).bold()
			Text("Expected a .app bundle under EmbeddedPayload/ inside this helper.")
				.font(.footnote)
				.multilineTextAlignment(.center)
				.foregroundStyle(.secondary)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}

	private func start(app: EmbeddedAppInfo) {
		phase = .running
		logLines = []
		log.info("User tapped Start Decryption")

		Task.detached(priority: .userInitiated) {
			var captured: [String] = []
			let appendLog: (String) -> Void = { line in
				captured.append(line)
			}

			let outcome: Result<DecryptResult, Error>
			do {
				let result = try Decryptor.run(embedded: app, log: appendLog)
				outcome = .success(result)
			} catch {
				outcome = .failure(error)
			}

			switch outcome {
			case .success(let result):
				try? DocumentExporter.writeResult(.init(
					success: true,
					slicesDecrypted: Int(result.slicesDecrypted),
					executablePath: result.decryptedBinaryURL.path,
					error: nil,
					files: result.files,
					failures: result.failures
				))
				await MainActor.run {
					logLines = captured
					phase = .completed(slices: result.slicesDecrypted)
				}
			case .failure(let error):
				let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
				try? DocumentExporter.writeResult(.init(
					success: false,
					slicesDecrypted: 0,
					executablePath: app.executablePath.path,
					error: message
				))
				await MainActor.run {
					logLines = captured
					phase = .failed(message: message)
				}
			}
		}
	}

	private func returnToFeather(success: Bool) {
		let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
		Task { @MainActor in
			DocumentExporter.openCallback(success: success, bundleId: bundleId)
		}
	}
}

#Preview {
	ContentView()
}
