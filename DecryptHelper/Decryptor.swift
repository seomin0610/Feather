//
//  Decryptor.swift
//  DecryptHelper
//

import Foundation
import OSLog

struct DecryptResult {
	let decryptedBinaryURL: URL
	let slicesDecrypted: UInt32
	let files: [String]
	let failures: [String: String]
}

enum DecryptError: LocalizedError {
	case openFailed
	case mmapFailed
	case notEncrypted
	case mremapFailed(String)
	case noSlicesDecrypted
	case writeFailed(String)

	var errorDescription: String? {
		switch self {
		case .openFailed:
			return NSLocalizedString("Failed to open the embedded binary.", comment: "")
		case .mmapFailed:
			return NSLocalizedString("Failed to map the embedded binary.", comment: "")
		case .notEncrypted:
			return NSLocalizedString("The embedded binary is not FairPlay encrypted.", comment: "")
		case .mremapFailed(let msg):
			return String(
				format: NSLocalizedString("mremap_encrypted failed: %@", comment: ""),
				msg
			)
		case .noSlicesDecrypted:
			return NSLocalizedString("No encrypted slices were decrypted.", comment: "")
		case .writeFailed(let msg):
			return String(
				format: NSLocalizedString("Writing the decrypted binary failed: %@", comment: ""),
				msg
			)
		}
	}
}

enum Decryptor {
	private static let log = Logger(subsystem: "com.tetherless.decrypthelper", category: "Decryptor")

	static let outputFolder = "decrypted"

	static func run(embedded: EmbeddedAppInfo, log logCallback: (String) -> Void) throws -> DecryptResult {
		let docs = try FileManager.default.url(
			for: .documentDirectory,
			in: .userDomainMask,
			appropriateFor: nil,
			create: true
		)
		let output = docs.appendingPathComponent("decrypted_binary")
		let mirror = docs.appendingPathComponent(outputFolder, isDirectory: true)

		try? FileManager.default.removeItem(at: output)
		try? FileManager.default.removeItem(at: mirror)

		logCallback("Opening \(embedded.executablePath.lastPathComponent)")
		log.info("Starting decrypt: \(embedded.executablePath.path, privacy: .public)")

		var (rc, slices, errorMessage) = _decrypt(embedded.executablePath, to: output)
		if rc == 6 {
			try FileManager.default.copyItem(at: embedded.executablePath, to: output)
			logCallback("\(embedded.executablePath.lastPathComponent) is already decrypted")
			(rc, slices) = (0, 0)
		}
		guard rc == 0 else {
			logCallback("Decrypt failed: \(errorMessage) (rc=\(rc))")
			log.error("Decrypt failed rc=\(rc) msg=\(errorMessage, privacy: .public)")
			throw _error(rc: rc, message: errorMessage)
		}
		logCallback("Decrypted \(slices) slice(s)")

		let mainRelative = embedded.executablePath.lastPathComponent
		try _copyIntoMirror(output, mirror: mirror, relative: mainRelative)

		var files = [mainRelative]
		var failures: [String: String] = [:]
		var totalSlices = slices

		for relative in _machOFiles(in: embedded.appURL) where relative != mainRelative {
			let source = embedded.appURL.appendingPathComponent(relative)
			let target = mirror.appendingPathComponent(relative)
			try? FileManager.default.createDirectory(
				at: target.deletingLastPathComponent(),
				withIntermediateDirectories: true
			)

			let (rc, slices, errorMessage) = _decrypt(source, to: target)
			switch rc {
			case 0:
				files.append(relative)
				totalSlices += slices
				logCallback("Decrypted \(relative)")
			case 2, 6:
				try? FileManager.default.removeItem(at: target)
			default:
				try? FileManager.default.removeItem(at: target)
				failures[relative] = errorMessage.isEmpty ? "rc=\(rc)" : errorMessage
				logCallback("Failed \(relative): \(errorMessage) (rc=\(rc))")
				log.error("Nested decrypt failed \(relative, privacy: .public) rc=\(rc) msg=\(errorMessage, privacy: .public)")
			}
		}

		log.info("Decrypt done: \(files.count) file(s), \(totalSlices) slice(s), \(failures.count) failure(s)")
		return DecryptResult(
			decryptedBinaryURL: output,
			slicesDecrypted: totalSlices,
			files: files,
			failures: failures
		)
	}

	private static func _decrypt(_ input: URL, to output: URL) -> (rc: Int32, slices: UInt32, message: String) {
		var errorBuffer = [CChar](repeating: 0, count: 512)
		var slices: UInt32 = 0
		let rc = input.path.withCString { inPath in
			output.path.withCString { outPath in
				fp_decrypt_run(inPath, outPath, &errorBuffer, errorBuffer.count, &slices)
			}
		}
		return (rc, slices, String(cString: errorBuffer))
	}

	private static func _copyIntoMirror(_ file: URL, mirror: URL, relative: String) throws {
		let target = mirror.appendingPathComponent(relative)
		try FileManager.default.createDirectory(
			at: target.deletingLastPathComponent(),
			withIntermediateDirectories: true
		)
		try? FileManager.default.removeItem(at: target)
		try FileManager.default.copyItem(at: file, to: target)
	}

	private static func _machOFiles(in appURL: URL) -> [String] {
		let magics: Set<UInt32> = [0xFEEDFACF, 0xCFFAEDFE, 0xFEEDFACE, 0xCEFAEDFE, 0xCAFEBABE, 0xBEBAFECA, 0xCAFEBABF, 0xBFBAFECA]
		guard let enumerator = FileManager.default.enumerator(
			at: appURL,
			includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
			options: []
		) else { return [] }

		let basePath = appURL.standardizedFileURL.path
		var result: [String] = []
		for case let url as URL in enumerator {
			guard
				let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
				values.isRegularFile == true, values.isSymbolicLink != true,
				let handle = try? FileHandle(forReadingFrom: url)
			else { continue }
			let head = (try? handle.read(upToCount: 4)) ?? Data()
			try? handle.close()
			guard head.count == 4 else { continue }
			let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
			guard magics.contains(magic) else { continue }

			let path = url.standardizedFileURL.path
			guard path.hasPrefix(basePath + "/") else { continue }
			result.append(String(path.dropFirst(basePath.count + 1)))
		}
		return result.sorted()
	}

	private static func _error(rc: Int32, message: String) -> DecryptError {
		switch rc {
		case 2:      return .openFailed
		case 3, 4:   return .mmapFailed
		case 5:      return .mremapFailed(message)
		case 6:      return .noSlicesDecrypted
		case 7, 8:   return .writeFailed(message)
		default:     return .mremapFailed(message.isEmpty ? "rc=\(rc)" : message)
		}
	}
}
