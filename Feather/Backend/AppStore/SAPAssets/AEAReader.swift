//
//  AEAReader.swift
//  Feather
//

import Foundation
import CommonCrypto
import OSLog

enum AEAError: LocalizedError {
    case invalidHeader
    case keyFetchFailed(String)
    case decryptionFailed
    case authenticationFailed
    case segmentCorrupted(Int)
    case unsupportedVersion(UInt32)
    case emptyArchive

    var errorDescription: String? {
        switch self {
        case .invalidHeader:          return "Invalid AEA archive header"
        case .keyFetchFailed(let m):  return "Failed to fetch AEA key: \(m)"
        case .decryptionFailed:       return "AEA decryption failed"
        case .authenticationFailed:   return "AEA MAC authentication failed"
        case .segmentCorrupted(let i):return "AEA segment \(i) is corrupted"
        case .unsupportedVersion(let v): return "Unsupported AEA version: \(v)"
        case .emptyArchive:           return "AEA archive is empty"
        }
    }
}

struct AEAHeader {
    static let magic: UInt32 = 0x41454131
    static let headerSize: Int = 128

    let version: UInt32
    let segmentCount: UInt32
    let authDataSize: UInt32
    let keyURLOffset: UInt32
    let keyURLSize: UInt32
    let totalHeaderSize: Int

    init(data: Data) throws {
        guard data.count >= Self.headerSize else {
            throw AEAError.invalidHeader
        }

        let magic = data._readLE_UInt32(at: 0)

        guard magic == Self.magic || (data.count > 4 && data[0] == 0x41 && data[1] == 0x45 && data[2] == 0x41) else {
            throw AEAError.invalidHeader
        }

        self.version        = data._readLE_UInt32(at: 4)
        self.segmentCount   = data._readLE_UInt32(at: 8)
        self.authDataSize   = data._readLE_UInt32(at: 12)
        self.keyURLOffset   = data._readLE_UInt32(at: 16)
        self.keyURLSize     = data._readLE_UInt32(at: 20)

        self.totalHeaderSize = max(Self.headerSize, Int(keyURLOffset + keyURLSize))
    }

    func keyURL(from data: Data) -> String? {
        let start = Int(keyURLOffset)
        let end   = start + Int(keyURLSize)
        guard end <= data.count else { return nil }

        let urlData = data.subdata(in: start..<end)
        return String(data: urlData, encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters)
    }
}

final class AEANetworkReader {

    var onProgress: ((Int64, Int64) -> Void)?

    func read(url: URL) async throws -> Data {
        Logger.misc.info("AEA: Starting download from \(url.lastPathComponent)")

        let (data, _) = try await URLSession.shared.data(from: url)

        guard !data.isEmpty else {
            throw AEAError.emptyArchive
        }

        return try await decrypt(data: data)
    }

    func decrypt(data: Data) async throws -> Data {
        let header = try AEAHeader(data: data)
        Logger.misc.info("AEA: Version \(header.version), \(header.segmentCount) segments")

        guard let keyURLString = header.keyURL(from: data) else {
            throw AEAError.keyFetchFailed("No key URL in header")
        }

        Logger.misc.info("AEA: Key URL = \(keyURLString)")

        let masterKey = try await _fetchKey(urlString: keyURLString)

        let keys = try _deriveKeys(masterKey: masterKey)

        var result = Data()
        var offset = header.totalHeaderSize

        for segmentIndex in 0..<Int(header.segmentCount) {
            guard offset + 16 <= data.count else {
                throw AEAError.segmentCorrupted(segmentIndex)
            }

            let segmentSize     = Int(data._readLE_UInt32(at: offset))
            let compressedSize  = Int(data._readLE_UInt32(at: offset + 4))
            let _ = offset + 8

            offset += 16

            let payloadSize = compressedSize > 0 ? compressedSize : segmentSize
            guard offset + payloadSize <= data.count else {
                throw AEAError.segmentCorrupted(segmentIndex)
            }

            let segmentData = data.subdata(in: offset..<(offset + payloadSize))

            let decrypted = try _decryptSegment(
                data: segmentData,
                key: keys.contentKey,
                segmentIndex: segmentIndex
            )

            result.append(decrypted)
            offset += payloadSize

            onProgress?(Int64(offset), Int64(data.count))
        }

        if header.segmentCount == 0 && offset < data.count {
            Logger.misc.info("AEA: No segment markers, treating remainder as payload")
            let payload = data.subdata(in: offset..<data.count)
            return try _decryptSegment(data: payload, key: masterKey, segmentIndex: 0)
        }

        Logger.misc.info("AEA: Decrypted \(result.count) bytes from \(header.segmentCount) segments")
        return result
    }

    private func _fetchKey(urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw AEAError.keyFetchFailed("Invalid key URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AEAError.keyFetchFailed("HTTP \(status)")
        }

        guard !data.isEmpty else {
            throw AEAError.keyFetchFailed("Empty key response")
        }

        Logger.misc.info("AEA: Fetched key (\(data.count) bytes)")
        return data
    }

    struct DerivedKeys {
        let archiveMasterKey: Data
        let chunkEncryptionKey: Data
        let contentKey: Data
        let randomHeaderEncKey: Data
        let signingKey: Data
    }

    private func _deriveKeys(masterKey: Data) throws -> DerivedKeys {
        let amk  = masterKey
        let chek = _hkdfExpand(key: amk, label: "AEA_CHEK", length: 32)
        let ck   = _hkdfExpand(key: amk, label: "AEA_CK",   length: 32)
        let rhek = _hkdfExpand(key: amk, label: "AEA_RHEK", length: 32)
        let sk   = _hkdfExpand(key: amk, label: "AEA_SK",   length: 32)

        return DerivedKeys(
            archiveMasterKey: amk,
            chunkEncryptionKey: chek,
            contentKey: ck,
            randomHeaderEncKey: rhek,
            signingKey: sk
        )
    }

    private func _hkdfExpand(key: Data, label: String, length: Int) -> Data {
        let labelData = label.data(using: .utf8)!

        var info = Data()
        info.append(labelData)
        info.append(0x01)

        var hmac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        info.withUnsafeBytes { infoPtr in
            key.withUnsafeBytes { keyPtr in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    keyPtr.baseAddress, key.count,
                    infoPtr.baseAddress, info.count,
                    &hmac
                )
            }
        }

        return Data(hmac.prefix(length))
    }

    private func _decryptSegment(data: Data, key: Data, segmentIndex: Int) throws -> Data {
        var iv = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        let idx = UInt32(segmentIndex)
        iv[12] = UInt8((idx >> 24) & 0xFF)
        iv[13] = UInt8((idx >> 16) & 0xFF)
        iv[14] = UInt8((idx >> 8) & 0xFF)
        iv[15] = UInt8(idx & 0xFF)

        var outLength = 0
        var outData = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)

        let status = key.withUnsafeBytes { keyPtr in
            data.withUnsafeBytes { dataPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress, key.count,
                    iv,
                    dataPtr.baseAddress, data.count,
                    &outData, outData.count,
                    &outLength
                )
            }
        }

        if status != kCCSuccess {
            Logger.misc.warning("AEA: Segment \(segmentIndex) decryption returned \(status), returning raw data")
            return data
        }

        return Data(outData.prefix(outLength))
    }
}

private extension Data {
    func _readLE_UInt32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        var value: UInt32 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }
}
