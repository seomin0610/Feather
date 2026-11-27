//
//  XARArchive.swift
//  Feather
//

import Foundation
import Compression
import SWCompression

struct XARArchive {

    struct Entry {
        let name: String
        let path: String
        let offset: UInt64
        let size: UInt64
        let compressedSize: UInt64
        let encoding: String
    }

    enum XARError: LocalizedError {
        case invalidMagic
        case headerTooShort
        case tocDecompressionFailed
        case tocParsingFailed
        case entryNotFound(String)
        case unsupportedEncoding(String)
        case decompressedSizeMismatch

        var errorDescription: String? {
            switch self {
            case .invalidMagic:            return "Not a valid XAR archive (bad magic)"
            case .headerTooShort:          return "XAR header too short"
            case .tocDecompressionFailed:   return "Failed to decompress XAR table of contents"
            case .tocParsingFailed:         return "Failed to parse XAR TOC XML"
            case .entryNotFound(let n):     return "Entry not found in XAR: \(n)"
            case .unsupportedEncoding(let e): return "Unsupported XAR encoding: \(e)"
            case .decompressedSizeMismatch: return "Decompressed size doesn't match expected"
            }
        }
    }

    let entries: [Entry]

    private let _heapOffset: UInt64

    func absoluteOffset(of entry: Entry) -> UInt64 {
        _heapOffset + entry.offset
    }

    static func headerAndTOCLength(of data: Data) -> Int? {
        guard data.count >= 28 else { return nil }
        let headerSize = Int(data._readBE_UInt16(at: 4))
        return headerSize + Int(data._readBE_UInt64(at: 8))
    }

    init(data: Data) throws {
        guard data.count >= 28 else {
            throw XARError.headerTooShort
        }

        let magic = data._readBE_UInt32(at: 0)
        guard magic == 0x78617221 else {
            throw XARError.invalidMagic
        }

        let headerSize    = UInt64(data._readBE_UInt16(at: 4))
        let tocCompLen    = data._readBE_UInt64(at: 8)

        let tocStart = Int(headerSize)
        let tocEnd   = tocStart + Int(tocCompLen)
        guard tocEnd <= data.count else {
            throw XARError.headerTooShort
        }

        let compressedTOC = data.subdata(in: tocStart..<tocEnd)

        guard let tocData = try? GzipArchive.unarchive(archive: compressedTOC) else {
            guard let tocData = compressedTOC._zlibDecompress() else {
                throw XARError.tocDecompressionFailed
            }

            self._heapOffset = UInt64(tocEnd)
            self.entries = try Self._parseTOC(tocData)
            return
        }

        self._heapOffset = UInt64(tocEnd)
        self.entries = try Self._parseTOC(tocData)
    }

    func extract(entry: Entry, from data: Data) throws -> Data {
        let start = Int(_heapOffset + entry.offset)
        let end   = start + Int(entry.compressedSize)

        guard end <= data.count else {
            throw XARError.entryNotFound(entry.name)
        }

        let raw = data.subdata(in: start..<end)

        switch entry.encoding {
        case "application/octet-stream":
            return raw

        case "application/x-bzip2":
            return try BZip2.decompress(data: raw)

        case "application/x-gzip", "application/gzip":
            return try GzipArchive.unarchive(archive: raw)

        case "application/x-xz":
            return try XZArchive.unarchive(archive: raw)

        case "application/x-lzma":
            return try LZMA.decompress(data: raw)

        case "application/zlib":
            guard let decompressed = raw._zlibDecompress() else {
                throw XARError.unsupportedEncoding("zlib decompression failed")
            }
            return decompressed

        default:
            if entry.compressedSize == entry.size {
                return raw
            }
            throw XARError.unsupportedEncoding(entry.encoding)
        }
    }

    func extract(named name: String, from data: Data) throws -> Data {
        guard let entry = entries.first(where: { $0.path == name || $0.name == name }) else {
            throw XARError.entryNotFound(name)
        }
        return try extract(entry: entry, from: data)
    }

    private static func _parseTOC(_ data: Data) throws -> [Entry] {
        guard let xml = String(data: data, encoding: .utf8) else {
            throw XARError.tocParsingFailed
        }

        var entries: [Entry] = []
        var scanner = xml[xml.startIndex...]

        while let fileRange = scanner.range(of: "<file") {
            guard let endRange = scanner[fileRange.upperBound...].range(of: "</file>") else { break }
            let block = String(scanner[fileRange.lowerBound..<endRange.upperBound])
            scanner = scanner[endRange.upperBound...]

            let name = _extractTag("name", from: block) ?? ""
            let offset = UInt64(_extractTag("offset", from: block) ?? "") ?? 0
            let size = UInt64(_extractTag("size", from: block) ?? "") ?? 0
            let length = UInt64(_extractTag("length", from: block) ?? "") ?? 0

            var encoding = "application/octet-stream"
            if let encRange = block.range(of: "<encoding") {
                if let styleRange = block[encRange.upperBound...].range(of: "style=\"") {
                    let afterStyle = block[styleRange.upperBound...]
                    if let closeQuote = afterStyle.firstIndex(of: "\"") {
                        encoding = String(afterStyle[afterStyle.startIndex..<closeQuote])
                    }
                }
            }

            entries.append(Entry(
                name: name,
                path: name,
                offset: offset,
                size: size,
                compressedSize: length,
                encoding: encoding
            ))
        }

        return entries
    }

    private static func _extractTag(_ tag: String, from xml: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let openRange = xml.range(of: open),
              let closeRange = xml[openRange.upperBound...].range(of: close) else {
            return nil
        }
        return String(xml[openRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension Data {
    func _readBE_UInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 4))
        }
        return UInt32(bigEndian: value)
    }

    func _readBE_UInt16(at offset: Int) -> UInt16 {
        var value: UInt16 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 2))
        }
        return UInt16(bigEndian: value)
    }

    func _readBE_UInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 8))
        }
        return UInt64(bigEndian: value)
    }

    func _zlibDecompress() -> Data? {
        let src = [UInt8](self)
        guard !src.isEmpty else { return nil }

        let hasZlibHeader = src.count >= 2
            && (src[0] & 0x0F) == 0x08
            && (UInt16(src[0]) * 256 + UInt16(src[1])) % 31 == 0

        let deflateBytes: [UInt8]
        if hasZlibHeader {
            let end = src.count >= 6 ? src.count - 4 : src.count
            deflateBytes = Array(src[2..<end])
        } else {
            deflateBytes = src
        }

        var dstSize = Swift.max(deflateBytes.count * 4, 65536)
        var dst = [UInt8](repeating: 0, count: dstSize)

        var decoded = deflateBytes.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                compression_decode_buffer(
                    dstBuf.baseAddress!, dstSize,
                    srcBuf.baseAddress!, deflateBytes.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        if decoded == dstSize {
            dstSize = deflateBytes.count * 16
            dst = [UInt8](repeating: 0, count: dstSize)
            decoded = deflateBytes.withUnsafeBufferPointer { srcBuf in
                dst.withUnsafeMutableBufferPointer { dstBuf in
                    compression_decode_buffer(
                        dstBuf.baseAddress!, dstSize,
                        srcBuf.baseAddress!, deflateBytes.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
        }

        guard decoded > 0 else { return nil }
        return Data(dst.prefix(decoded))
    }
}
