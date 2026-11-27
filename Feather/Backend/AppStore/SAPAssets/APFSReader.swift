//
//  APFSReader.swift
//  Feather
//

import Foundation
import Compression
import OSLog

protocol APFSDevice {
    func read(offset: UInt64, size: Int) throws -> [UInt8]
    var totalSize: UInt64 { get }
}

final class DataAPFSDevice: APFSDevice {
    private let _data: Data

    var totalSize: UInt64 { UInt64(_data.count) }

    init(data: Data) {
        self._data = data
    }

    func read(offset: UInt64, size: Int) throws -> [UInt8] {
        let start = Int(offset)
        let end = start + size
        guard end <= _data.count else {
            throw APFSError.readOutOfBounds(offset: offset, size: size, total: UInt64(_data.count))
        }
        return [UInt8](_data[start..<end])
    }
}

final class FileAPFSDevice: APFSDevice {
    private let _handle: FileHandle
    let totalSize: UInt64

    init(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        self._handle = handle

        let end = handle.seekToEndOfFile()
        self.totalSize = end
    }

    func read(offset: UInt64, size: Int) throws -> [UInt8] {
        _handle.seek(toFileOffset: offset)
        guard let data = try _handle.read(upToCount: size) else {
            throw APFSError.readOutOfBounds(offset: offset, size: size, total: totalSize)
        }
        return [UInt8](data)
    }

    deinit {
        try? _handle.close()
    }
}

enum APFSError: LocalizedError {
    case invalidContainerSuperblock
    case invalidVolumeSuperblock
    case volumeNotFound
    case btreeNodeInvalid
    case fileNotFound(String)
    case readOutOfBounds(offset: UInt64, size: Int, total: UInt64)
    case decompressionFailed(String)
    case unsupportedCompressionType(UInt32)
    case invalidDMG

    var errorDescription: String? {
        switch self {
        case .invalidContainerSuperblock:    return "Invalid APFS container superblock (expected NXSB)"
        case .invalidVolumeSuperblock:       return "Invalid APFS volume superblock (expected APSB)"
        case .volumeNotFound:                return "No APFS volume found in container"
        case .btreeNodeInvalid:              return "Invalid APFS B-tree node"
        case .fileNotFound(let p):           return "File not found in APFS volume: \(p)"
        case .readOutOfBounds(let o, let s, let t):
            return "APFS read out of bounds: offset \(o), size \(s), total \(t)"
        case .decompressionFailed(let m):    return "APFS decompression failed: \(m)"
        case .unsupportedCompressionType(let t): return "Unsupported APFS compression type: \(t)"
        case .invalidDMG:                    return "Invalid or unsupported DMG format"
        }
    }
}

private enum APFSConstants {
    static let nxsbMagic: UInt32 = 0x4E585342
    static let apsbMagic: UInt32 = 0x41505342
    static let btreeNodeMagic: UInt32 = 0x42544E44

    static let objectTypeSuperblock: UInt32       = 0x01
    static let objectTypeOmap: UInt32             = 0x0B
    static let objectTypeBtree: UInt32            = 0x02
    static let objectTypeBtreeNode: UInt32        = 0x03
    static let objectTypeFSTree: UInt32           = 0x0E

    static let jDrecType: UInt8  = 9
    static let jInodeType: UInt8 = 3
    static let jExtentType: UInt8 = 8
    static let jXattrType: UInt8 = 4

    static let decmpfsMagic: UInt32 = 0x636D7066
    static let compressionZlib: UInt32 = 3
    static let compressionLZVN: UInt32 = 7
    static let compressionLZFSE: UInt32 = 11

    static let defaultBlockSize: UInt32 = 4096
}

final class APFSVolume {

    private let _device: APFSDevice
    private let _blockSize: UInt32
    private let _volumeBlockOffset: UInt64
    private let _fsTreeOid: UInt64
    private let _omapOid: UInt64

    private let _decodeLZFSE: ([UInt8]) -> [UInt8]
    private let _decodeLZVN: ([UInt8]) -> [UInt8]

    private var _omapCache: [UInt64: UInt64] = [:]

    static func open(
        device: APFSDevice,
        decodeLZFSE: @escaping ([UInt8]) -> [UInt8] = _defaultDecodeLZFSE,
        decodeLZVN: @escaping ([UInt8]) -> [UInt8] = _defaultDecodeLZVN
    ) async throws -> APFSVolume {
        let csb = try device.read(offset: 0, size: 4096)

        let magic = _readLE32(csb, at: 32)
        guard magic == APFSConstants.nxsbMagic else {
            throw APFSError.invalidContainerSuperblock
        }

        let blockSize = _readLE32(csb, at: 36)
        let realBlockSize = blockSize > 0 ? blockSize : APFSConstants.defaultBlockSize

        let omapPhysOid = _readLE64(csb, at: 160)
        let firstVolumeOid = _readLE64(csb, at: 184)

        guard firstVolumeOid != 0 else {
            throw APFSError.volumeNotFound
        }

        let bs = Int(realBlockSize)

        let omapBlock = try device.read(offset: omapPhysOid * UInt64(bs), size: bs)
        let omapTreeOid = _readLE64(omapBlock, at: 48)

        let volPhysBlock = try _resolveOmap(
            device: device,
            blockSize: bs,
            omapTreePhysOid: omapTreeOid,
            virtualOid: firstVolumeOid
        )

        let vsb = try device.read(offset: volPhysBlock * UInt64(bs), size: bs)
        let vsbMagic = _readLE32(vsb, at: 32)
        guard vsbMagic == APFSConstants.apsbMagic else {
            throw APFSError.invalidVolumeSuperblock
        }

        let volOmapOid  = _readLE64(vsb, at: 168)
        let fsTreeOid   = _readLE64(vsb, at: 176)

        return APFSVolume(
            device: device,
            blockSize: realBlockSize,
            volumeBlockOffset: volPhysBlock,
            fsTreeOid: fsTreeOid,
            omapOid: volOmapOid,
            decodeLZFSE: decodeLZFSE,
            decodeLZVN: decodeLZVN
        )
    }

    private init(
        device: APFSDevice,
        blockSize: UInt32,
        volumeBlockOffset: UInt64,
        fsTreeOid: UInt64,
        omapOid: UInt64,
        decodeLZFSE: @escaping ([UInt8]) -> [UInt8],
        decodeLZVN: @escaping ([UInt8]) -> [UInt8]
    ) {
        self._device = device
        self._blockSize = blockSize
        self._volumeBlockOffset = volumeBlockOffset
        self._fsTreeOid = fsTreeOid
        self._omapOid = omapOid
        self._decodeLZFSE = decodeLZFSE
        self._decodeLZVN = decodeLZVN
    }

    func extractFile(path: String) async throws -> [UInt8] {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else {
            throw APFSError.fileNotFound(path)
        }

        let bs = Int(_blockSize)
        let volOmapBlock = try _device.read(offset: _omapOid * UInt64(bs), size: bs)
        let volOmapTreeOid = Self._readLE64(volOmapBlock, at: 48)

        let fsTreePhysBlock = try Self._resolveOmap(
            device: _device,
            blockSize: bs,
            omapTreePhysOid: volOmapTreeOid,
            virtualOid: _fsTreeOid
        )

        var currentInodeId: UInt64 = 2

        for component in components {
            let found = try await _lookupDirEntry(
                fsTreePhysBlock: fsTreePhysBlock,
                parentInodeId: currentInodeId,
                name: component,
                volOmapTreeOid: volOmapTreeOid
            )
            currentInodeId = found
        }

        let data = try await _readFileData(
            fsTreePhysBlock: fsTreePhysBlock,
            inodeId: currentInodeId,
            volOmapTreeOid: volOmapTreeOid
        )

        return data
    }

    private func _lookupDirEntry(
        fsTreePhysBlock: UInt64,
        parentInodeId: UInt64,
        name: String,
        volOmapTreeOid: UInt64
    ) async throws -> UInt64 {
        let bs = Int(_blockSize)
        let nodeData = try _device.read(offset: fsTreePhysBlock * UInt64(bs), size: bs)

        let flags = Self._readLE16(nodeData, at: 32)
        let nkeys = Self._readLE32(nodeData, at: 36)
        let isLeaf = (flags & 0x0002) != 0
        let isFixed = (flags & 0x0004) != 0

        let tableSpaceOff = Int(Self._readLE16(nodeData, at: 40))
        let tableSpaceLen = Int(Self._readLE16(nodeData, at: 42))

        let tocStart = 56 + tableSpaceOff
        let keysStart = 56 + tableSpaceOff + tableSpaceLen

        for i in 0..<Int(nkeys) {
            let tocEntrySize = isFixed ? 4 : 8
            let tocOffset = tocStart + i * tocEntrySize

            guard tocOffset + tocEntrySize <= nodeData.count else { break }

            let keyOff: Int
            let valOff: Int

            if isFixed {
                keyOff = Int(Self._readLE16(nodeData, at: tocOffset))
                valOff = Int(Self._readLE16(nodeData, at: tocOffset + 2))
            } else {
                keyOff = Int(Self._readLE16(nodeData, at: tocOffset))
                _ = Int(Self._readLE16(nodeData, at: tocOffset + 2))
                valOff = Int(Self._readLE16(nodeData, at: tocOffset + 4))
                _ = Int(Self._readLE16(nodeData, at: tocOffset + 6))
            }

            let keyAbsOff = keysStart + keyOff
            guard keyAbsOff + 8 <= nodeData.count else { continue }

            let keyHeader = Self._readLE64(nodeData, at: keyAbsOff)
            let keyOid  = keyHeader & 0x0FFFFFFFFFFFFFFF
            let keyType = UInt8((keyHeader >> 60) & 0xF)

            if isLeaf {
                if keyType == APFSConstants.jDrecType && keyOid == parentInodeId {
                    let nameAndHash = Self._readLE32(nodeData, at: keyAbsOff + 8)
                    let nameLen = Int(nameAndHash & 0x3FF)
                    let nameStart = keyAbsOff + 12
                    let nameEnd = nameStart + nameLen

                    guard nameEnd <= nodeData.count else { continue }

                    var nameBytes = Array(nodeData[nameStart..<nameEnd])
                    if let nullIdx = nameBytes.firstIndex(of: 0) {
                        nameBytes = Array(nameBytes[..<nullIdx])
                    }

                    guard let entryName = String(bytes: nameBytes, encoding: .utf8) else { continue }

                    if entryName == name {
                        let valAbsOff: Int
                        if isLeaf {
                            valAbsOff = nodeData.count - valOff
                        } else {
                            valAbsOff = nodeData.count - valOff
                        }

                        guard valAbsOff >= 0 && valAbsOff + 8 <= nodeData.count else { continue }

                        let fileId = Self._readLE64(nodeData, at: valAbsOff)
                        return fileId
                    }
                }
            } else {
                let childValAbsOff = nodeData.count - valOff
                guard childValAbsOff >= 0 && childValAbsOff + 8 <= nodeData.count else { continue }
                let childOid = Self._readLE64(nodeData, at: childValAbsOff)

                if let childPhys = try? Self._resolveOmap(
                    device: _device,
                    blockSize: bs,
                    omapTreePhysOid: volOmapTreeOid,
                    virtualOid: childOid
                ) {
                    if let result = try? await _lookupDirEntryInSubtree(
                        physBlock: childPhys,
                        parentInodeId: parentInodeId,
                        name: name,
                        volOmapTreeOid: volOmapTreeOid
                    ) {
                        return result
                    }
                }
            }
        }

        throw APFSError.fileNotFound(name)
    }

    private func _lookupDirEntryInSubtree(
        physBlock: UInt64,
        parentInodeId: UInt64,
        name: String,
        volOmapTreeOid: UInt64
    ) async throws -> UInt64 {
        return try await _lookupDirEntry(
            fsTreePhysBlock: physBlock,
            parentInodeId: parentInodeId,
            name: name,
            volOmapTreeOid: volOmapTreeOid
        )
    }

    private func _readFileData(
        fsTreePhysBlock: UInt64,
        inodeId: UInt64,
        volOmapTreeOid: UInt64
    ) async throws -> [UInt8] {
        let bs = Int(_blockSize)
        let nodeData = try _device.read(offset: fsTreePhysBlock * UInt64(bs), size: bs)

        let flags = Self._readLE16(nodeData, at: 32)
        let nkeys = Self._readLE32(nodeData, at: 36)
        let isLeaf = (flags & 0x0002) != 0
        let isFixed = (flags & 0x0004) != 0

        let tableSpaceOff = Int(Self._readLE16(nodeData, at: 40))
        let tableSpaceLen = Int(Self._readLE16(nodeData, at: 42))
        let tocStart = 56 + tableSpaceOff
        let keysStart = 56 + tableSpaceOff + tableSpaceLen

        var extents: [(logicalOffset: UInt64, physBlock: UInt64, length: UInt64)] = []
        var compressedData: [UInt8]? = nil
        var compressionType: UInt32 = 0
        var uncompressedSize: UInt64 = 0

        for i in 0..<Int(nkeys) {
            let tocEntrySize = isFixed ? 4 : 8
            let tocOffset = tocStart + i * tocEntrySize
            guard tocOffset + tocEntrySize <= nodeData.count else { break }

            let keyOff: Int
            let valOff: Int
            var valLen: Int = 0

            if isFixed {
                keyOff = Int(Self._readLE16(nodeData, at: tocOffset))
                valOff = Int(Self._readLE16(nodeData, at: tocOffset + 2))
            } else {
                keyOff = Int(Self._readLE16(nodeData, at: tocOffset))
                _ = Int(Self._readLE16(nodeData, at: tocOffset + 2))
                valOff = Int(Self._readLE16(nodeData, at: tocOffset + 4))
                valLen = Int(Self._readLE16(nodeData, at: tocOffset + 6))
            }

            let keyAbsOff = keysStart + keyOff
            guard keyAbsOff + 8 <= nodeData.count else { continue }

            let keyHeader = Self._readLE64(nodeData, at: keyAbsOff)
            let keyOid  = keyHeader & 0x0FFFFFFFFFFFFFFF
            let keyType = UInt8((keyHeader >> 60) & 0xF)

            if isLeaf {
                if keyOid == inodeId && keyType == APFSConstants.jExtentType {
                    let valAbsOff = nodeData.count - valOff
                    guard valAbsOff >= 0 && valAbsOff + 16 <= nodeData.count else { continue }

                    let logicalOffset = keyAbsOff + 8 < nodeData.count
                        ? Self._readLE64(nodeData, at: keyAbsOff + 8)
                        : 0

                    let physBlock = Self._readLE64(nodeData, at: valAbsOff)
                    let extentLen = Self._readLE64(nodeData, at: valAbsOff + 8)

                    extents.append((logicalOffset, physBlock, extentLen))
                }

                if keyOid == inodeId && keyType == APFSConstants.jXattrType {
                    let xattrNameLen = Int(Self._readLE16(nodeData, at: keyAbsOff + 8))
                    let xattrNameStart = keyAbsOff + 10
                    guard xattrNameStart + xattrNameLen <= nodeData.count else { continue }

                    var xattrNameBytes = Array(nodeData[xattrNameStart..<(xattrNameStart + xattrNameLen)])
                    if let nullIdx = xattrNameBytes.firstIndex(of: 0) {
                        xattrNameBytes = Array(xattrNameBytes[..<nullIdx])
                    }
                    let xattrName = String(bytes: xattrNameBytes, encoding: .utf8) ?? ""

                    if xattrName == "com.apple.decmpfs" || xattrName == "com.apple.ResourceFork" {
                        let valAbsOff = nodeData.count - valOff
                        guard valAbsOff >= 0 && valAbsOff + valLen <= nodeData.count else { continue }

                        let xattrFlags = Self._readLE16(nodeData, at: valAbsOff)
                        let _ = xattrFlags
                        let xattrDataLen = Int(Self._readLE16(nodeData, at: valAbsOff + 2))
                        let xattrDataStart = valAbsOff + 4

                        guard xattrDataStart + xattrDataLen <= nodeData.count else { continue }
                        let xattrData = Array(nodeData[xattrDataStart..<(xattrDataStart + xattrDataLen)])

                        if xattrName == "com.apple.decmpfs" && xattrData.count >= 16 {
                            let decmpMagic = _readLE32FromArray(xattrData, at: 0)
                            if decmpMagic == APFSConstants.decmpfsMagic {
                                compressionType = _readLE32FromArray(xattrData, at: 4)
                                uncompressedSize = _readLE64FromArray(xattrData, at: 8)

                                if xattrData.count > 16 {
                                    compressedData = Array(xattrData[16...])
                                }
                            }
                        }
                    }
                }
            } else {
                let childValAbsOff = nodeData.count - valOff
                guard childValAbsOff >= 0 && childValAbsOff + 8 <= nodeData.count else { continue }
                let childOid = Self._readLE64(nodeData, at: childValAbsOff)

                if let childPhys = try? Self._resolveOmap(
                    device: _device,
                    blockSize: bs,
                    omapTreePhysOid: volOmapTreeOid,
                    virtualOid: childOid
                ) {
                    let childData = try await _readFileData(
                        fsTreePhysBlock: childPhys,
                        inodeId: inodeId,
                        volOmapTreeOid: volOmapTreeOid
                    )
                    if !childData.isEmpty {
                        return childData
                    }
                }
            }
        }

        if let compressed = compressedData, compressionType != 0 {
            return try _decompress(
                data: compressed,
                type: compressionType,
                uncompressedSize: uncompressedSize
            )
        }

        guard !extents.isEmpty else {
            throw APFSError.fileNotFound("inode \(inodeId)")
        }

        let sorted = extents.sorted { $0.logicalOffset < $1.logicalOffset }

        var result: [UInt8] = []
        for extent in sorted {
            let extentData = try _device.read(
                offset: extent.physBlock * UInt64(bs),
                size: Int(extent.length)
            )
            result.append(contentsOf: extentData)
        }

        return result
    }

    private func _decompress(data: [UInt8], type: UInt32, uncompressedSize: UInt64) throws -> [UInt8] {
        switch type {
        case APFSConstants.compressionZlib, APFSConstants.compressionZlib + 1:
            let result = Self._compressionFrameworkDecode(data, algorithm: COMPRESSION_ZLIB)
            if result.isEmpty && uncompressedSize > 0 {
                throw APFSError.decompressionFailed("zlib")
            }
            return result

        case APFSConstants.compressionLZVN, APFSConstants.compressionLZVN + 1:
            let result = _decodeLZVN(data)
            if result.isEmpty && uncompressedSize > 0 {
                throw APFSError.decompressionFailed("LZVN")
            }
            return result

        case APFSConstants.compressionLZFSE, APFSConstants.compressionLZFSE + 1:
            let result = _decodeLZFSE(data)
            if result.isEmpty && uncompressedSize > 0 {
                throw APFSError.decompressionFailed("LZFSE")
            }
            return result

        default:
            throw APFSError.unsupportedCompressionType(type)
        }
    }

    private static func _resolveOmap(
        device: APFSDevice,
        blockSize: Int,
        omapTreePhysOid: UInt64,
        virtualOid: UInt64
    ) throws -> UInt64 {
        let nodeData = try device.read(offset: omapTreePhysOid * UInt64(blockSize), size: blockSize)

        let flags = _readLE16(nodeData, at: 32)
        let nkeys = _readLE32(nodeData, at: 36)
        let isLeaf = (flags & 0x0002) != 0
        let isFixed = (flags & 0x0004) != 0

        let tableSpaceOff = Int(_readLE16(nodeData, at: 40))
        let tableSpaceLen = Int(_readLE16(nodeData, at: 42))
        let tocStart = 56 + tableSpaceOff
        let keysStart = 56 + tableSpaceOff + tableSpaceLen

        for i in 0..<Int(nkeys) {
            let tocEntrySize = isFixed ? 4 : 8
            let tocOffset = tocStart + i * tocEntrySize
            guard tocOffset + tocEntrySize <= nodeData.count else { break }

            let keyOff: Int
            let valOff: Int

            if isFixed {
                keyOff = Int(_readLE16(nodeData, at: tocOffset))
                valOff = Int(_readLE16(nodeData, at: tocOffset + 2))
            } else {
                keyOff = Int(_readLE16(nodeData, at: tocOffset))
                valOff = Int(_readLE16(nodeData, at: tocOffset + 4))
            }

            let keyAbsOff = keysStart + keyOff
            guard keyAbsOff + 16 <= nodeData.count else { continue }

            let oid = _readLE64(nodeData, at: keyAbsOff)

            if isLeaf {
                if oid == virtualOid {
                    let valAbsOff = nodeData.count - valOff
                    guard valAbsOff >= 0 && valAbsOff + 16 <= nodeData.count else { continue }
                    let paddr = _readLE64(nodeData, at: valAbsOff + 8)
                    return paddr
                }
            } else {
                let childValAbsOff = nodeData.count - valOff
                guard childValAbsOff >= 0 && childValAbsOff + 8 <= nodeData.count else { continue }

                let childPaddr = _readLE64(nodeData, at: childValAbsOff)
                if let result = try? _resolveOmap(
                    device: device,
                    blockSize: blockSize,
                    omapTreePhysOid: childPaddr,
                    virtualOid: virtualOid
                ) {
                    return result
                }
            }
        }

        throw APFSError.fileNotFound("omap entry for OID \(virtualOid)")
    }

    static func _defaultDecodeLZFSE(_ src: [UInt8]) -> [UInt8] {
        return _compressionFrameworkDecode(src, algorithm: COMPRESSION_LZFSE)
    }

    static func _defaultDecodeLZVN(_ src: [UInt8]) -> [UInt8] {
        return _compressionFrameworkDecode(src, algorithm: compression_algorithm(rawValue: 0x900))
    }

    private static func _compressionFrameworkDecode(_ src: [UInt8], algorithm: compression_algorithm) -> [UInt8] {
        var dstSize = max(src.count * 4, 65536)
        var dst = [UInt8](repeating: 0, count: dstSize)

        let decodedSize = src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                compression_decode_buffer(
                    dstBuf.baseAddress!, dstSize,
                    srcBuf.baseAddress!, src.count,
                    nil,
                    algorithm
                )
            }
        }

        if decodedSize == 0 || decodedSize == dstSize {
            dstSize = src.count * 16
            dst = [UInt8](repeating: 0, count: dstSize)

            let retrySize = src.withUnsafeBufferPointer { srcBuf in
                dst.withUnsafeMutableBufferPointer { dstBuf in
                    compression_decode_buffer(
                        dstBuf.baseAddress!, dstSize,
                        srcBuf.baseAddress!, src.count,
                        nil,
                        algorithm
                    )
                }
            }

            if retrySize == 0 { return [] }
            return Array(dst[..<retrySize])
        }

        return Array(dst[..<decodedSize])
    }

    private static func _readLE16(_ buf: [UInt8], at offset: Int) -> UInt16 {
        guard offset + 2 <= buf.count else { return 0 }
        return UInt16(buf[offset]) | (UInt16(buf[offset + 1]) << 8)
    }

    private static func _readLE32(_ buf: [UInt8], at offset: Int) -> UInt32 {
        guard offset + 4 <= buf.count else { return 0 }
        return UInt32(buf[offset])
            | (UInt32(buf[offset + 1]) << 8)
            | (UInt32(buf[offset + 2]) << 16)
            | (UInt32(buf[offset + 3]) << 24)
    }

    private static func _readLE64(_ buf: [UInt8], at offset: Int) -> UInt64 {
        guard offset + 8 <= buf.count else { return 0 }
        return UInt64(buf[offset])
            | (UInt64(buf[offset + 1]) << 8)
            | (UInt64(buf[offset + 2]) << 16)
            | (UInt64(buf[offset + 3]) << 24)
            | (UInt64(buf[offset + 4]) << 32)
            | (UInt64(buf[offset + 5]) << 40)
            | (UInt64(buf[offset + 6]) << 48)
            | (UInt64(buf[offset + 7]) << 56)
    }

    private func _readLE32FromArray(_ buf: [UInt8], at offset: Int) -> UInt32 {
        Self._readLE32(buf, at: offset)
    }

    private func _readLE64FromArray(_ buf: [UInt8], at offset: Int) -> UInt64 {
        Self._readLE64(buf, at: offset)
    }
}

