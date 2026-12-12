//
//  CrashReporter.swift
//  Feather
//

import Foundation
import UIKit
import MachO
import OSLog

struct CrashReport: Identifiable, Equatable {
	let url: URL
	let date: Date
	let text: String

	var id: URL { url }

	var version: String? { _value(for: "Version") }

	var summary: String {
		if let exception = _value(for: "Exception") {
			guard let reason = _value(for: "Reason") else { return exception }
			return "\(exception): \(reason)"
		}

		if let fatal = text.split(separator: "\n").last(where: { $0.contains("Fatal error") }) {
			if let range = fatal.range(of: "] ") {
				return String(fatal[range.upperBound...])
			}
			return String(fatal)
		}

		return _value(for: "Signal") ?? .localized("Unknown")
	}

	private func _value(for key: String) -> String? {
		let prefix = key + ": "
		guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
			return nil
		}
		let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
		return value.isEmpty ? nil : value
	}
}

enum CrashReporter {
	static let repository = GitHubRepository(owner: "seomin0610", name: "Feather")

	private static let _directory = URL.applicationSupportDirectory.appendingPathComponent("CrashReports", isDirectory: true)
	private static let _pendingURL = _directory.appendingPathComponent("pending.log")
	private static let _keptReports = 10
	private static let _keptLogLines = 300
	private static let _maxIssueURLLength = 7000
	private static var _lastReport: CrashReport?
	private static var _previousExceptionHandler: NSUncaughtExceptionHandler?

	static func install() {
		try? FileManager.default.createDirectory(at: _directory, withIntermediateDirectories: true)
		_lastReport = _archivePendingReport()

		_previousExceptionHandler = NSGetUncaughtExceptionHandler()
		NSSetUncaughtExceptionHandler { exception in
			var text = "Exception: \(exception.name.rawValue)\n"
			if let reason = exception.reason {
				text += "Reason: \(reason)\n"
			}
			text += "\nBacktrace:\n" + exception.callStackSymbols.joined(separator: "\n") + "\n"
			FRCrashHandlerSetException(text)
			CrashReporter._previousExceptionHandler?(exception)
		}

		FRCrashHandlerInstall(_pendingURL.path, _header()) { fd in
			CrashReporter._appendRecentLogs(to: fd)
		}
	}

	static func takeLastReport() -> CrashReport? {
		defer { _lastReport = nil }
		return _lastReport
	}

	static func issueURL(for report: CrashReport) -> URL? {
		let title = "[Bug] Crash: " + report.summary.prefix(120)
		let parts = report.text.components(separatedBy: "Recent Logs:\n")
		var main = parts[0].components(separatedBy: "\n")
		var logs = parts.count > 1 ? parts[1].components(separatedBy: "\n") : []
		var truncated = false

		while true {
			var log = main.joined(separator: "\n")
			if !logs.isEmpty {
				log += "\nRecent Logs:\n" + logs.joined(separator: "\n")
			}

			let url = _issueURL(title: title, log: log, truncated: truncated)
			if let url, url.absoluteString.count <= _maxIssueURLLength {
				return url
			}

			if !logs.isEmpty {
				logs.removeFirst(min(10, logs.count))
			} else if main.count > 12 {
				main.removeLast(min(10, main.count - 12))
			} else {
				return url
			}
			truncated = true
		}
	}

	#if DEBUG
	enum TestCrash {
		case swift
		case exception
		case badAccess
	}

	static func crash(_ kind: TestCrash) {
		switch kind {
		case .swift:
			fatalError("Test crash triggered from Settings")
		case .exception:
			NSException(name: .internalInconsistencyException, reason: "Test crash triggered from Settings", userInfo: nil).raise()
		case .badAccess:
			UnsafeMutablePointer<Int>(bitPattern: 0x8)!.pointee = 1
		}
	}
	#endif

	private static func _issueURL(title: String, log: String, truncated: Bool) -> URL? {
		var body = """
		Feather crashed and showed this report on the next launch.

		**What were you doing when it crashed?**


		**Crash Log**
		```
		\(log.trimmingCharacters(in: .whitespacesAndNewlines))
		```
		"""
		if truncated {
			body += "\n\n_The log was too long for the link and was cut short. Please attach the saved crash log file._"
		}

		let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
		func encode(_ value: String) -> String {
			value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
		}

		return URL(string: "\(repository.webURL.absoluteString)/issues/new?template=bug.yml&title=\(encode(title))&text=\(encode(body))")
	}

	private static func _archivePendingReport() -> CrashReport? {
		let fileManager = FileManager.default
		guard let data = fileManager.contents(atPath: _pendingURL.path) else {
			return nil
		}
		defer { try? fileManager.removeItem(at: _pendingURL) }
		guard !data.isEmpty else { return nil }

		var text = String(decoding: data, as: UTF8.self)
		var date = (try? fileManager.attributesOfItem(atPath: _pendingURL.path)[.modificationDate] as? Date) ?? Date()

		if let range = text.range(of: #"(?m)^Time: \d+$"#, options: .regularExpression) {
			let seconds = text[range].dropFirst("Time: ".count)
			if let seconds = TimeInterval(seconds) {
				date = Date(timeIntervalSince1970: seconds)
				let formatter = ISO8601DateFormatter()
				formatter.timeZone = .current
				text.replaceSubrange(range, with: "Time: " + formatter.string(from: date))
			}
		}

		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.dateFormat = "yyyy-MM-dd-HHmmss"
		let url = _directory.appendingPathComponent("Feather-Crash-\(formatter.string(from: date)).log")

		do {
			try Data(text.utf8).write(to: url, options: .atomic)
		} catch {
			return nil
		}

		_pruneReports()
		return CrashReport(url: url, date: date, text: text)
	}

	private static func _pruneReports() {
		let fileManager = FileManager.default
		guard let files = try? fileManager.contentsOfDirectory(atPath: _directory.path) else { return }

		let reports = files
			.filter { $0.hasPrefix("Feather-Crash-") }
			.sorted(by: >)

		for name in reports.dropFirst(_keptReports) {
			try? fileManager.removeItem(at: _directory.appendingPathComponent(name))
		}
	}

	private static func _header() -> String {
		var system = utsname()
		uname(&system)
		let machine = withUnsafeBytes(of: &system.machine) { buffer in
			String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
		}
		let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""

		return """
		Feather Crash Report
		Version: \(Bundle.main.version) (\(build))
		OS: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
		Device: \(machine)
		\(_binaryImage())

		"""
	}

	private static func _binaryImage() -> String {
		guard let header = _dyld_get_image_header(0) else {
			return "Binary: unknown"
		}

		var uuid = "unknown"
		var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
		for _ in 0..<header.pointee.ncmds {
			let load = command.load(as: load_command.self)
			if load.cmd == UInt32(LC_UUID) {
				uuid = UUID(uuid: command.load(as: uuid_command.self).uuid).uuidString
				break
			}
			command = command.advanced(by: Int(load.cmdsize))
		}

		return "Binary: \(Bundle.main.exec) \(uuid) at 0x\(String(UInt(bitPattern: header), radix: 16))"
	}

	private static func _appendRecentLogs(to fd: Int32) {
		guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return }

		let subsystems = [Bundle.main.bundleIdentifier ?? "", "zsign"]
		let withFatal = NSPredicate(format: "subsystem IN %@ OR composedMessage CONTAINS %@", subsystems, "Fatal error")
		let ownOnly = NSPredicate(format: "subsystem IN %@", subsystems)
		guard
			let entries = (try? store.getEntries(matching: withFatal)) ?? (try? store.getEntries(matching: ownOnly))
		else {
			return
		}

		let formatter = ISO8601DateFormatter()
		formatter.formatOptions.insert(.withFractionalSeconds)

		var lines: [String] = []
		for case let entry as OSLogEntryLog in entries {
			lines.append("\(formatter.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)")
			if lines.count > _keptLogLines {
				lines.removeFirst()
			}
		}
		guard !lines.isEmpty else { return }

		let text = "Recent Logs:\n" + lines.joined(separator: "\n") + "\n"
		text.withCString { pointer in
			_ = write(fd, pointer, strlen(pointer))
		}
	}
}
