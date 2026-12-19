//
//  AppStoreSinfInjector.swift
//  Feather
//

import Foundation
import Zip
import OSLog

enum AppStoreSinfInjector {

	static func combine(ipaURL: URL, sinfs: [Data], iTunesMetadata: Data?) throws -> URL {
		let fileManager = FileManager.default
		let uuid = UUID().uuidString
		let workDir = fileManager.temporaryDirectory
			.appendingPathComponent("FeatherSinfInject_\(uuid)", isDirectory: true)

		defer {
			try? fileManager.removeItem(at: workDir)
		}

		try fileManager.createDirectoryIfNeeded(at: workDir)

		Zip.addCustomFileExtension("ipa")
		try Zip.unzipFile(ipaURL, destination: workDir, overwrite: true, password: nil)

		let payloadDir = workDir.appendingPathComponent("Payload")
		guard let appDir = _appBundle(in: payloadDir) else {
			throw SinfInjectorError.appBundleNotFound
		}

		if !sinfs.isEmpty {
			try _writeSinfs(sinfs, appDir: appDir)
		} else {
			Logger.misc.info("[SinfInjector] ticket carried no sinfs; leaving SC_Info untouched")
		}

		var zipPaths = [payloadDir]
		if let iTunesMetadata {
			let metadataURL = workDir.appendingPathComponent("iTunesMetadata.plist")
			try iTunesMetadata.write(to: metadataURL)
			zipPaths.append(metadataURL)
		}

		let zipOutput = workDir.appendingPathComponent("output.zip")
		try Zip.zipFiles(
			paths: zipPaths,
			zipFilePath: zipOutput,
			password: nil,
			compression: .DefaultCompression,
			progress: nil
		)

		let resultDir = fileManager.temporaryDirectory
			.appendingPathComponent("FeatherSinfResult_\(uuid)", isDirectory: true)
		try fileManager.createDirectoryIfNeeded(at: resultDir)
		let resultIPA = resultDir.appendingPathComponent(ipaURL.lastPathComponent)
		try fileManager.moveItem(at: zipOutput, to: resultIPA)

		Logger.misc.info("[SinfInjector] Finished IPA: \(resultIPA.path)")
		return resultIPA
	}

	static func writeSinfs(_ sinfs: [Data], appDir: URL) throws {
		try _writeSinfs(sinfs, appDir: appDir)
	}

	static func replicateSinfs(appDir: URL, besides binaries: [String] = [], overwrite: Bool = false) throws {
		let fileManager = FileManager.default
		guard
			let data = try? Data(contentsOf: appDir.appendingPathComponent("SC_Info/Manifest.plist")),
			let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let source = (manifest["SinfPaths"] as? [String])?.first,
			!source.contains(".."),
			let sinf = try? Data(contentsOf: appDir.appendingPathComponent(source))
		else { return }

		let replicas = manifest["SinfReplicationPaths"] as? [String] ?? []
		let besides = binaries.map {
			let binary = $0 as NSString
			return (binary.deletingLastPathComponent as NSString).appendingPathComponent("SC_Info/\(binary.lastPathComponent).sinf")
		}

		for path in replicas + besides.filter({ !replicas.contains($0) }) where path != source {
			guard !path.contains("..") else { throw SinfInjectorError.sinfWriteFailed(path) }
			let destination = appDir.appendingPathComponent(path)
			guard fileManager.fileExists(atPath: destination.deletingLastPathComponent().deletingLastPathComponent().path) else { continue }
			if !overwrite, fileManager.fileExists(atPath: destination.path) { continue }
			try fileManager.createDirectoryIfNeeded(at: destination.deletingLastPathComponent())
			try sinf.write(to: destination)
			Logger.misc.info("[SinfInjector] Replicated sinf to \(path, privacy: .public)")
		}
	}

	private static func _appBundle(in payloadDir: URL) -> URL? {
		let contents = (try? FileManager.default.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: nil)) ?? []
		return contents.first { $0.pathExtension == "app" }
	}

	private static func _writeSinfs(_ sinfs: [Data], appDir: URL) throws {
		let fileManager = FileManager.default
		let manifestURL = appDir.appendingPathComponent("SC_Info/Manifest.plist")

		if
			let data = try? Data(contentsOf: manifestURL),
			let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let paths = manifest["SinfPaths"] as? [String],
			!paths.isEmpty
		{
			if paths.count != sinfs.count {
				Logger.misc.warning("[SinfInjector] manifest lists \(paths.count) sinf paths, ticket has \(sinfs.count)")
			}
			for (path, sinf) in zip(paths, sinfs) {
				guard !path.contains("..") else { throw SinfInjectorError.sinfWriteFailed(path) }
				let destination = appDir.appendingPathComponent(path)
				try fileManager.createDirectoryIfNeeded(at: destination.deletingLastPathComponent())
				try sinf.write(to: destination)
				Logger.misc.info("[SinfInjector] Wrote \(path, privacy: .public) (\(sinf.count) bytes)")
			}
			try replicateSinfs(appDir: appDir, overwrite: true)
			return
		}

		guard
			let infoData = try? Data(contentsOf: appDir.appendingPathComponent("Info.plist")),
			let info = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
			let executable = info["CFBundleExecutable"] as? String,
			!executable.isEmpty, !executable.contains("/")
		else {
			throw SinfInjectorError.sinfWriteFailed("SC_Info")
		}

		let scInfo = appDir.appendingPathComponent("SC_Info", isDirectory: true)
		try fileManager.createDirectoryIfNeeded(at: scInfo)
		let destination = scInfo.appendingPathComponent("\(executable).sinf")
		try sinfs[0].write(to: destination)
		Logger.misc.info("[SinfInjector] Wrote SC_Info/\(executable, privacy: .public).sinf (\(sinfs[0].count) bytes)")
	}
}

enum SinfInjectorError: Error, LocalizedError {
	case appBundleNotFound
	case sinfWriteFailed(String)

	var errorDescription: String? {
		switch self {
		case .appBundleNotFound:
			return .localized("Could not find app bundle inside IPA.")
		case .sinfWriteFailed(let name):
			return .localized("Failed to write sinf file: %@", arguments: name)
		}
	}
}
