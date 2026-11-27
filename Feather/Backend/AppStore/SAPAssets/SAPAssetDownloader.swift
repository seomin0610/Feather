//
//  SAPAssetDownloader.swift
//  Feather
//

import Foundation
import Combine
import OSLog

final class SAPAssetDownloader: ObservableObject {

    @Published var progress: Double = 0
    @Published var statusText: String = ""
    @Published var isDownloading: Bool = false
    @Published var error: String? = nil

    struct SAPAssets {
        let coreFPData: [UInt8]
        let commerceCoreData: [UInt8]
        let commerceKitData: [UInt8]
        let icxsData: [UInt8]
        let arm64CommerceData: [UInt8]
        let arm64CoreFPData: [UInt8]
        let arm64CoreFPIcxsData: [UInt8]

        var totalSize: Int {
            coreFPData.count + commerceCoreData.count + commerceKitData.count +
            icxsData.count + arm64CommerceData.count + arm64CoreFPData.count +
            arm64CoreFPIcxsData.count
        }
    }

    enum AssetError: LocalizedError {
        case downloadFailed(String)
        case packageParseFailed(String)
        case dmgExtractionFailed(String)
        case frameworkNotFound(String)
        case cacheCorrupted
        case cancelled

        var errorDescription: String? {
            switch self {
            case .downloadFailed(let m):      return "SAP asset download failed: \(m)"
            case .packageParseFailed(let m):  return "Package parse failed: \(m)"
            case .dmgExtractionFailed(let m): return "DMG extraction failed: \(m)"
            case .frameworkNotFound(let f):    return "Framework not found: \(f)"
            case .cacheCorrupted:             return "SAP asset cache is corrupted"
            case .cancelled:                  return "Download was cancelled"
            }
        }
    }

    private static let _pkgURL = URL(
        string: "https://swcdn.apple.com/content/downloads/27/34/041-98128-A_SYPWICN3KH/5dqkl4rqgbsr18yzy61yeie9g3cmjc5hiv/OSXUpd10.9.pkg"
    )!

    private struct _FrameworkPaths {
        static let coreFP       = "System/Library/PrivateFrameworks/CoreFP.framework/CoreFP"
        static let commerceCore = "System/Library/PrivateFrameworks/CommerceKit.framework/Versions/A/Frameworks/CommerceCore.framework/CommerceCore"
        static let commerceKit  = "System/Library/PrivateFrameworks/CommerceKit.framework/Versions/A/CommerceKit"
        static let icxs         = "System/Library/PrivateFrameworks/CoreFP.framework/Versions/A/Resources/icxs"

        static let payloadPaths: [String: String] = [
            "CoreFP":       "System/Library/PrivateFrameworks/CoreFP.framework/Versions/A/CoreFP",
            "icxs":         "System/Library/PrivateFrameworks/CoreFP.framework/Versions/A/CoreFP.icxs",
            "CommerceKit":  "System/Library/PrivateFrameworks/CommerceKit.framework/Versions/A/CommerceKit",
            "CommerceCore": "System/Library/PrivateFrameworks/CommerceKit.framework/Versions/A/Frameworks/CommerceCore.framework/Versions/A/CommerceCore",
        ]

        static let arm64Commerce = "System/Library/PrivateFrameworks/CommerceKit.framework/Versions/A/CommerceKit"
        static let arm64CoreFP   = "System/Library/PrivateFrameworks/CoreFP.framework/CoreFP"
        static let arm64CoreFPIcxs = "System/Library/PrivateFrameworks/CoreFP.framework/Versions/A/Resources/icxs"
    }

    private static let _liveTaskID = "FeatherSAPAssets"

    private static var _cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SAPAssets", isDirectory: true)
    }

    private static let _manifestFileName = "manifest.json"

    private struct _CacheManifest: Codable {
        let version: Int
        let date: Date
        let files: [String: Int]
    }

    @MainActor
    func downloadAssets() async throws -> SAPAssets {
        guard !isDownloading else {
            throw AssetError.cancelled
        }

        isDownloading = true
        progress = 0
        statusText = .localized("Preparing download…")
        error = nil
        LiveTask.start(Self._liveTaskID, title: .localized("SAP Assets"), subtitle: statusText)

        defer {
            isDownloading = false
        }

        do {
            let assets = try await _performDownload()
            progress = 1.0
            statusText = .localized("Complete")
            LiveTask.finish(Self._liveTaskID)
            return assets
        } catch {
            self.error = error.localizedDescription
            LiveTask.stop(Self._liveTaskID)
            throw error
        }
    }

    func hasCachedAssets() -> Bool {
        Self.hasCachedAssets()
    }

    static func hasCachedAssets() -> Bool {
        let manifest = _cacheDirectory.appendingPathComponent(_manifestFileName)
        return FileManager.default.fileExists(atPath: manifest.path)
    }

    func loadCachedAssets() throws -> SAPAssets {
        let cacheDir = Self._cacheDirectory

        func _load(_ name: String) throws -> [UInt8] {
            let url = cacheDir.appendingPathComponent(name)
            let data = try Data(contentsOf: url)
            return [UInt8](data)
        }

        return try SAPAssets(
            coreFPData:          _load("CoreFP"),
            commerceCoreData:    _load("CommerceCore"),
            commerceKitData:     _load("CommerceKit"),
            icxsData:            _load("icxs"),
            arm64CommerceData:   _load("arm64_CommerceKit"),
            arm64CoreFPData:     _load("arm64_CoreFP"),
            arm64CoreFPIcxsData: _load("arm64_CoreFP_icxs")
        )
    }

    static func clearCache() throws {
        try FileManager.default.removeItem(at: _cacheDirectory)
    }

    static func cachedSize() -> Int64 {
        let cacheDir = _cacheDirectory
        guard let enumerator = FileManager.default.enumerator(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    static func cacheDate() -> Date? {
        let manifest = _cacheDirectory.appendingPathComponent(_manifestFileName)
        guard let data = try? Data(contentsOf: manifest),
              let decoded = try? JSONDecoder().decode(_CacheManifest.self, from: data) else {
            return nil
        }
        return decoded.date
    }

    private func _performDownload() async throws -> SAPAssets {
        await _updateStatus(.localized("Reading package…"), progress: 0.02)
        let (xar, head) = try await _fetchXARIndex()
        guard let payload = xar.entries.first(where: { $0.name == "Payload" }) else {
            throw AssetError.packageParseFailed("No Payload entry in package")
        }
        let payloadOffset = xar.absoluteOffset(of: payload)
        Logger.misc.info("SAP: Payload at \(payloadOffset), \(payload.compressedSize) bytes (\(payload.encoding)); index \(head) bytes")

        let wanted = Set(_FrameworkPaths.payloadPaths.values)
        let total = ByteCountFormatter.string(fromByteCount: Int64(payload.compressedSize), countStyle: .file)
        let files = try await SAPPackageStreamer.extract(
            from: Self._pkgURL,
            payloadOffset: payloadOffset,
            payloadLength: payload.compressedSize,
            wanted: wanted
        ) { [weak self] received, expected in
            guard received % (4 << 20) < (1 << 20) || received == expected else { return }
            let fraction = expected > 0 ? Double(received) / Double(expected) : 0
            let done = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            Task { @MainActor [weak self] in
                self?._updateStatus(
                    .localized("Downloading & extracting… %@", arguments: "\(done) / \(total)"),
                    progress: 0.05 + fraction * 0.85
                )
            }
        }

        func file(_ key: String) -> [UInt8] {
            files[_FrameworkPaths.payloadPaths[key]!].map { [UInt8]($0) } ?? []
        }
        let assets = SAPAssets(
            coreFPData: file("CoreFP"),
            commerceCoreData: file("CommerceCore"),
            commerceKitData: file("CommerceKit"),
            icxsData: file("icxs"),
            arm64CommerceData: [],
            arm64CoreFPData: [],
            arm64CoreFPIcxsData: []
        )

        await _updateStatus(.localized("Caching assets…"), progress: 0.95)
        try _cacheAssets(assets)
        return assets
    }

    private func _fetchXARIndex() async throws -> (XARArchive, Int) {
        var length = 64 * 1024
        for _ in 0..<2 {
            var request = URLRequest(url: Self._pkgURL)
            request.setValue("bytes=0-\(length - 1)", forHTTPHeaderField: "Range")
            let (data, response) = try await URLSession.shared.data(for: request)

            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 206 || status == 200 else {
                throw AssetError.downloadFailed("HTTP \(status)")
            }
            guard let needed = XARArchive.headerAndTOCLength(of: data) else {
                throw AssetError.packageParseFailed("Package header too short")
            }
            if needed <= data.count {
                return (try XARArchive(data: data), data.count)
            }
            length = needed
        }
        throw AssetError.packageParseFailed("Could not read package index")
    }

    private func _extractPayload(from xar: XARArchive, pkgData: Data) throws -> Data {
        let payloadNames = [
            "Payload",
            "Payload/Payload",
            "OSXUpd10.9.pkg/Payload",
        ]

        let candidates = xar.entries.filter { entry in
            payloadNames.contains(entry.name) ||
            entry.name.contains("Payload") ||
            entry.name.hasSuffix(".dmg") ||
            entry.name.hasSuffix(".pkg")
        }

        for candidate in candidates {
            Logger.misc.info("SAP: Trying payload entry: \(candidate.name)")
            if let data = try? xar.extract(entry: candidate, from: pkgData) {
                Logger.misc.info("SAP: Extracted \(candidate.name): \(data.count) bytes")
                return data
            }
        }

        for entry in xar.entries where entry.size > 0 {
            if let data = try? xar.extract(entry: entry, from: pkgData) {
                return data
            }
        }

        throw AssetError.packageParseFailed("No extractable payload found")
    }

    private func _extractFrameworks(from payload: Data) async throws -> SAPAssets {
        let magic4 = payload.prefix(4)
        let magicBytes = [UInt8](magic4)

        if magicBytes.count >= 4 {
            let nxsbCheck = payload.count > 32 ? [UInt8](payload[32..<36]) : []
            if nxsbCheck == [0x4E, 0x58, 0x53, 0x42] {
                Logger.misc.info("SAP: Payload is an APFS image, parsing directly")
                return try await _extractFromAPFS(data: payload)
            }
        }

        if magicBytes == [0x70, 0x62, 0x7A, 0x78] {
            Logger.misc.info("SAP: Payload is PBZX compressed")
            let decompressed = try _decompressPBZX(payload)
            return try await _extractFromCPIO(data: decompressed)
        }

        if let str = String(data: payload.prefix(6), encoding: .ascii),
           str.hasPrefix("0707") {
            Logger.misc.info("SAP: Payload is a CPIO archive")
            return try await _extractFromCPIO(data: payload)
        }

        if magicBytes.count >= 2 && magicBytes[0] == 0x42 && magicBytes[1] == 0x5A {
            Logger.misc.info("SAP: Payload is bzip2 compressed")
            let decompressed = try BZip2StreamDecoder.decompress(data: payload)
            return try await _extractFrameworks(from: decompressed)
        }

        if magicBytes.count >= 2 && magicBytes[0] == 0x1F && magicBytes[1] == 0x8B {
            Logger.misc.info("SAP: Payload is gzip compressed")
            let decompressed = try SWCompression.GzipArchive.unarchive(archive: payload)
            return try await _extractFrameworks(from: decompressed)
        }

        Logger.misc.info("SAP: Unknown payload format (magic: \(magicBytes.map { String(format: "%02X", $0) }.joined())), scanning for Mach-O binaries")
        return try _scanForMachO(in: payload)
    }

    private func _extractFromAPFS(data: Data) async throws -> SAPAssets {
        let device = DataAPFSDevice(data: data)
        let volume = try await APFSVolume.open(device: device)

        await _updateStatus(.localized("Extracting CoreFP…"), progress: 0.6)
        let coreFP = try await volume.extractFile(path: _FrameworkPaths.coreFP)

        await _updateStatus(.localized("Extracting CommerceKit…"), progress: 0.7)
        let commerceCore = try await volume.extractFile(path: _FrameworkPaths.commerceCore)
        let commerceKit = try await volume.extractFile(path: _FrameworkPaths.commerceKit)

        await _updateStatus(.localized("Extracting support files…"), progress: 0.8)
        let icxs = (try? await volume.extractFile(path: _FrameworkPaths.icxs)) ?? []

        let arm64Commerce   = (try? await volume.extractFile(path: _FrameworkPaths.arm64Commerce)) ?? []
        let arm64CoreFP     = (try? await volume.extractFile(path: _FrameworkPaths.arm64CoreFP)) ?? []
        let arm64CoreFPIcxs = (try? await volume.extractFile(path: _FrameworkPaths.arm64CoreFPIcxs)) ?? []

        return SAPAssets(
            coreFPData: coreFP,
            commerceCoreData: commerceCore,
            commerceKitData: commerceKit,
            icxsData: icxs,
            arm64CommerceData: arm64Commerce,
            arm64CoreFPData: arm64CoreFP,
            arm64CoreFPIcxsData: arm64CoreFPIcxs
        )
    }

    private func _extractFromCPIO(data: Data) async throws -> SAPAssets {
        let files = _parseCPIO(data)

        for (path, fileData) in files {
            if path.hasSuffix(".dmg") {
                Logger.misc.info("SAP: Found DMG in CPIO: \(path)")
                return try await _extractFromAPFS(data: fileData)
            }
        }

        var coreFP: [UInt8] = []
        var commerceCore: [UInt8] = []
        var commerceKit: [UInt8] = []
        var icxs: [UInt8] = []

        for (path, fileData) in files {
            if path.hasSuffix("CoreFP.framework/CoreFP") || path.hasSuffix("CoreFP.framework/Versions/A/CoreFP") {
                coreFP = [UInt8](fileData)
            } else if path.hasSuffix("CommerceCore.framework/CommerceCore") {
                commerceCore = [UInt8](fileData)
            } else if path.hasSuffix("CommerceKit.framework/Versions/A/CommerceKit") || path.hasSuffix("CommerceKit") {
                if commerceKit.isEmpty { commerceKit = [UInt8](fileData) }
            } else if path.hasSuffix("/icxs") {
                if icxs.isEmpty { icxs = [UInt8](fileData) }
            }
        }

        return SAPAssets(
            coreFPData: coreFP,
            commerceCoreData: commerceCore,
            commerceKitData: commerceKit,
            icxsData: icxs,
            arm64CommerceData: [],
            arm64CoreFPData: [],
            arm64CoreFPIcxsData: []
        )
    }

    private func _parseCPIO(_ data: Data) -> [(String, Data)] {
        var results: [(String, Data)] = []
        var offset = 0
        let bytes = [UInt8](data)

        while offset + 110 < bytes.count {
            guard bytes[offset] == 0x30, bytes[offset+1] == 0x37,
                  bytes[offset+2] == 0x30, bytes[offset+3] == 0x37,
                  bytes[offset+4] == 0x30, bytes[offset+5] == 0x31 else {
                break
            }

            func _hexField(at fieldOffset: Int) -> UInt64 {
                let start = offset + fieldOffset
                let end = start + 8
                guard end <= bytes.count else { return 0 }
                let hex = String(bytes: bytes[start..<end], encoding: .ascii) ?? ""
                return UInt64(hex, radix: 16) ?? 0
            }

            let fileSize = Int(_hexField(at: 54))
            let nameSize = Int(_hexField(at: 94))

            let nameStart = offset + 110
            let nameEnd = nameStart + nameSize
            let nameAligned = (nameEnd + 3) & ~3

            guard nameEnd <= bytes.count else { break }

            var nameBytes = Array(bytes[nameStart..<nameEnd])
            if let nullIdx = nameBytes.firstIndex(of: 0) {
                nameBytes = Array(nameBytes[..<nullIdx])
            }
            let name = String(bytes: nameBytes, encoding: .utf8) ?? ""

            let dataStart = nameAligned
            let dataEnd = dataStart + fileSize
            let dataAligned = (dataEnd + 3) & ~3

            if name == "TRAILER!!!" { break }

            if fileSize > 0 && dataEnd <= bytes.count {
                results.append((name, Data(bytes[dataStart..<dataEnd])))
            }

            offset = dataAligned
        }

        return results
    }

    private func _decompressPBZX(_ data: Data) throws -> Data {
        var offset = 12
        var result = Data()

        while offset + 16 <= data.count {
            let flags = data._readBE_UInt64(at: offset)
            let chunkSize = Int(data._readBE_UInt64(at: offset + 8))
            offset += 16

            guard offset + chunkSize <= data.count else { break }

            let chunk = data.subdata(in: offset..<(offset + chunkSize))

            if flags == 0 {
                result.append(chunk)
            } else {
                if let decompressed = try? SWCompression.XZArchive.unarchive(archive: chunk) {
                    result.append(decompressed)
                } else if let decompressed = try? SWCompression.LZMA.decompress(data: chunk) {
                    result.append(decompressed)
                } else {
                    result.append(try BZip2StreamDecoder.decompress(data: chunk))
                }
            }

            offset += chunkSize
        }

        return result
    }

    private func _scanForMachO(in data: Data) throws -> SAPAssets {
        Logger.misc.warning("SAP: Mach-O scanning fallback — results may be incomplete")

        throw AssetError.frameworkNotFound(
            "Could not locate framework binaries in payload. " +
            "The package format may have changed."
        )
    }

    private func _cacheAssets(_ assets: SAPAssets) throws {
        let cacheDir = Self._cacheDirectory
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        func _save(_ data: [UInt8], name: String) throws {
            let url = cacheDir.appendingPathComponent(name)
            try Data(data).write(to: url)
        }

        try _save(assets.coreFPData,          name: "CoreFP")
        try _save(assets.commerceCoreData,    name: "CommerceCore")
        try _save(assets.commerceKitData,     name: "CommerceKit")
        try _save(assets.icxsData,            name: "icxs")
        try _save(assets.arm64CommerceData,   name: "arm64_CommerceKit")
        try _save(assets.arm64CoreFPData,     name: "arm64_CoreFP")
        try _save(assets.arm64CoreFPIcxsData, name: "arm64_CoreFP_icxs")

        let manifest = _CacheManifest(
            version: 1,
            date: Date(),
            files: [
                "CoreFP":            assets.coreFPData.count,
                "CommerceCore":      assets.commerceCoreData.count,
                "CommerceKit":       assets.commerceKitData.count,
                "icxs":              assets.icxsData.count,
                "arm64_CommerceKit": assets.arm64CommerceData.count,
                "arm64_CoreFP":      assets.arm64CoreFPData.count,
                "arm64_CoreFP_icxs": assets.arm64CoreFPIcxsData.count,
            ]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: cacheDir.appendingPathComponent(Self._manifestFileName))

        Logger.misc.info("SAP: Cached \(assets.totalSize) bytes of assets")
    }

    @MainActor
    private func _updateStatus(_ text: String, progress: Double) {
        self.statusText = text
        self.progress = progress
        LiveTask.update(Self._liveTaskID, progress: min(progress, 0.99), subtitle: text)
    }
}

import SWCompression

private extension Data {
    func _readBE_UInt64(at offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        var value: UInt64 = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { buf in
            copyBytes(to: buf, from: offset..<(offset + 8))
        }
        return UInt64(bigEndian: value)
    }
}
