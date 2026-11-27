//
//  DecryptPayloadInjector.swift
//  Feather
//

import Foundation
import Zip
import OSLog

enum DecryptPayloadInjector {

	static func combine(
		templateBytes: Data,
		targetIPABytes: Data,
		inflate: Bool = true,
		mainAppRestoreImage: Data? = nil,
		compress: Bool = true
	) throws -> Data {
		let fileManager = FileManager.default
		let uuid = UUID().uuidString
		let workDir = fileManager.temporaryDirectory
			.appendingPathComponent("FeatherDecryptPayload_\(uuid)", isDirectory: true)

		defer {
			try? fileManager.removeItem(at: workDir)
		}

		try fileManager.createDirectoryIfNeeded(at: workDir)

		let templateIPA = workDir.appendingPathComponent("template.ipa")
		let targetIPA = workDir.appendingPathComponent("target.ipa")
		try templateBytes.write(to: templateIPA)
		try targetIPABytes.write(to: targetIPA)

		let templateDir = workDir.appendingPathComponent("template")
		try fileManager.createDirectoryIfNeeded(at: templateDir)
		Zip.addCustomFileExtension("ipa")
		try Zip.unzipFile(templateIPA, destination: templateDir, overwrite: true, password: nil)

		let templatePayload = templateDir.appendingPathComponent("Payload")
		guard let templateApp = fileManager.getPath(in: templatePayload, for: "app") else {
			throw DecryptPayloadInjectorError.templateAppNotFound
		}

		let targetDir = workDir.appendingPathComponent("target")
		try fileManager.createDirectoryIfNeeded(at: targetDir)
		try Zip.unzipFile(targetIPA, destination: targetDir, overwrite: true, password: nil)

		let targetPayload = targetDir.appendingPathComponent("Payload")
		guard let targetApp = fileManager.getPath(in: targetPayload, for: "app") else {
			throw DecryptPayloadInjectorError.targetAppNotFound
		}

		let embeddedRoot = templateApp.appendingPathComponent("EmbeddedPayload", isDirectory: true)
		try fileManager.createDirectoryIfNeeded(at: embeddedRoot)

		let embeddedApp = embeddedRoot.appendingPathComponent(targetApp.lastPathComponent, isDirectory: true)
		try fileManager.removeFileIfNeeded(at: embeddedApp)
		try fileManager.copyItem(at: targetApp, to: embeddedApp)
		Logger.misc.info("[DecryptPayloadInjector] Embedded target app at: \(embeddedApp.path)")

		if let restoreData = mainAppRestoreImage {
			let restorePath = templateApp.appendingPathComponent("_mainAppRestore.bin")
			try restoreData.write(to: restorePath)
			Logger.misc.info("[DecryptPayloadInjector] Embedded main app restore image (\(restoreData.count) bytes)")
		}

		let outputZip = workDir.appendingPathComponent("combined.zip")
		let compression: ZipCompression = compress ? .DefaultCompression : .NoCompression
		try Zip.zipFiles(
			paths: [templatePayload],
			zipFilePath: outputZip,
			password: nil,
			compression: compression,
			progress: nil
		)

		let outputData = try Data(contentsOf: outputZip)
		Logger.misc.info("[DecryptPayloadInjector] Combined IPA: \(outputData.count) bytes")
		return outputData
	}
}

enum DecryptPayloadInjectorError: Error, LocalizedError {
	case templateAppNotFound
	case targetAppNotFound

	var errorDescription: String? {
		switch self {
		case .templateAppNotFound:
			return .localized("DecryptHelper template app not found in IPA.")
		case .targetAppNotFound:
			return .localized("Target app not found in IPA.")
		}
	}
}
