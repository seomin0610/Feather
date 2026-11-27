//
//  EmbeddedAppInfo.swift
//  DecryptHelper
//

import Foundation
import UIKit

struct EmbeddedAppInfo {
	let name: String
	let version: String?
	let bundleIdentifier: String?
	let appURL: URL
	let executablePath: URL
	let icon: UIImage?

	static func read() -> EmbeddedAppInfo? {
		let payloadURL = Bundle.main.bundleURL.appendingPathComponent("EmbeddedPayload", isDirectory: true)
		let fm = FileManager.default

		guard let entries = try? fm.contentsOfDirectory(
			at: payloadURL,
			includingPropertiesForKeys: nil,
			options: [.skipsHiddenFiles]
		) else { return nil }

		guard let appURL = entries.first(where: { $0.pathExtension == "app" }) else { return nil }

		let infoURL = appURL.appendingPathComponent("Info.plist")
		guard
			let data = try? Data(contentsOf: infoURL),
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
		else { return nil }

		let executableName = (plist["CFBundleExecutable"] as? String) ?? appURL.deletingPathExtension().lastPathComponent
		let executablePath = appURL.appendingPathComponent(executableName)

		let name = (plist["CFBundleDisplayName"] as? String)
			?? (plist["CFBundleName"] as? String)
			?? appURL.deletingPathExtension().lastPathComponent

		let version = plist["CFBundleShortVersionString"] as? String
		let bundleIdentifier = plist["CFBundleIdentifier"] as? String
		let icon = loadIcon(appURL: appURL, info: plist)

		return EmbeddedAppInfo(
			name: name,
			version: version,
			bundleIdentifier: bundleIdentifier,
			appURL: appURL,
			executablePath: executablePath,
			icon: icon
		)
	}

	private static func loadIcon(appURL: URL, info: [String: Any]) -> UIImage? {
		let iconFiles = primaryIconFiles(from: info)
		let fm = FileManager.default

		let candidates: [String] = {
			if let largest = iconFiles.last {
				return [
					"\(largest)@3x.png",
					"\(largest)@2x.png",
					"\(largest).png"
				]
			}
			return [
				"AppIcon60x60@3x.png",
				"AppIcon60x60@2x.png",
				"AppIcon76x76@2x~ipad.png"
			]
		}()

		for candidate in candidates {
			let url = appURL.appendingPathComponent(candidate)
			if fm.fileExists(atPath: url.path), let image = UIImage(contentsOfFile: url.path) {
				return image
			}
		}

		if let entries = try? fm.contentsOfDirectory(atPath: appURL.path) {
			let iconish = entries.filter { $0.lowercased().contains("appicon") && $0.hasSuffix(".png") }
			for name in iconish.sorted(by: >) {
				let url = appURL.appendingPathComponent(name)
				if let image = UIImage(contentsOfFile: url.path) {
					return image
				}
			}
		}

		return nil
	}

	private static func primaryIconFiles(from info: [String: Any]) -> [String] {
		if
			let icons = info["CFBundleIcons"] as? [String: Any],
			let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
			let files = primary["CFBundleIconFiles"] as? [String]
		{
			return files
		}
		if
			let icons = info["CFBundleIcons~ipad"] as? [String: Any],
			let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
			let files = primary["CFBundleIconFiles"] as? [String]
		{
			return files
		}
		if let files = info["CFBundleIconFiles"] as? [String] {
			return files
		}
		return []
	}
}
