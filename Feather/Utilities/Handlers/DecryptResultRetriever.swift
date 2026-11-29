//
//  DecryptResultRetriever.swift
//  Feather
//

import Foundation
import IDevice
import IDeviceSwift
import OSLog

final class DecryptResultRetriever {

	@discardableResult
	func retrieveAll(bundleId: String, into appURL: URL, mainExecutable: String) async throws -> [String] {
		try _withDocuments(bundleId: bundleId) { afc in
			let result = try? JSONDecoder().decode(DecryptResult.self, from: _readDocument(afc, "decrypt_result.json"))
			if let failures = result?.failures, !failures.isEmpty {
				Logger.misc.error("[DecryptRetriever] helper couldn't decrypt: \(failures.keys.sorted().joined(separator: ", "), privacy: .public)")
			}

			var replaced: [String] = []
			let files = result?.files ?? []

			if files.isEmpty {
				try _replace(appURL.appendingPathComponent(mainExecutable), with: _readDocument(afc, "decrypted_binary"))
				replaced.append(mainExecutable)
			} else {
				for relative in files {
					guard !relative.contains("..") else { continue }
					let target = appURL.appendingPathComponent(relative)
					guard FileManager.default.fileExists(atPath: target.path) else {
						Logger.misc.warning("[DecryptRetriever] \(relative, privacy: .public) not in the app, skipping")
						continue
					}
					try _replace(target, with: _readDocument(afc, "decrypted/\(relative)"))
					replaced.append(relative)
				}
			}

			Logger.misc.info("[DecryptRetriever] replaced \(replaced.count) binaries: \(replaced.joined(separator: ", "), privacy: .public)")
			return replaced
		}
	}

	func readResult(bundleId: String) async throws -> DecryptResult {
		try _withDocuments(bundleId: bundleId) { afc in
			try JSONDecoder().decode(DecryptResult.self, from: _readDocument(afc, "decrypt_result.json"))
		}
	}

	func uninstallHelper(bundleId: String) throws {
		let transport = try _openTransport()
		defer { transport.free() }

		var client: OpaquePointer?
		let connectErr: UnsafeMutablePointer<IdeviceFfiError>?
		switch transport {
		case .lockdown(let provider, _):
			connectErr = installation_proxy_connect(provider, &client)
		case .rsd(let adapter, let handshake):
			connectErr = installation_proxy_connect_rsd(adapter, handshake, &client)
		}
		guard connectErr == nil else {
			throw DecryptRetrieverError.uninstallFailed(IDeviceSwiftError(connectErr).description)
		}
		defer { installation_proxy_client_free(client) }

		let err = installation_proxy_uninstall(client, bundleId, nil)
		guard err == nil else {
			throw DecryptRetrieverError.uninstallFailed(IDeviceSwiftError(err).description)
		}
		Logger.misc.info("[DecryptRetriever] uninstalled helper \(bundleId, privacy: .public)")
	}

	private func _withDocuments<T>(bundleId: String, _ body: (OpaquePointer?) throws -> T) throws -> T {
		let (transport, haClient) = try _connectHouseArrest()
		// house_arrest_vend_documents consumes the house_arrest client, so never free it here
		defer { transport.free() }

		var afcClient: OpaquePointer?
		let vendErr = bundleId.withCString { cBundleId in
			house_arrest_vend_documents(haClient, cBundleId, &afcClient)
		}
		guard vendErr == nil else {
			throw DecryptRetrieverError.vendDocsFailed(IDeviceSwiftError(vendErr).description)
		}
		defer { afc_client_free(afcClient) }

		return try body(afcClient)
	}

	private func _readDocument(_ afcClient: OpaquePointer?, _ name: String) throws -> Data {
		var afcFile: OpaquePointer?
		var opened = false
		for path in ["Documents/\(name)", name] {
			if afc_file_open(afcClient, path, AfcRdOnly, &afcFile) == nil, afcFile != nil {
				opened = true
				break
			}
			afcFile = nil
		}
		guard opened else {
			Logger.misc.error("[DecryptRetriever] \(name, privacy: .public) not found in helper container")
			throw DecryptRetrieverError.fileNotFound(name)
		}

		var dataPtr: UnsafeMutablePointer<UInt8>?
		var dataLen: Int = 0
		let readErr = afc_file_read_entire(afcFile, &dataPtr, &dataLen)
		afc_file_close(afcFile)

		guard readErr == nil, let ptr = dataPtr, dataLen > 0 else {
			throw DecryptRetrieverError.readFailed
		}
		defer { afc_file_read_data_free(ptr, dataLen) }
		return Data(bytes: ptr, count: dataLen)
	}

	private func _replace(_ target: URL, with data: Data) throws {
		let fm = FileManager.default
		let permissions = (try? fm.attributesOfItem(atPath: target.path)[.posixPermissions]) ?? NSNumber(value: 0o755)
		let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).decrypted")
		try? fm.removeItem(at: temp)
		try data.write(to: temp)
		try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: temp.path)
		_ = try fm.replaceItemAt(target, withItemAt: temp)
	}

	private enum _Transport {
		case lockdown(provider: OpaquePointer?, heartbeat: _Heartbeat)
		case rsd(adapter: OpaquePointer, handshake: OpaquePointer)

		func free() {
			if case .lockdown(let provider, let heartbeat) = self {
				heartbeat.stop()
				idevice_provider_free(provider)
			}
		}
	}

	private final class _Heartbeat {
		private let _lock = NSLock()
		private var _stopped = false

		init(client: OpaquePointer) {
			Thread { [self] in
				var interval: UInt64 = 15
				while !isStopped {
					var next: UInt64 = 0
					guard
						heartbeat_get_marco(client, interval, &next) == nil,
						heartbeat_send_polo(client) == nil
					else { break }
					interval = next + 5
				}
				heartbeat_client_free(client)
			}.start()
		}

		var isStopped: Bool {
			_lock.lock()
			defer { _lock.unlock() }
			return _stopped
		}

		func stop() {
			_lock.lock()
			_stopped = true
			_lock.unlock()
		}
	}

	private func _openTransport() throws -> _Transport {
		let heartbeat = HeartbeatManager.shared
		let pairingPath = HeartbeatManager.pairingFile()

		guard FileManager.default.fileExists(atPath: pairingPath) else {
			throw DecryptRetrieverError.tunnelFailed("Missing pairing file")
		}

		guard heartbeat.isRsd else {
			var pairingFile: OpaquePointer?
			guard idevice_pairing_file_read(pairingPath, &pairingFile) == nil, pairingFile != nil else {
				throw DecryptRetrieverError.tunnelFailed("Invalid pairing file")
			}
			return try _openLockdown(heartbeat: heartbeat, pairingFile: pairingFile)
		}

		do {
			try heartbeat.ensureRSDTunnel()
		} catch {
			let detail = (error as? IDeviceSwiftError)?.description ?? error.localizedDescription
			Logger.misc.error("[DecryptRetriever] RSD tunnel failed: \(detail, privacy: .public)")
			throw DecryptRetrieverError.tunnelFailed(detail)
		}
		guard let adapter = heartbeat.adapter, let handshake = heartbeat.handshake else {
			throw DecryptRetrieverError.tunnelFailed("RSD tunnel missing")
		}
		return .rsd(adapter: adapter, handshake: handshake)
	}

	private func _openLockdown(heartbeat: HeartbeatManager, pairingFile: OpaquePointer?) throws -> _Transport {
		let check = heartbeat.checkSocketConnection()
		guard check.isConnected else {
			idevice_pairing_file_free(pairingFile)
			let detail = check.error ?? "unknown"
			Logger.misc.error("[DecryptRetriever] lockdownd unreachable: \(detail, privacy: .public)")
			throw DecryptRetrieverError.tunnelFailed(detail)
		}

		var addr = sockaddr_in()
		memset(&addr, 0, MemoryLayout.size(ofValue: addr))
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = CFSwapInt16HostToBig(heartbeat.port)
		inet_pton(AF_INET, heartbeat.ipAddress, &addr.sin_addr)

		var provider: OpaquePointer?
		let providerErr = withUnsafePointer(to: &addr) {
			$0.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) {
				idevice_tcp_provider_new($0, pairingFile, "Feather-Decrypt", &provider)
			}
		}
		guard providerErr == nil, provider != nil else {
			let detail = IDeviceSwiftError(providerErr).description
			Logger.misc.error("[DecryptRetriever] provider failed: \(detail, privacy: .public)")
			throw DecryptRetrieverError.tunnelFailed(detail)
		}

		var heartbeatClient: OpaquePointer?
		let heartbeatErr = heartbeat_connect(provider, &heartbeatClient)
		guard heartbeatErr == nil, let heartbeatClient else {
			idevice_provider_free(provider)
			let detail = IDeviceSwiftError(heartbeatErr).description
			Logger.misc.error("[DecryptRetriever] heartbeat failed: \(detail, privacy: .public)")
			throw DecryptRetrieverError.tunnelFailed(detail)
		}
		return .lockdown(provider: provider, heartbeat: _Heartbeat(client: heartbeatClient))
	}

	private func _connectHouseArrest() throws -> (transport: _Transport, client: OpaquePointer?) {
		let transport = try _openTransport()

		var haClient: OpaquePointer?
		let err: UnsafeMutablePointer<IdeviceFfiError>?
		switch transport {
		case .lockdown(let provider, _):
			err = house_arrest_client_connect(provider, &haClient)
		case .rsd(let adapter, let handshake):
			err = house_arrest_client_connect_rsd(adapter, handshake, &haClient)
		}
		guard err == nil else {
			transport.free()
			throw DecryptRetrieverError.houseArrestFailed(IDeviceSwiftError(err).description)
		}
		return (transport, haClient)
	}
}

struct DecryptResult: Codable {
	let success: Bool
	let slices_decrypted: UInt32?
	let executable_path: String?
	let error: String?
	let files: [String]?
	let failures: [String: String]?
}

enum DecryptRetrieverError: Error, LocalizedError {
	case noConnection
	case tunnelFailed(String)
	case houseArrestFailed(String)
	case vendDocsFailed(String)
	case fileNotFound(String)
	case readFailed
	case uninstallFailed(String)

	var errorDescription: String? {
		switch self {
		case .noConnection:
			return .localized("No device connection available.")
		case .tunnelFailed(let detail):
			return .localized("Couldn't reach the device tunnel. Turn on LocalDevVPN and Wi-Fi (or Airplane mode), then try again. (%@)", arguments: detail)
		case .houseArrestFailed(let detail):
			return .localized("Failed to connect house_arrest: %@", arguments: detail)
		case .vendDocsFailed(let detail):
			return .localized("Failed to access helper Documents: %@", arguments: detail)
		case .fileNotFound(let name):
			return .localized("File not found in helper Documents: %@", arguments: name)
		case .readFailed:
			return .localized("Failed to read decrypted binary from helper.")
		case .uninstallFailed(let detail):
			return .localized("Failed to remove the decrypt helper: %@", arguments: detail)
		}
	}
}
