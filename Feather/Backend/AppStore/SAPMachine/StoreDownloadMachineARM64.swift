//
//  StoreDownloadMachineARM64.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

enum ARM64TraceGranularity: String, CaseIterable, Identifiable {
    case none
    case basic
    case detailed

    var id: String { rawValue }
}

struct StoreDownloadTraceContext {
    var executionTracer: ExecutionTracer
    var unsupportedImportLog: UnsupportedImportLog
    var shimNameByAddress: [UInt64: String]
}

final class IndirectCallTracer {
    struct CallSite {
        let callerAddress: UInt64
        let targetAddress: UInt64
        let count: Int
    }

    private var _sites: [UInt64: (target: UInt64, count: Int)] = [:]

    func record(callerAddress: UInt64, targetAddress: UInt64) {
        if let existing = _sites[callerAddress] {
            _sites[callerAddress] = (target: targetAddress, count: existing.count + 1)
        } else {
            _sites[callerAddress] = (target: targetAddress, count: 1)
        }
    }

    var sites: [CallSite] {
        _sites.map { CallSite(callerAddress: $0.key, targetAddress: $0.value.target, count: $0.value.count) }
    }
}

final class StoreDownloadMachineARM64 {

    enum MachineError: Error, CustomStringConvertible {
        case unicornError(String)
        case loadError(String)
        case shimError(String)
        case executionError(String)
        case symbolNotFound(String)
        case signingFailed(String)

        var description: String {
            switch self {
            case .unicornError(let d): return "ARM64 Unicorn error: \(d)"
            case .loadError(let d): return "ARM64 load error: \(d)"
            case .shimError(let d): return "ARM64 shim error: \(d)"
            case .executionError(let d): return "ARM64 execution error: \(d)"
            case .symbolNotFound(let n): return "ARM64 symbol not found: \(n)"
            case .signingFailed(let d): return "ARM64 signing failed: \(d)"
            }
        }
    }

    private static let cpuTypeARM64: UInt32 = 0x0100000C
    private static let storeDownloadBase: UInt64 = 0x1_0000_0000
    private static let coreFPBase: UInt64 = 0x2_0000_0000
    private static let shimBase: UInt64 = 0x8_0000_0000
    private static let shimRegionSize: UInt64 = 1024 * 1024
    private static let heapBase: UInt64 = 0x9_0000_0000
    private static let heapSize: UInt64 = 128 * 1024 * 1024
    private static let stackBase: UInt64 = 0xA_0000_0000
    private static let stackSize: UInt64 = 8 * 1024 * 1024
    private static let scratchBase: UInt64 = 0x7_0000_0000
    private static let scratchSize: UInt64 = 64 * 1024 * 1024

    private let _shim: UnicornHostShimARM64
    private let _heapAllocator: CSAPHeapAllocator
    private let _platformState: CSAPPlatformState
    private let _executionLock = NSLock()

    private var _scratchCursor: UInt64 = 0

    private var _kbSyncEntryAddress: UInt64 = 0
    private var _signEntryAddress: UInt64 = 0

    private var _globalContext: UInt32 = 0

    var executionTracer = ExecutionTracer()

    var unsupportedImportLog = UnsupportedImportLog()

    var shimNameByAddress: [UInt64: String] = [:]

    private var _traceContext: StoreDownloadTraceContext?
    private let _indirectCallTracer = IndirectCallTracer()

    init(
        storeDownloadData: [UInt8],
        coreFPData: [UInt8],
        icxsData: [UInt8],
        hardwareID: [UInt8],
        traceGranularity: ARM64TraceGranularity = .none
    ) throws {
        Logger.sapMachine.info("Initializing StoreDownloadMachineARM64")

        let engine = try UnicornEngineWrapper(
            arch: UnicornArch.arm64,
            mode: UnicornMode.littleEndian
        )

        try engine.memMap(address: Self.heapBase, size: Int(Self.heapSize), perms: UnicornPerm.read | UnicornPerm.write)
        _heapAllocator = CSAPHeapAllocator(base: Self.heapBase, size: Self.heapSize)

        try engine.memMap(address: Self.stackBase, size: Int(Self.stackSize), perms: UnicornPerm.read | UnicornPerm.write)

        try engine.memMap(address: Self.scratchBase, size: Int(Self.scratchSize), perms: UnicornPerm.read | UnicornPerm.write)

        _shim = try UnicornHostShimARM64(
            engine: engine,
            regionBase: Self.shimBase,
            regionSize: Self.shimRegionSize
        )

        _platformState = CSAPPlatformState()

        try CSAPMemoryShims.register(on: _shim, allocator: _heapAllocator)
        try CSAPPlatformShims.register(on: _shim, allocator: _heapAllocator, state: _platformState)

        try _loadFrameworks(
            storeDownloadData: storeDownloadData,
            coreFPData: coreFPData,
            icxsData: icxsData,
            hardwareID: hardwareID
        )

        for (name, addr) in _shim.addressByName {
            shimNameByAddress[addr] = name
        }

        try _shim.startIntercepting()

        if traceGranularity != .none {
            _traceContext = StoreDownloadTraceContext(
                executionTracer: executionTracer,
                unsupportedImportLog: unsupportedImportLog,
                shimNameByAddress: shimNameByAddress
            )

            if traceGranularity == .detailed {
                let selfPtr = Unmanaged.passUnretained(self).toOpaque()
                try engine.hookAdd(
                    type: UnicornHookType.code,
                    callback: Self._traceHook,
                    userData: selfPtr,
                    begin: 0x1_0000_0000,
                    end: 0x3_0000_0000
                )
            }
        }

        let stackTop = Self.stackBase + Self.stackSize - 0x100
        try engine.regWrite(UnicornARM64Reg.sp, value: stackTop)
        try engine.regWrite(UnicornARM64Reg.x29, value: stackTop)

        Logger.sapMachine.info("StoreDownloadMachineARM64 initialized")
    }

    private func _loadFrameworks(
        storeDownloadData: [UInt8],
        coreFPData: [UInt8],
        icxsData: [UInt8],
        hardwareID: [UInt8]
    ) throws {
        let sdImage = try MachOLoader.parse(storeDownloadData, preferredCPU: Self.cpuTypeARM64)
        try MachOLoader.load(sdImage, into: _shim.engineWrapper, at: Self.storeDownloadBase)
        for (name, offset) in sdImage.exports {
            _platformState.resolvedSymbols[name] = Self.storeDownloadBase + offset
        }

        let cfpImage = try MachOLoader.parse(coreFPData, preferredCPU: Self.cpuTypeARM64)
        try MachOLoader.load(cfpImage, into: _shim.engineWrapper, at: Self.coreFPBase)
        for (name, offset) in cfpImage.exports {
            _platformState.resolvedSymbols[name] = Self.coreFPBase + offset
        }

        if !icxsData.isEmpty {
            try _shim.engineWrapper.memWrite(address: Self.scratchBase, bytes: icxsData)
        }

        let hwIDOffset = Self.scratchBase + UInt64(icxsData.count + 16)
        try _shim.engineWrapper.memWrite(address: hwIDOffset, bytes: hardwareID)

        if let addr = sdImage.exportAddress(for: "_volumeStoreDownloadProduct") {
            _signEntryAddress = Self.storeDownloadBase + addr
        } else if let addr = cfpImage.exportAddress(for: "_Fc3vhtJDvr") {
            _signEntryAddress = Self.coreFPBase + addr
        } else {
            Logger.sapMachine.warning("No signing entry point found; signing will fail")
        }

        if let addr = cfpImage.exportAddress(for: "_SAPGenerateKBSync") {
            _kbSyncEntryAddress = Self.coreFPBase + addr
        }

        Logger.sapMachine.info(
            "ARM64 frameworks loaded: sign=0x\(String(self._signEntryAddress, radix: 16)) kbsync=0x\(String(self._kbSyncEntryAddress, radix: 16))"
        )
    }

    func volumeStoreDownloadProduct(request: [UInt8]) throws -> [UInt8] {
        guard _signEntryAddress != 0 else {
            throw MachineError.symbolNotFound("No signing entry point")
        }

        _executionLock.lock()
        defer { _executionLock.unlock() }

        _resetScratch()

        let requestAddr = try _scratchAllocate(UInt64(request.count))
        try _shim.writeBytes(request, at: requestAddr)

        let responsePtrAddr = try _scratchAllocate(8)
        let responseLenAddr = try _scratchAllocate(8)

        let status = try _invokeGuest(
            _signEntryAddress,
            args: [requestAddr, UInt64(request.count), responsePtrAddr, responseLenAddr]
        )

        guard status == 0 else {
            throw MachineError.signingFailed(
                "Sign returned status 0x\(String(status, radix: 16))"
            )
        }

        let responsePtrBytes = try _shim.readBytes(at: responsePtrAddr, count: 8)
        let responsePtr = responsePtrBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        let responseLenBytes = try _shim.readBytes(at: responseLenAddr, count: 8)
        let responseLen = responseLenBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        guard responsePtr != 0, responseLen > 0 else {
            throw MachineError.signingFailed("Sign returned empty response")
        }

        let response = try _shim.readBytes(at: responsePtr, count: Int(responseLen))
        Logger.sapMachine.info("volumeStoreDownloadProduct: signed \(request.count) -> \(response.count) bytes")

        return response
    }

    func generateKBSync(dsid: UInt64) throws -> [UInt8] {
        guard _kbSyncEntryAddress != 0 else {
            throw MachineError.symbolNotFound("_SAPGenerateKBSync")
        }

        _executionLock.lock()
        defer {
            _executionLock.unlock()
        }

        _resetScratch()

        let outPtrAddr = try _scratchAllocate(8)
        let outLenAddr = try _scratchAllocate(8)

        let status = try _invokeGuest(
            _kbSyncEntryAddress,
            args: [dsid, outPtrAddr, outLenAddr]
        )

        guard status == 0 else {
            throw MachineError.signingFailed(
                "KBSync returned status 0x\(String(status, radix: 16))"
            )
        }

        let outPtrBytes = try _shim.readBytes(at: outPtrAddr, count: 8)
        let outPtr = outPtrBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        let outLenBytes = try _shim.readBytes(at: outLenAddr, count: 8)
        let outLen = outLenBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        guard outPtr != 0, outLen > 0 else {
            throw MachineError.signingFailed("KBSync returned empty data")
        }

        let result = try _shim.readBytes(at: outPtr, count: Int(outLen))
        Logger.sapMachine.info("generateKBSync: \(result.count) bytes")

        return result
    }

    private func _invokeGuest(_ address: UInt64, args: [UInt64]) throws -> UInt64 {
        let engine = _shim.engineWrapper

        let argRegs = UnicornARM64Reg.argumentRegisters
        for (i, arg) in args.prefix(argRegs.count).enumerated() {
            try engine.regWrite(argRegs[i], value: arg)
        }

        let sentinelAddr = Self.shimBase
        try engine.regWrite(UnicornARM64Reg.x30, value: sentinelAddr)

        _shim.pendingError = nil

        try engine.emuStart(begin: address, until: sentinelAddr, timeout: 30_000_000)

        if let error = _shim.pendingError {
            let trace = executionTracer.formatted(symbolMap: shimNameByAddress)
            Logger.sapMachine.error("ARM64 guest execution failed. Trace: \(trace)")
            throw error
        }

        return try engine.regRead(UnicornARM64Reg.x0)
    }

    private func _scratchAllocate(_ size: UInt64) throws -> UInt64 {
        let aligned = (size + 15) & ~15
        guard _scratchCursor + aligned <= Self.scratchSize else {
            throw MachineError.executionError("Scratch region exhausted")
        }
        let addr = Self.scratchBase + _scratchCursor
        _scratchCursor += aligned
        return addr
    }

    private func _resetScratch() {
        _scratchCursor = 0
    }

    private static let _traceHook: UnicornEngineWrapper.CodeHookCallback = {
        (_, address, _, userData) in
        guard let userData else { return }
        let machine = Unmanaged<StoreDownloadMachineARM64>.fromOpaque(userData).takeUnretainedValue()
        machine.executionTracer.record(address)
    }
}

extension StoreDownloadMachineARM64: SAPMachineProtocol {

    func sign(_ data: [UInt8]) throws -> [UInt8] {
        try volumeStoreDownloadProduct(request: data)
    }
}
