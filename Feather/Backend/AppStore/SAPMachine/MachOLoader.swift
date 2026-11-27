//
//  MachOLoader.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import MachO
import OSLog

enum MachOLoader {

    struct ParsedImage {
        let segments: [Segment]
        let exports: [String: UInt64]
        let entryPoint: UInt64?
        let imageSize: UInt64
        let slide: UInt64

        func exportAddress(for name: String) -> UInt64? {
            exports[name]
        }
    }

    struct Segment {
        let name: String
        let vmaddr: UInt64
        let vmsize: UInt64
        let fileoff: UInt64
        let filesize: UInt64
        let maxprot: UInt32
        let initprot: UInt32
        let data: [UInt8]
    }

    enum LoaderError: Error, CustomStringConvertible {
        case invalidMagic
        case noMatchingSlice(cpuType: UInt32)
        case truncatedData
        case segmentOutOfBounds(name: String)
        case exportTrieCorrupt
        case unsupportedBindOpcode(UInt8)
        case engineWriteFailed(segment: String, address: UInt64)

        var description: String {
            switch self {
            case .invalidMagic:
                return "Invalid Mach-O magic number"
            case .noMatchingSlice(let cpu):
                return "No slice found for CPU type 0x\(String(cpu, radix: 16))"
            case .truncatedData:
                return "Mach-O data is truncated"
            case .segmentOutOfBounds(let name):
                return "Segment \(name) extends beyond file data"
            case .exportTrieCorrupt:
                return "Export trie is corrupt or unreadable"
            case .unsupportedBindOpcode(let op):
                return "Unsupported bind opcode 0x\(String(op, radix: 16))"
            case .engineWriteFailed(let seg, let addr):
                return "Failed to write segment \(seg) at 0x\(String(addr, radix: 16))"
            }
        }
    }

    static let cpuTypeARM64: UInt32 = 0x0100000C
    static let cpuTypeX86_64: UInt32 = 0x01000007

    static func parse(_ data: [UInt8], preferredCPU: UInt32 = cpuTypeARM64) throws -> ParsedImage {
        guard data.count >= 4 else {
            throw LoaderError.truncatedData
        }

        let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }

        let sliceData: [UInt8]
        switch magic {
        case FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64:
            sliceData = try extractSlice(from: data, cpuType: preferredCPU)
        case MH_MAGIC_64, MH_CIGAM_64:
            sliceData = data
        default:
            throw LoaderError.invalidMagic
        }

        return try parseMachO64(sliceData)
    }

    static func load(_ image: ParsedImage, into engine: UnicornEngineWrapper, at base: UInt64) throws {
        for segment in image.segments {
            guard !segment.data.isEmpty else { continue }

            let loadAddr = base + segment.vmaddr

            let alignedAddr = loadAddr & ~0xFFF
            let alignedEnd = (loadAddr + segment.vmsize + 0xFFF) & ~0xFFF
            let mappedSize = Int(alignedEnd - alignedAddr)

            do {
                try engine.memMap(
                    address: alignedAddr,
                    size: mappedSize,
                    perms: unicornPermsFromMachO(segment.initprot)
                )
            } catch {
                Logger.sapMachine.debug("memMap overlap at 0x\(String(alignedAddr, radix: 16)): \(error.localizedDescription)")
            }

            do {
                try engine.memWrite(address: loadAddr, bytes: segment.data)
            } catch {
                throw LoaderError.engineWriteFailed(segment: segment.name, address: loadAddr)
            }

            Logger.sapMachine.debug(
                "Loaded segment \(segment.name) at 0x\(String(loadAddr, radix: 16)) (\(segment.data.count) bytes, vm=0x\(String(segment.vmsize, radix: 16)))"
            )
        }
    }

    private static func extractSlice(from data: [UInt8], cpuType: UInt32) throws -> [UInt8] {
        guard data.count >= MemoryLayout<fat_header>.size else {
            throw LoaderError.truncatedData
        }

        return try data.withUnsafeBytes { raw in
            let magic = raw.load(as: UInt32.self)
            let swap = (magic == FAT_CIGAM || magic == FAT_CIGAM_64)
            let is64 = (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64)

            let nfat: UInt32 = {
                let n = raw.load(fromByteOffset: 4, as: UInt32.self)
                return swap ? n.byteSwapped : n
            }()

            var offset = MemoryLayout<fat_header>.size

            for _ in 0..<nfat {
                if is64 {
                    guard offset + MemoryLayout<fat_arch_64>.size <= data.count else {
                        throw LoaderError.truncatedData
                    }
                    let arch = raw.load(fromByteOffset: offset, as: fat_arch_64.self)
                    let cpu = swap ? UInt32(bitPattern: arch.cputype).byteSwapped : UInt32(bitPattern: arch.cputype)
                    let archOffset = swap ? UInt64(arch.offset).byteSwapped : UInt64(arch.offset)
                    let archSize = swap ? UInt64(arch.size).byteSwapped : UInt64(arch.size)

                    if cpu == cpuType {
                        let start = Int(archOffset)
                        let end = start + Int(archSize)
                        guard end <= data.count else { throw LoaderError.truncatedData }
                        return Array(data[start..<end])
                    }
                    offset += MemoryLayout<fat_arch_64>.size
                } else {
                    guard offset + MemoryLayout<fat_arch>.size <= data.count else {
                        throw LoaderError.truncatedData
                    }
                    let arch = raw.load(fromByteOffset: offset, as: fat_arch.self)
                    let cpu = swap ? UInt32(bitPattern: arch.cputype).byteSwapped : UInt32(bitPattern: arch.cputype)
                    let archOffset = swap ? arch.offset.byteSwapped : arch.offset
                    let archSize = swap ? arch.size.byteSwapped : arch.size

                    if cpu == cpuType {
                        let start = Int(archOffset)
                        let end = start + Int(archSize)
                        guard end <= data.count else { throw LoaderError.truncatedData }
                        return Array(data[start..<end])
                    }
                    offset += MemoryLayout<fat_arch>.size
                }
            }

            throw LoaderError.noMatchingSlice(cpuType: cpuType)
        }
    }

    private static func parseMachO64(_ data: [UInt8]) throws -> ParsedImage {
        guard data.count >= MemoryLayout<mach_header_64>.size else {
            throw LoaderError.truncatedData
        }

        let header: mach_header_64 = data.withUnsafeBytes {
            $0.load(as: mach_header_64.self)
        }

        guard header.magic == MH_MAGIC_64 else {
            throw LoaderError.invalidMagic
        }

        var segments = [Segment]()
        var exports = [String: UInt64]()
        var entryPoint: UInt64?
        var linkeditSegment: Segment?
        var dyldInfoCmd: (rebaseOff: UInt32, rebaseSize: UInt32,
                          bindOff: UInt32, bindSize: UInt32,
                          exportOff: UInt32, exportSize: UInt32)?
        var exportTrieCmd: (dataoff: UInt32, datasize: UInt32)?

        var cmdOffset = MemoryLayout<mach_header_64>.size

        for _ in 0..<header.ncmds {
            guard cmdOffset + MemoryLayout<load_command>.size <= data.count else {
                throw LoaderError.truncatedData
            }

            let cmd: load_command = data.withUnsafeBytes {
                $0.load(fromByteOffset: cmdOffset, as: load_command.self)
            }

            switch cmd.cmd {
            case UInt32(LC_SEGMENT_64):
                let seg = try parseSegment64(data: data, offset: cmdOffset)
                segments.append(seg)
                if seg.name == SEG_LINKEDIT {
                    linkeditSegment = seg
                }

            case UInt32(LC_DYLD_INFO_ONLY), UInt32(LC_DYLD_INFO):
                let info: dyld_info_command = data.withUnsafeBytes {
                    $0.load(fromByteOffset: cmdOffset, as: dyld_info_command.self)
                }
                dyldInfoCmd = (
                    rebaseOff: info.rebase_off, rebaseSize: info.rebase_size,
                    bindOff: info.bind_off, bindSize: info.bind_size,
                    exportOff: info.export_off, exportSize: info.export_size
                )

            case UInt32(LC_DYLD_EXPORTS_TRIE):
                let ldc: linkedit_data_command = data.withUnsafeBytes {
                    $0.load(fromByteOffset: cmdOffset, as: linkedit_data_command.self)
                }
                exportTrieCmd = (dataoff: ldc.dataoff, datasize: ldc.datasize)

            case UInt32(LC_MAIN):
                let main: entry_point_command = data.withUnsafeBytes {
                    $0.load(fromByteOffset: cmdOffset, as: entry_point_command.self)
                }
                entryPoint = main.entryoff

            default:
                break
            }

            cmdOffset += Int(cmd.cmdsize)
        }

        if let dyldInfo = dyldInfoCmd, dyldInfo.exportSize > 0 {
            let trieStart = Int(dyldInfo.exportOff)
            let trieEnd = trieStart + Int(dyldInfo.exportSize)
            if trieEnd <= data.count {
                let trieData = Array(data[trieStart..<trieEnd])
                exports = parseExportTrie(trieData)
            }
        } else if let exportTrie = exportTrieCmd, exportTrie.datasize > 0 {
            let trieStart = Int(exportTrie.dataoff)
            let trieEnd = trieStart + Int(exportTrie.datasize)
            if trieEnd <= data.count {
                let trieData = Array(data[trieStart..<trieEnd])
                exports = parseExportTrie(trieData)
            }
        }

        var maxAddr: UInt64 = 0
        for seg in segments {
            let end = seg.vmaddr + seg.vmsize
            if end > maxAddr { maxAddr = end }
        }

        return ParsedImage(
            segments: segments,
            exports: exports,
            entryPoint: entryPoint,
            imageSize: maxAddr,
            slide: 0
        )
    }

    private static func parseSegment64(data: [UInt8], offset: Int) throws -> Segment {
        guard offset + MemoryLayout<segment_command_64>.size <= data.count else {
            throw LoaderError.truncatedData
        }

        let seg: segment_command_64 = data.withUnsafeBytes {
            $0.load(fromByteOffset: offset, as: segment_command_64.self)
        }

        let name = withUnsafeBytes(of: seg.segname) { raw in
            let bytes = raw.bindMemory(to: CChar.self)
            return String(cString: bytes.baseAddress!)
        }

        let fileoff = Int(seg.fileoff)
        let filesize = Int(seg.filesize)

        let segData: [UInt8]
        if filesize > 0 && fileoff + filesize <= data.count {
            segData = Array(data[fileoff..<(fileoff + filesize)])
        } else if filesize > 0 {
            throw LoaderError.segmentOutOfBounds(name: name)
        } else {
            segData = []
        }

        return Segment(
            name: name,
            vmaddr: seg.vmaddr,
            vmsize: seg.vmsize,
            fileoff: UInt64(fileoff),
            filesize: UInt64(filesize),
            maxprot: UInt32(bitPattern: seg.maxprot),
            initprot: UInt32(bitPattern: seg.initprot),
            data: segData
        )
    }

    static func parseExportTrie(_ data: [UInt8]) -> [String: UInt64] {
        var result = [String: UInt64]()
        guard !data.isEmpty else { return result }

        func walkNode(offset: Int, prefix: String) {
            guard offset < data.count else { return }
            var cursor = offset

            let (termSize, termSizeLen) = readULEB128(data, offset: cursor)
            cursor += termSizeLen

            if termSize > 0 {
                let (flags, flagsLen) = readULEB128(data, offset: cursor)
                let flagsCursor = cursor + flagsLen

                if flags & 0x08 == 0 {
                    let (address, _) = readULEB128(data, offset: flagsCursor)
                    result[prefix] = address
                }
                cursor = offset + termSizeLen + Int(termSize)
            }

            guard cursor < data.count else { return }

            let childCount = Int(data[cursor])
            cursor += 1

            for _ in 0..<childCount {
                var label = ""
                while cursor < data.count && data[cursor] != 0 {
                    label.append(Character(UnicodeScalar(data[cursor])))
                    cursor += 1
                }
                cursor += 1

                let (childOffset, childLen) = readULEB128(data, offset: cursor)
                cursor += childLen

                walkNode(offset: Int(childOffset), prefix: prefix + label)
            }
        }

        walkNode(offset: 0, prefix: "")
        return result
    }

    static func readULEB128(_ data: [UInt8], offset: Int) -> (UInt64, Int) {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var index = offset

        while index < data.count {
            let byte = UInt64(data[index])
            result |= (byte & 0x7F) << shift
            index += 1
            if byte & 0x80 == 0 { break }
            shift += 7
        }

        return (result, index - offset)
    }

    static func readSLEB128(_ data: [UInt8], offset: Int) -> (Int64, Int) {
        var result: Int64 = 0
        var shift: Int64 = 0
        var index = offset
        var byte: UInt8 = 0

        repeat {
            guard index < data.count else { break }
            byte = data[index]
            result |= Int64(byte & 0x7F) << shift
            shift += 7
            index += 1
        } while byte & 0x80 != 0

        if shift < 64 && (byte & 0x40) != 0 {
            result |= -(1 << shift)
        }

        return (result, index - offset)
    }

    private static func unicornPermsFromMachO(_ prot: UInt32) -> UInt32 {
        var perms: UInt32 = 0
        if prot & UInt32(VM_PROT_READ) != 0 { perms |= UnicornPerm.read }
        if prot & UInt32(VM_PROT_WRITE) != 0 { perms |= UnicornPerm.write }
        if prot & UInt32(VM_PROT_EXECUTE) != 0 { perms |= UnicornPerm.exec }
        return perms == 0 ? UnicornPerm.all : perms
    }
}
