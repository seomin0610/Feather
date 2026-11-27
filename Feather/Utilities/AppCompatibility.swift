//
//  AppCompatibility.swift
//  Feather
//

import Foundation
import UIKit

enum AppCompatibility {
	enum Issue: Equatable {
		case certificateExpired(String)
		case certificateRevoked(String)
		case lowStorage(neededMB: Int, freeMB: Int)
		case deviceNotInProfile(String)
		case encrypted
		case needsNewerIOS(String)

		var isBlocking: Bool {
			switch self {
			case .certificateExpired, .certificateRevoked, .lowStorage: true
			default: false
			}
		}

		var message: String {
			switch self {
			case .certificateExpired(let name):
				return .localized("%@ has expired. Pick or import another certificate.", arguments: name)
			case .certificateRevoked(let name):
				return .localized("Apple revoked %@, so apps signed with it won't open. Pick or import another certificate.", arguments: name)
			case .lowStorage(let needed, let free):
				return .localized("Signing needs about %@ MB of free space, but only %@ MB is free. Free up some space first.", arguments: String(needed), String(free))
			case .deviceNotInProfile(let name):
				return .localized("This device isn't in %@'s provisioning profile, so iOS will refuse to install the app. Add this device's UDID to the profile, or pick another certificate.", arguments: name)
			case .encrypted:
				return .localized("This app is still encrypted by the App Store, so it won't open after signing. Use a decrypted IPA instead.")
			case .needsNewerIOS(let minimum):
				return .localized("This app needs iOS %@ or later, but this device is on iOS %@, so it may not open.", arguments: minimum, UIDevice.current.systemVersion)
			}
		}
	}

	static func issues(for app: AppInfoPresentable, certificate: CertificatePair?, options: Options) -> [Issue] {
		var result: [Issue] = []

		if options.signingOption == .default, let certificate {
			let name = certificate.nickname ?? .localized("This certificate")
			if certificate.revoked {
				result.append(.certificateRevoked(name))
			} else if let expiration = certificate.expiration, expiration <= Date() {
				result.append(.certificateExpired(name))
			}
			if
				let profile = Storage.shared.getProvisionFileDecoded(for: certificate),
				deviceIsListed(in: profile) == false
			{
				result.append(.deviceNotInProfile(name))
			}
		}

		let bundle = Storage.shared.getAppDirectory(for: app)

		if let bundle {
			let appMB = Double(AppInspector.size(of: bundle)) / 1_048_576
			let neededMB = Int(appMB * 2.2) + 50
			let home = URL(fileURLWithPath: NSHomeDirectory())
			if let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
				let freeMB = Int(free / 1_048_576)
				if freeMB < neededMB {
					result.append(.lowStorage(neededMB: neededMB, freeMB: freeMB))
				}
			}
		}

		if let bundle, let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any] {
			if
				let executable = info["CFBundleExecutable"] as? String,
				LCMachOIsEncrypted(bundle.appendingPathComponent(executable).path)
			{
				result.append(.encrypted)
			}

			let minimum = options.minimumAppRequirement == .default
				? info["MinimumOSVersion"] as? String
				: options.minimumAppRequirement.rawValue
			if let minimum, isVersion(minimum, newerThan: UIDevice.current.systemVersion) {
				result.append(.needsNewerIOS(minimum))
			}
		}

		return result
	}

	static func deviceIsListed(in profile: Certificate) -> Bool? {
		if profile.ProvisionsAllDevices == true { return nil }
		guard
			let devices = profile.ProvisionedDevices,
			!devices.isEmpty,
			let udid = deviceUDID()
		else {
			return nil
		}
		let normalized = udid.uppercased()
		return devices.contains { $0.uppercased() == normalized }
	}

	static func deviceUDID() -> String? {
		let url = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
		if
			let data = try? Data(contentsOf: url),
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let udid = plist["UDID"] as? String,
			!udid.isEmpty
		{
			return udid
		}
		if let udid = MobileGestalt().getStringForName("UniqueDeviceID"), !udid.isEmpty {
			return udid
		}
		return nil
	}

	static func isVersion(_ version: String, newerThan other: String) -> Bool {
		let lhs = version.split(separator: ".").map { Int($0) ?? 0 }
		let rhs = other.split(separator: ".").map { Int($0) ?? 0 }
		for index in 0..<max(lhs.count, rhs.count) {
			let a = index < lhs.count ? lhs[index] : 0
			let b = index < rhs.count ? rhs[index] : 0
			if a != b { return a > b }
		}
		return false
	}
}
