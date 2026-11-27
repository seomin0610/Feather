//
//  SAPMachineManager.swift
//  Feather
//

import Foundation
import OSLog

final class SAPMachineManager {
	static let shared = SAPMachineManager()

	enum MachineError: LocalizedError {
		case assetsMissing

		var errorDescription: String? {
			switch self {
			case .assetsMissing:
				return .localized("SAP assets have not been downloaded yet.")
			}
		}
	}

	private let _lock = NSLock()
	private var _machine: SAPGuestMachine?

	private init() {}

	func machine() throws -> SAPGuestMachine {
		_lock.lock()
		defer { _lock.unlock() }

		if let machine = _machine { return machine }

		guard SAPAssetDownloader.hasCachedAssets() else {
			throw MachineError.assetsMissing
		}
		let assets = try SAPAssetDownloader().loadCachedAssets()

		let start = Date()
		do {
			let machine = try SAPGuestMachine(
				coreFP: assets.coreFPData,
				commerceCore: assets.commerceCoreData,
				commerceKit: assets.commerceKitData,
				icxs: assets.icxsData
			)
			Logger.sapMachine.info("SAP machine ready in \(Date().timeIntervalSince(start), format: .fixed(precision: 2))s")
			_machine = machine
			return machine
		} catch {
			Logger.sapMachine.error("SAP machine failed to initialize: \(String(describing: error))")
			throw error
		}
	}

	func checkReadiness() async -> Result<Void, Error> {
		await Task.detached(priority: .userInitiated) {
			Result { _ = try self.machine() }
		}.value
	}

	func reset() {
		_lock.lock()
		_machine = nil
		_lock.unlock()
	}
}
