//
//  DocumentExporter.swift
//  DecryptHelper
//

import Foundation
import UIKit
import OSLog

enum DocumentExporter {
	private static let log = Logger(subsystem: "com.tetherless.decrypthelper", category: "Exporter")

	struct ResultPayload {
		let success: Bool
		let slicesDecrypted: Int
		let executablePath: String
		let error: String?
		var files: [String] = []
		var failures: [String: String] = [:]
	}

	static func writeResult(_ payload: ResultPayload) throws {
		let docs = try FileManager.default.url(
			for: .documentDirectory,
			in: .userDomainMask,
			appropriateFor: nil,
			create: true
		)
		let url = docs.appendingPathComponent("decrypt_result.json")

		var dict: [String: Any] = [
			"success": payload.success,
			"slices_decrypted": payload.slicesDecrypted,
			"executable_path": payload.executablePath
		]
		dict["error"] = payload.error ?? NSNull()
		dict["files"] = payload.files
		dict["failures"] = payload.failures

		let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted])
		try data.write(to: url, options: .atomic)
		log.info("Wrote result json: \(url.path, privacy: .public)")
	}

	@MainActor
	static func openCallback(success: Bool, bundleId: String) {
		let status = success ? "ok" : "fail"
		var components = URLComponents()
		components.scheme = "feather"
		components.host = "decrypt-complete"
		components.queryItems = [
			URLQueryItem(name: "status", value: status),
			URLQueryItem(name: "bundleId", value: bundleId)
		]
		guard let url = components.url else {
			log.error("Failed to construct callback URL")
			return
		}
		UIApplication.shared.open(url, options: [:]) { ok in
			if !ok {
				Logger(subsystem: "com.tetherless.decrypthelper", category: "Exporter")
					.error("UIApplication.open callback returned false")
			}
		}
	}
}
