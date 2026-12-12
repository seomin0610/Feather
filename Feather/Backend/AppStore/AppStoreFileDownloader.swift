//
//  AppStoreFileDownloader.swift
//  Feather
//

import Foundation
import CryptoKit
import OSLog

final class AppStoreFileDownloader {
	private static let _chunkSize: Int64 = 16 << 20
	private static let _maxWorkers = 6
	private static let _maxAttempts = 6
	private static let _partialMaxAge: TimeInterval = 7 * 86400

	private let _session: URLSession

	init(session: URLSession) {
		_session = session
	}

	static var partialsDirectory: URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("AppStoreDownloads", isDirectory: true)
	}

	func download(
		from url: URL,
		to destination: URL,
		resumeKey: String?,
		md5: String?,
		onProgress: ((Int64, Int64) -> Void)?
	) async throws {
		Self._removeStalePartials()

		let probe = try await _probe(url)
		if probe.acceptsRanges, let total = probe.total, total > 0 {
			try await _downloadChunked(url, total: total, destination: destination, resumeKey: resumeKey, onProgress: onProgress)
		} else {
			Logger.misc.info("[FileDownloader] server ignored the range probe; downloading in one stream")
			try await _downloadWhole(url, destination: destination, onProgress: onProgress)
		}

		if let md5 = md5?.lowercased(), !md5.isEmpty {
			let actual = try await Task.detached(priority: .userInitiated) { try Self._md5(of: destination) }.value
			guard actual == md5 else {
				Logger.misc.error("[FileDownloader] md5 mismatch: expected \(md5, privacy: .public), got \(actual, privacy: .public)")
				try? FileManager.default.removeItem(at: destination)
				throw AppStoreDownloadError.downloadFailed(.localized("The downloaded file was damaged and has been deleted. Try again."))
			}
			Logger.misc.info("[FileDownloader] md5 verified")
		}
	}

	private func _request(_ url: URL, range: String? = nil) -> URLRequest {
		var request = URLRequest(url: url)
		request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
		if let range {
			request.setValue(range, forHTTPHeaderField: "Range")
		}
		return request
	}

	private func _probe(_ url: URL) async throws -> (total: Int64?, acceptsRanges: Bool) {
		let request = _request(url, range: "bytes=0-0")
		return try await _withRetry {
			let (bytes, response) = try await self._session.bytes(for: request)
			bytes.task.cancel()
			guard let http = response as? HTTPURLResponse else {
				throw URLError(.badServerResponse)
			}
			switch http.statusCode {
			case 206:
				let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
				let total = range.split(separator: "/").last.flatMap { Int64($0) }
				return (total, total != nil)
			case 200..<300:
				return (http.expectedContentLength > 0 ? http.expectedContentLength : nil, false)
			default:
				throw _HTTPStatusError(code: http.statusCode)
			}
		}
	}

	private func _downloadWhole(
		_ url: URL,
		destination: URL,
		onProgress: ((Int64, Int64) -> Void)?
	) async throws {
		let request = _request(url)
		try await _withRetry {
			let delegate = _TaskProgressDelegate { received, expected in
				onProgress?(received, expected)
			}
			let (temporaryURL, response) = try await self._session.download(for: request, delegate: delegate)
			guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
				try? FileManager.default.removeItem(at: temporaryURL)
				throw _HTTPStatusError(code: (response as? HTTPURLResponse)?.statusCode ?? -1)
			}
			try? FileManager.default.removeItem(at: destination)
			try FileManager.default.moveItem(at: temporaryURL, to: destination)
		}
	}

	private func _downloadChunked(
		_ url: URL,
		total: Int64,
		destination: URL,
		resumeKey: String?,
		onProgress: ((Int64, Int64) -> Void)?
	) async throws {
		let chunkSize = Self._chunkSize
		let chunkCount = Int((total + chunkSize - 1) / chunkSize)
		let directory = Self.partialsDirectory
			.appendingPathComponent(resumeKey ?? "once-\(UUID().uuidString)", isDirectory: true)
		let partial = try _PartialDownload(directory: directory, total: total, chunkSize: chunkSize)

		do {
			let done = await partial.completedChunks
			let pending = (0..<chunkCount).filter { !done.contains($0) }
			let completedBytes = done.reduce(Int64(0)) { $0 + Self._length(of: $1, total: total) }
			if !done.isEmpty {
				Logger.misc.info("[FileDownloader] resuming with \(done.count)/\(chunkCount) chunks already on disk")
			}

			let counter = _ProgressCounter(total: total, completed: completedBytes, onProgress: onProgress)
			counter.report()

			try await withThrowingTaskGroup(of: Void.self) { group in
				var queue = pending.makeIterator()
				for _ in 0..<min(Self._maxWorkers, pending.count) {
					guard let index = queue.next() else { break }
					group.addTask {
						try await self._downloadChunk(index, from: url, total: total, into: partial, counter: counter)
					}
				}
				while try await group.next() != nil {
					guard let index = queue.next() else { continue }
					group.addTask {
						try await self._downloadChunk(index, from: url, total: total, into: partial, counter: counter)
					}
				}
			}

			try await partial.finish(movingTo: destination)
		} catch {
			if resumeKey == nil {
				await partial.discard()
			} else {
				await partial.close()
			}
			throw error
		}
	}

	private func _downloadChunk(
		_ index: Int,
		from url: URL,
		total: Int64,
		into partial: _PartialDownload,
		counter: _ProgressCounter
	) async throws {
		let start = Int64(index) * Self._chunkSize
		let length = Self._length(of: index, total: total)
		let request = _request(url, range: "bytes=\(start)-\(start + length - 1)")

		let data = try await _withRetry {
			counter.update(index, received: 0)
			let delegate = _TaskProgressDelegate { received, _ in
				counter.update(index, received: received)
			}
			let (data, response) = try await self._session.data(for: request, delegate: delegate)
			guard let http = response as? HTTPURLResponse else {
				throw URLError(.badServerResponse)
			}
			guard http.statusCode == 206 else {
				throw _HTTPStatusError(code: http.statusCode)
			}
			guard Int64(data.count) == length else {
				throw URLError(.networkConnectionLost)
			}
			return data
		}

		try await partial.write(data, at: start, chunk: index)
		counter.complete(index, bytes: length)
	}

	private func _withRetry<T>(_ operation: () async throws -> T) async throws -> T {
		var attempt = 1
		while true {
			do {
				return try await operation()
			} catch {
				guard attempt < Self._maxAttempts, Self._isRetryable(error), !Task.isCancelled else {
					throw Self._mapped(error)
				}
				let delay = UInt64(1 << (attempt - 1))
				Logger.misc.info("[FileDownloader] attempt \(attempt) failed (\(error.localizedDescription, privacy: .public)); retrying in \(delay)s")
				try await Task.sleep(nanoseconds: delay * 1_000_000_000)
				attempt += 1
			}
		}
	}

	private static func _isRetryable(_ error: Error) -> Bool {
		switch error {
		case let status as _HTTPStatusError:
			return status.code == 408 || status.code == 429 || status.code >= 500
		case let urlError as URLError:
			return ![.cancelled, .badURL, .unsupportedURL, .fileDoesNotExist, .noPermissionsToReadFile].contains(urlError.code)
		default:
			return false
		}
	}

	private static func _mapped(_ error: Error) -> Error {
		if let status = error as? _HTTPStatusError {
			return AppStoreDownloadError.downloadFailed(.localized("HTTP %@", arguments: "\(status.code)"))
		}
		return error
	}

	private static func _length(of index: Int, total: Int64) -> Int64 {
		let start = Int64(index) * _chunkSize
		return min(_chunkSize, total - start)
	}

	private static func _md5(of url: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: url)
		defer { try? handle.close() }
		var hasher = Insecure.MD5()
		while true {
			let more: Bool = try autoreleasepool {
				guard let data = try handle.read(upToCount: 8 << 20), !data.isEmpty else { return false }
				hasher.update(data: data)
				return true
			}
			if !more { break }
		}
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	private static func _removeStalePartials() {
		let fileManager = FileManager.default
		let keys: [URLResourceKey] = [.contentModificationDateKey]
		guard let entries = try? fileManager.contentsOfDirectory(
			at: partialsDirectory,
			includingPropertiesForKeys: keys
		) else { return }
		let cutoff = Date().addingTimeInterval(-_partialMaxAge)
		for entry in entries {
			let modified = (try? entry.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
			if modified < cutoff {
				try? fileManager.removeItem(at: entry)
			}
		}
	}
}

private struct _HTTPStatusError: Error {
	let code: Int
}

private actor _PartialDownload {
	private struct _State: Codable {
		let total: Int64
		let chunkSize: Int64
		var completed: Set<Int>
	}

	private let _directory: URL
	private let _dataURL: URL
	private let _stateURL: URL
	private var _handle: FileHandle?
	private var _state: _State

	var completedChunks: Set<Int> { _state.completed }

	init(directory: URL, total: Int64, chunkSize: Int64) throws {
		let fileManager = FileManager.default
		let dataURL = directory.appendingPathComponent("download.part")
		let stateURL = directory.appendingPathComponent("state.json")

		var state = _State(total: total, chunkSize: chunkSize, completed: [])
		if
			let data = try? Data(contentsOf: stateURL),
			let saved = try? JSONDecoder().decode(_State.self, from: data),
			saved.total == total, saved.chunkSize == chunkSize,
			let size = (try? fileManager.attributesOfItem(atPath: dataURL.path))?[.size] as? Int64,
			size == total
		{
			state = saved
		} else {
			try? fileManager.removeItem(at: directory)
		}

		try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
		if !fileManager.fileExists(atPath: dataURL.path) {
			fileManager.createFile(atPath: dataURL.path, contents: nil)
		}
		let handle = try FileHandle(forWritingTo: dataURL)
		try handle.truncate(atOffset: UInt64(total))

		_directory = directory
		_dataURL = dataURL
		_stateURL = stateURL
		_state = state
		_handle = handle
	}

	func write(_ data: Data, at offset: Int64, chunk: Int) throws {
		guard let handle = _handle else { throw CancellationError() }
		try handle.seek(toOffset: UInt64(offset))
		try handle.write(contentsOf: data)
		_state.completed.insert(chunk)
		try JSONEncoder().encode(_state).write(to: _stateURL, options: .atomic)
	}

	func finish(movingTo destination: URL) throws {
		close()
		let fileManager = FileManager.default
		try? fileManager.removeItem(at: destination)
		try fileManager.moveItem(at: _dataURL, to: destination)
		try? fileManager.removeItem(at: _directory)
	}

	func close() {
		try? _handle?.close()
		_handle = nil
	}

	func discard() {
		close()
		try? FileManager.default.removeItem(at: _directory)
	}
}

private final class _ProgressCounter {
	private let _total: Int64
	private let _onProgress: ((Int64, Int64) -> Void)?
	private let _lock = NSLock()
	private var _completed: Int64
	private var _inFlight: [Int: Int64] = [:]
	private var _lastPermille = -1

	init(total: Int64, completed: Int64, onProgress: ((Int64, Int64) -> Void)?) {
		_total = total
		_completed = completed
		_onProgress = onProgress
	}

	func update(_ chunk: Int, received: Int64) {
		_lock.lock()
		_inFlight[chunk] = received
		_lock.unlock()
		report()
	}

	func complete(_ chunk: Int, bytes: Int64) {
		_lock.lock()
		_inFlight[chunk] = nil
		_completed += bytes
		_lock.unlock()
		report()
	}

	func report() {
		_lock.lock()
		let received = min(_completed + _inFlight.values.reduce(0, +), _total)
		let permille = _total > 0 ? Int(received * 1000 / _total) : 0
		let changed = permille != _lastPermille
		if changed {
			_lastPermille = permille
		}
		_lock.unlock()
		if changed {
			_onProgress?(received, _total)
		}
	}
}

private final class _TaskProgressDelegate: NSObject, URLSessionTaskDelegate {
	private let _onProgress: (Int64, Int64) -> Void
	private var _observation: NSKeyValueObservation?

	init(_ onProgress: @escaping (Int64, Int64) -> Void) {
		_onProgress = onProgress
	}

	func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
		_observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
			self?._onProgress(task.countOfBytesReceived, task.countOfBytesExpectedToReceive)
		}
	}
}
