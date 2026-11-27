//
//  SAPPackageStreamer.swift
//  Feather
//

import Foundation
import OSLog

final class SAPPackageStreamer: NSObject, URLSessionDataDelegate {

	enum StreamError: LocalizedError {
		case http(Int)
		case unsupportedPayload(String)
		case corruptArchive(String)
		case missingFiles([String])

		var errorDescription: String? {
			switch self {
			case .http(let code): return "The package server returned HTTP \(code)."
			case .unsupportedPayload(let m): return "Unsupported package payload: \(m)"
			case .corruptArchive(let m): return "The package payload is corrupt: \(m)"
			case .missingFiles(let paths): return "Files not found in package: \(paths.joined(separator: ", "))"
			}
		}
	}

	private let _extractor: _PayloadExtractor
	private let _expectedLength: Int64
	private let _onProgress: (Int64, Int64) -> Void
	private var _received: Int64 = 0
	private var _continuation: CheckedContinuation<[String: Data], Error>?

	private init(wanted: Set<String>, expectedLength: Int64, onProgress: @escaping (Int64, Int64) -> Void) {
		_extractor = _PayloadExtractor(wanted: wanted)
		_expectedLength = expectedLength
		_onProgress = onProgress
	}

	static func extract(
		from url: URL,
		payloadOffset offset: UInt64,
		payloadLength length: UInt64,
		wanted: Set<String>,
		onProgress: @escaping (_ received: Int64, _ total: Int64) -> Void
	) async throws -> [String: Data] {
		let streamer = SAPPackageStreamer(wanted: wanted, expectedLength: Int64(length), onProgress: onProgress)

		let queue = OperationQueue()
		queue.maxConcurrentOperationCount = 1
		let session = URLSession(configuration: .default, delegate: streamer, delegateQueue: queue)
		defer { session.finishTasksAndInvalidate() }

		var request = URLRequest(url: url)
		request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")

		return try await withCheckedThrowingContinuation { continuation in
			queue.addOperation {
				streamer._continuation = continuation
				session.dataTask(with: request).resume()
			}
		}
	}

	func urlSession(
		_ session: URLSession,
		dataTask: URLSessionDataTask,
		didReceive response: URLResponse,
		completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
	) {
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		guard status == 206 else {
			_finish(.failure(StreamError.http(status)))
			completionHandler(.cancel)
			return
		}
		completionHandler(.allow)
	}

	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		guard _continuation != nil else { return }
		do {
			try _extractor.feed(data)
		} catch {
			_finish(.failure(error))
			dataTask.cancel()
			return
		}

		_received += Int64(data.count)
		_onProgress(_received, _expectedLength)

		if _extractor.hasAllWanted {
			Logger.misc.info("SAP: found all files after \(self._received) of \(self._expectedLength) bytes")
			_finish(.success(_extractor.found))
			dataTask.cancel()
		}
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		if let error {
			_finish(.failure(error))
		} else if _extractor.hasAllWanted {
			_finish(.success(_extractor.found))
		} else {
			_finish(.failure(StreamError.missingFiles(_extractor.missing.sorted())))
		}
	}

	private func _finish(_ result: Result<[String: Data], Error>) {
		guard let continuation = _continuation else { return }
		_continuation = nil
		continuation.resume(with: result)
	}
}

private final class _PayloadExtractor {
	private let _wanted: Set<String>
	private(set) var found: [String: Data] = [:]

	private var _bz: UnsafeMutablePointer<bz_stream>?
	private var _sniffed = false
	private var _isBzip2 = false
	private let _outBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: 1 << 20)

	private var _buffer: [UInt8] = []
	private var _skipRemaining = 0
	private var _currentName: String?
	private var _currentData = Data()
	private var _dataRemaining = 0
	private var _ended = false

	init(wanted: Set<String>) {
		_wanted = wanted
	}

	deinit {
		if let bz = _bz {
			BZ2_bzDecompressEnd(bz)
			bz.deallocate()
		}
		_outBuffer.deallocate()
	}

	var hasAllWanted: Bool { found.count == _wanted.count }
	var missing: Set<String> { _wanted.subtracting(found.keys) }

	func feed(_ data: Data) throws {
		if !_sniffed {
			_sniffed = true
			if data.starts(with: [0x42, 0x5A, 0x68]) {
				_isBzip2 = true
				try _startBzip2()
			} else if !data.starts(with: Array("0707".utf8)) {
				let magic = data.prefix(4).map { String(format: "%02X", $0) }.joined()
				throw SAPPackageStreamer.StreamError.unsupportedPayload("magic \(magic)")
			}
		}

		if _isBzip2 {
			try _decompress(data)
		} else {
			try _parseCPIO(data)
		}
	}

	private func _startBzip2() throws {
		let bz = UnsafeMutablePointer<bz_stream>.allocate(capacity: 1)
		bz.initialize(to: bz_stream())
		guard BZ2_bzDecompressInit(bz, 0, 0) == BZ_OK else {
			bz.deallocate()
			throw SAPPackageStreamer.StreamError.corruptArchive("bzip2 init failed")
		}
		_bz = bz
	}

	private func _decompress(_ input: Data) throws {
		guard let bz = _bz else { return }
		var input = input

		try input.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
			guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
			bz.pointee.next_in = base
			bz.pointee.avail_in = UInt32(raw.count)

			while bz.pointee.avail_in > 0 && !_ended {
				bz.pointee.next_out = _outBuffer
				bz.pointee.avail_out = UInt32(1 << 20)

				let status = BZ2_bzDecompress(bz)
				let produced = (1 << 20) - Int(bz.pointee.avail_out)
				if produced > 0 {
					try _parseCPIO(Data(bytesNoCopy: _outBuffer, count: produced, deallocator: .none))
				}

				switch status {
				case BZ_OK:
					continue
				case BZ_STREAM_END:
					let leftover = bz.pointee.next_in
					let leftoverCount = bz.pointee.avail_in
					BZ2_bzDecompressEnd(bz)
					bz.initialize(to: bz_stream())
					guard BZ2_bzDecompressInit(bz, 0, 0) == BZ_OK else {
						throw SAPPackageStreamer.StreamError.corruptArchive("bzip2 re-init failed")
					}
					bz.pointee.next_in = leftover
					bz.pointee.avail_in = leftoverCount
				default:
					throw SAPPackageStreamer.StreamError.corruptArchive("bzip2 error \(status)")
				}
			}
		}
	}

	private func _parseCPIO(_ chunk: Data) throws {
		var input = chunk[...]

		while !input.isEmpty && !_ended {
			if _skipRemaining > 0 {
				let n = min(_skipRemaining, input.count)
				_skipRemaining -= n
				input = input.dropFirst(n)
				continue
			}

			if _dataRemaining > 0 {
				let n = min(_dataRemaining, input.count)
				_currentData.append(contentsOf: input.prefix(n))
				_dataRemaining -= n
				input = input.dropFirst(n)
				if _dataRemaining == 0 { _storeCurrent() }
				continue
			}

			_buffer.append(contentsOf: input)
			input = input.suffix(0)
			var pos = 0

			while !_ended, let header = try _parseHeader(at: pos) {
				pos += header.length
				guard header.fileSize > 0 else { continue }

				let available = min(header.fileSize, _buffer.count - pos)
				if header.keep {
					_currentName = header.name
					_currentData = Data(capacity: header.fileSize)
					_currentData.append(contentsOf: _buffer[pos..<pos + available])
					_dataRemaining = header.fileSize - available
					if _dataRemaining == 0 { _storeCurrent() }
				} else {
					_skipRemaining = header.fileSize - available
				}
				pos += available
				if _skipRemaining > 0 || _dataRemaining > 0 { break }
			}
			_buffer.removeFirst(pos)
		}
	}

	private func _storeCurrent() {
		if let name = _currentName { found[name] = _currentData }
		_currentName = nil
		_currentData = Data()
	}

	private struct _Header {
		let length: Int
		let name: String
		let fileSize: Int
		let keep: Bool
	}

	private func _parseHeader(at pos: Int) throws -> _Header? {
		guard _buffer.count - pos >= 76 else { return nil }

		guard _buffer[pos..<pos + 6].elementsEqual("070707".utf8) else {
			throw SAPPackageStreamer.StreamError.corruptArchive("bad cpio header")
		}

		func octal(_ offset: Int, _ length: Int) throws -> Int {
			var value = 0
			for byte in _buffer[pos + offset..<pos + offset + length] {
				guard byte >= 0x30, byte <= 0x37 else {
					throw SAPPackageStreamer.StreamError.corruptArchive("bad cpio field")
				}
				value = value * 8 + Int(byte - 0x30)
			}
			return value
		}

		let nameSize = try octal(59, 6)
		let fileSize = try octal(65, 11)
		guard _buffer.count - pos >= 76 + nameSize else { return nil }

		var nameBytes = _buffer[pos + 76..<pos + 76 + nameSize]
		if nameBytes.last == 0 { nameBytes = nameBytes.dropLast() }
		var name = String(decoding: nameBytes, as: UTF8.self)
		if name.hasPrefix("./") { name.removeFirst(2) }

		if name == "TRAILER!!!" {
			_ended = true
			return _Header(length: 76 + nameSize, name: name, fileSize: 0, keep: false)
		}

		let isRegular = try octal(18, 6) & 0o170000 == 0o100000
		return _Header(
			length: 76 + nameSize,
			name: name,
			fileSize: fileSize,
			keep: isRegular && _wanted.contains(name)
		)
	}
}
