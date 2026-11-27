//
//  CSAPHeapAllocator.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

final class CSAPHeapAllocator {

    enum AllocatorError: Error, Hashable, CustomStringConvertible {
        case outOfMemory(requested: UInt64, available: UInt64)
        case invalidAlignment
        case doubleFree(address: UInt64)

        var description: String {
            switch self {
            case .outOfMemory(let req, let avail):
                return "Heap OOM: requested 0x\(String(req, radix: 16)), available 0x\(String(avail, radix: 16))"
            case .invalidAlignment:
                return "Alignment must be a power of two"
            case .doubleFree(let addr):
                return "Double free at 0x\(String(addr, radix: 16))"
            }
        }
    }

    private struct FreeBlock: Comparable {
        let address: UInt64
        let size: UInt64

        static func < (lhs: FreeBlock, rhs: FreeBlock) -> Bool {
            lhs.address < rhs.address
        }
    }

    private let _base: UInt64
    private let _size: UInt64
    private let _alignment: UInt64

    private var _freeBlocks: [FreeBlock]

    private var _liveAllocations: [UInt64: UInt64] = [:]

    private(set) var highWaterMark: UInt64

    init(base: UInt64, size: UInt64, alignment: UInt64 = 16) {
        _base = base
        _size = size
        _alignment = alignment
        _freeBlocks = [FreeBlock(address: base, size: size)]
        highWaterMark = base
    }

    func allocate(_ size: UInt64) throws -> UInt64 {
        guard size > 0 else { return 0 }

        let alignedSize = align(size)

        guard let idx = _freeBlocks.firstIndex(where: { $0.size >= alignedSize }) else {
            let totalFree = _freeBlocks.reduce(UInt64(0)) { $0 + $1.size }
            throw AllocatorError.outOfMemory(requested: alignedSize, available: totalFree)
        }

        let block = _freeBlocks[idx]
        let address = block.address

        if block.size > alignedSize {
            _freeBlocks[idx] = FreeBlock(
                address: block.address + alignedSize,
                size: block.size - alignedSize
            )
        } else {
            _freeBlocks.remove(at: idx)
        }

        _liveAllocations[address] = alignedSize

        let endAddr = address + alignedSize
        if endAddr > highWaterMark {
            highWaterMark = endAddr
        }

        Logger.sapMachine.debug(
            "heap alloc 0x\(String(address, radix: 16)) size=0x\(String(alignedSize, radix: 16))"
        )

        return address
    }

    func free(_ address: UInt64) {
        guard address != 0 else { return }

        guard let size = _liveAllocations.removeValue(forKey: address) else {
            Logger.sapMachine.warning("heap free of unknown address 0x\(String(address, radix: 16))")
            return
        }

        insertFreeBlock(FreeBlock(address: address, size: size))

        Logger.sapMachine.debug(
            "heap free 0x\(String(address, radix: 16)) size=0x\(String(size, radix: 16))"
        )
    }

    func allocationSize(of address: UInt64) -> UInt64 {
        _liveAllocations[address] ?? 0
    }

    var usageSummary: String {
        let totalFree = _freeBlocks.reduce(UInt64(0)) { $0 + $1.size }
        let used = _size - totalFree
        return "Heap: \(used)/\(_size) bytes used (\(_liveAllocations.count) live allocations, hwm=0x\(String(highWaterMark, radix: 16)))"
    }

    private func align(_ size: UInt64) -> UInt64 {
        let mask = _alignment - 1
        return (size + mask) & ~mask
    }

    private func insertFreeBlock(_ block: FreeBlock) {
        let insertIdx = _freeBlocks.firstIndex(where: { $0.address > block.address })
            ?? _freeBlocks.endIndex

        _freeBlocks.insert(block, at: insertIdx)

        if insertIdx + 1 < _freeBlocks.count {
            let current = _freeBlocks[insertIdx]
            let next = _freeBlocks[insertIdx + 1]
            if current.address + current.size == next.address {
                _freeBlocks[insertIdx] = FreeBlock(
                    address: current.address,
                    size: current.size + next.size
                )
                _freeBlocks.remove(at: insertIdx + 1)
            }
        }

        if insertIdx > 0 {
            let prev = _freeBlocks[insertIdx - 1]
            let current = _freeBlocks[insertIdx]
            if prev.address + prev.size == current.address {
                _freeBlocks[insertIdx - 1] = FreeBlock(
                    address: prev.address,
                    size: prev.size + current.size
                )
                _freeBlocks.remove(at: insertIdx)
            }
        }
    }
}
