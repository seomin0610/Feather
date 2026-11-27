//
//  AppStoreActionSigner.swift
//  Feather
//

import Foundation
import OSLog

final class AppStoreActionSigner {

	struct Config {
		let setupURL: URL
		let certificateURL: URL
		let version: UInt32
	}

	enum SignerError: LocalizedError {
		case setupFailed(String)
		case closed

		var errorDescription: String? {
			switch self {
			case .setupFailed(let detail):
				return .localized("Couldn't prepare the App Store request signature (%@).", arguments: detail)
			case .closed:
				return .localized("The App Store request signer was already closed.")
			}
		}
	}

	static let userAgent = "Configurator/2.17 (Macintosh; OS X 15.2; 24C5089c) AppleWebKit/0620.1.16.11.6"

	private static let _certificateKey = "sign-sap-setup-cert"
	private static let _bufferKey = "sign-sap-setup-buffer"

	private let _machine: SAPGuestMachine
	private let _lock = NSLock()
	private var _context: UInt64

	private init(machine: SAPGuestMachine, context: UInt64) {
		_machine = machine
		_context = context
	}

	deinit {
		close()
	}

	static func make(config: Config, hardwareID: [UInt8], session: URLSession = .shared) async throws -> AppStoreActionSigner {
		guard SAPAssetDownloader.hasCachedAssets() else {
			throw SAPMachineManager.MachineError.assetsMissing
		}

		async let certificate = _fetchCertificate(config.certificateURL, session: session)
		let booted = try await Task.detached(priority: .userInitiated) { () -> (SAPGuestMachine, UInt64) in
			let assets = try SAPAssetDownloader().loadCachedAssets()
			let machine = try SAPGuestMachine(
				coreFP: assets.coreFPData,
				commerceCore: assets.commerceCoreData,
				commerceKit: assets.commerceKitData,
				icxs: assets.icxsData
			)
			return (machine, try machine.initialize(hardwareID: hardwareID))
		}.value
		let signer = AppStoreActionSigner(machine: booted.0, context: booted.1)

		let setupRequest = try await signer._exchange(version: config.version, hardwareID: hardwareID, input: try await certificate)
		guard setupRequest.state == 1, !setupRequest.output.isEmpty else {
			throw SignerError.setupFailed("unexpected setup state \(setupRequest.state)")
		}

		let reply = try await _postSetup(config.setupURL, buffer: setupRequest.output, session: session)
		let finished = try await signer._exchange(version: config.version, hardwareID: hardwareID, input: reply)
		guard finished.state == 0 else {
			throw SignerError.setupFailed("setup finished in state \(finished.state)")
		}

		Logger.misc.info("[ActionSigner] SAP session ready")
		return signer
	}

	private func _exchange(version: UInt32, hardwareID: [UInt8], input: [UInt8]) async throws -> (output: [UInt8], state: Int32) {
		try await Task.detached(priority: .userInitiated) { [self] in
			try _locked { context in
				try _machine.exchange(version: version, hardwareID: hardwareID, context: context, input: input)
			}
		}.value
	}

	func signature(for body: Data) throws -> String {
		let signature = try _locked { context in
			try _machine.sign(context: context, input: [UInt8](body))
		}
		guard !signature.isEmpty else { throw SignerError.setupFailed("empty signature") }
		return Data(signature).base64EncodedString()
	}

	func close() {
		_lock.lock()
		defer { _lock.unlock() }
		guard _context != 0 else { return }
		try? _machine.teardown(context: _context)
		_context = 0
	}

	private func _locked<T>(_ body: (UInt64) throws -> T) throws -> T {
		_lock.lock()
		defer { _lock.unlock() }
		guard _context != 0 else { throw SignerError.closed }
		return try body(_context)
	}

	private static func _fetchCertificate(_ url: URL, session: URLSession) async throws -> [UInt8] {
		var request = URLRequest(url: url)
		request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
		return try await _send(request, key: _certificateKey, session: session)
	}

	private static func _postSetup(_ url: URL, buffer: [UInt8], session: URLSession) async throws -> [UInt8] {
		var request = URLRequest(url: url)
		request.httpMethod = "POST"
		request.setValue("application/x-plist", forHTTPHeaderField: "Content-Type")
		request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
		request.httpBody = try PropertyListSerialization.data(
			fromPropertyList: [_bufferKey: Data(buffer)],
			format: .xml,
			options: 0
		)
		return try await _send(request, key: _bufferKey, session: session)
	}

	private static func _send(_ request: URLRequest, key: String, session: URLSession) async throws -> [UInt8] {
		let (data, response) = try await session.data(for: request)
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		guard status == 200 else {
			throw SignerError.setupFailed("\(request.url?.host ?? "?") returned HTTP \(status)")
		}
		guard
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let value = plist[key] as? Data,
			!value.isEmpty
		else {
			throw SignerError.setupFailed("response is missing \(key)")
		}
		return [UInt8](value)
	}
}
