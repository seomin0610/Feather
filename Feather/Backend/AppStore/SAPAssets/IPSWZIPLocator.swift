//
//  IPSWZIPLocator.swift
//  Feather
//

import Foundation
import Compression
import OSLog

final class IPSWZIPLocator {

    let url: URL

    struct FileLocation {
        let offset: UInt64
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
    }

    enum ZIPError: LocalizedError {
        case eocdNotFound
        case centralDirectoryReadFailed
        case fileNotFound(String)
        case rangeRequestFailed(Int)
        case serverDoesNotSupportRanges
        case invalidLocalHeader
        case unsupportedCompression(UInt16)
        case zip64NotSupported

        var errorDescription: String? {
            switch self {
            case .eocdNotFound:               return "ZIP End of Central Directory not found"
            case .centralDirectoryReadFailed:  return "Failed to read ZIP central directory"
            case .fileNotFound(let n):         return "File not found in ZIP: \(n)"
            case .rangeRequestFailed(let c):   return "HTTP Range request failed with status \(c)"
            case .serverDoesNotSupportRanges:  return "Server does not support HTTP Range requests"
            case .invalidLocalHeader:          return "Invalid ZIP local file header"
            case .unsupportedCompression(let m): return "Unsupported ZIP compression method: \(m)"
            case .zip64NotSupported:           return "ZIP64 archives are not yet supported"
            }
        }
    }

    init(url: URL) {
        self.url = url
    }

    func locateFile(named path: String) async throws -> FileLocation {
        let totalSize = try await _getContentLength()

        let eocdFetchSize: UInt64 = Swift.min(65536, totalSize)
        let eocdData = try await _fetchRange(
            from: totalSize - eocdFetchSize,
            length: eocdFetchSize
        )

        guard let eocdOffset = _findEOCD(in: eocdData) else {
            throw ZIPError.eocdNotFound
        }

        let eocd = eocdData.subdata(in: eocdOffset..<eocdData.count)

        let cdSize   = eocd._readLE_UInt32(at: 12)
        let cdOffset = eocd._readLE_UInt32(at: 16)

        guard cdSize != 0xFFFFFFFF && cdOffset != 0xFFFFFFFF else {
            throw ZIPError.zip64NotSupported
        }

        let cdData = try await _fetchRange(
            from: UInt64(cdOffset),
            length: UInt64(cdSize)
        )

        return try _findInCentralDirectory(cdData, fileName: path)
    }

    func extractFile(named path: String) async throws -> Data {
        let location = try await locateFile(named: path)

        let headerData = try await _fetchRange(
            from: location.localHeaderOffset,
            length: 30
        )

        guard headerData._readLE_UInt32(at: 0) == 0x04034b50 else {
            throw ZIPError.invalidLocalHeader
        }

        let fileNameLen = UInt64(headerData._readLE_UInt16(at: 26))
        let extraLen    = UInt64(headerData._readLE_UInt16(at: 28))
        let dataOffset  = location.localHeaderOffset + 30 + fileNameLen + extraLen

        let fileData = try await _fetchRange(
            from: dataOffset,
            length: location.compressedSize
        )

        switch location.compressionMethod {
        case 0:
            return fileData
        case 8:
            guard let decompressed = fileData._rawDeflateDecompress(expectedSize: Int(location.uncompressedSize)) else {
                throw ZIPError.unsupportedCompression(8)
            }
            return decompressed
        default:
            throw ZIPError.unsupportedCompression(location.compressionMethod)
        }
    }

    private func _getContentLength() async throws -> UInt64 {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw ZIPError.rangeRequestFailed((response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        let acceptRanges = httpResponse.value(forHTTPHeaderField: "Accept-Ranges") ?? ""
        guard acceptRanges != "none" else {
            throw ZIPError.serverDoesNotSupportRanges
        }

        return UInt64(httpResponse.expectedContentLength)
    }

    private func _fetchRange(from offset: UInt64, length: UInt64) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw ZIPError.rangeRequestFailed((response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        return data
    }

    private func _findEOCD(in data: Data) -> Int? {
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        let bytes = [UInt8](data)

        guard bytes.count >= 22 else { return nil }

        for i in stride(from: bytes.count - 22, through: 0, by: -1) {
            if bytes[i] == signature[0] &&
               bytes[i+1] == signature[1] &&
               bytes[i+2] == signature[2] &&
               bytes[i+3] == signature[3] {
                return i
            }
        }
        return nil
    }

    private func _findInCentralDirectory(_ data: Data, fileName: String) throws -> FileLocation {
        var offset = 0
        let bytes = [UInt8](data)

        while offset + 46 <= bytes.count {
            guard bytes[offset] == 0x50 &&
                  bytes[offset+1] == 0x4B &&
                  bytes[offset+2] == 0x01 &&
                  bytes[offset+3] == 0x02 else {
                break
            }

            let compressionMethod = data._readLE_UInt16(at: offset + 10)
            let compressedSize    = UInt64(data._readLE_UInt32(at: offset + 20))
            let uncompressedSize  = UInt64(data._readLE_UInt32(at: offset + 24))
            let fileNameLen       = Int(data._readLE_UInt16(at: offset + 28))
            let extraLen          = Int(data._readLE_UInt16(at: offset + 30))
            let commentLen        = Int(data._readLE_UInt16(at: offset + 32))
            let localHeaderOffset = UInt64(data._readLE_UInt32(at: offset + 42))

            let nameStart = offset + 46
            let nameEnd   = nameStart + fileNameLen

            guard nameEnd <= bytes.count else { break }

            if let entryName = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8) {
                if entryName == fileName || entryName.hasSuffix("/\(fileName)") {
                    return FileLocation(
                        offset: 0,
                        compressedSize: compressedSize,
                        uncompressedSize: uncompressedSize,
                        compressionMethod: compressionMethod,
                        localHeaderOffset: localHeaderOffset
                    )
                }
            }

            offset = nameEnd + extraLen + commentLen
        }

        throw ZIPError.fileNotFound(fileName)
    }
}

private extension Data {
    func _readLE_UInt16(at offset: Int) -> UInt16 {
        var value: UInt16 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 2))
        }
        return UInt16(littleEndian: value)
    }

    func _readLE_UInt32(at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }

    func _rawDeflateDecompress(expectedSize: Int) -> Data? {
        let src = [UInt8](self)
        guard !src.isEmpty else { return nil }

        var dstSize = Swift.max(expectedSize, src.count * 4)
        var dst = [UInt8](repeating: 0, count: dstSize)

        var decoded = src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                compression_decode_buffer(
                    dstBuf.baseAddress!, dstSize,
                    srcBuf.baseAddress!, src.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        if decoded == dstSize {
            dstSize = Swift.max(expectedSize * 2, src.count * 16)
            dst = [UInt8](repeating: 0, count: dstSize)
            decoded = src.withUnsafeBufferPointer { srcBuf in
                dst.withUnsafeMutableBufferPointer { dstBuf in
                    compression_decode_buffer(
                        dstBuf.baseAddress!, dstSize,
                        srcBuf.baseAddress!, src.count,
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
