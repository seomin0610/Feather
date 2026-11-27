//
//  CSAPMachine.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

final class CSAPMachine {

    enum MachineError: Error, CustomStringConvertible {
        case unicornError(String)
        case loadError(String)
        case shimError(String)
        case executionError(String)
        case symbolNotFound(String)
        case sessionError(String)

        var description: String {
            switch self {
            case .unicornError(let detail): return "Unicorn error: \(detail)"
            case .loadError(let detail): return "Load error: \(detail)"
            case .shimError(let detail): return "Shim error: \(detail)"
            case .executionError(let detail): return "Execution error: \(detail)"
            case .symbolNotFound(let name): return "Symbol not found: \(name)"
            case .sessionError(let detail): return "SAP session error: \(detail)"
            }
        }

        static func unicornErrorName(_ code: UInt32) -> String {
            UnicornEngineError.errorName(code)
        }
    }

    private static let coreFPBase: UInt64 = 0x1_0000_0000
    private static let scratchBase: UInt64 = 0x7_0000_0000
    private static let scratchSize: UInt64 = 64 * 1024 * 1024
    private static let shimBase: UInt64 = 0x8_0000_0000
    private static let shimRegionSize: UInt64 = 1024 * 1024
    private static let heapBase: UInt64 = 0x9_0000_0000
    private static let heapSize: UInt64 = 128 * 1024 * 1024
    private static let stackBase: UInt64 = 0xA_0000_0000
    private static let stackSize: UInt64 = 8 * 1024 * 1024

    private let _shim: UnicornHostShim
    private let _allocator: CSAPHeapAllocator
    private let _platformState: CSAPPlatformState
    private let _executionLock = NSLock()

    private var _entryPoints: (
        initialize: UInt64,
        exchange: UInt64,
        sign: UInt64,
        teardown: UInt64,
        dispose: UInt64
    )?

    var executionTracer = ExecutionTracer()

    init(
        coreFPData: [UInt8],
        commerceCoreData: [UInt8],
        commerceKitData: [UInt8],
        icxsData: [UInt8]
    ) throws {
        Logger.sapMachine.info("Initializing CSAPMachine (x86_64 mode)")

        let engine = try UnicornEngineWrapper(
            arch: UnicornArch.x86,
            mode: UnicornMode.mode64
        )

        try engine.memMap(
            address: Self.heapBase,
            size: Int(Self.heapSize),
            perms: UnicornPerm.read | UnicornPerm.write
        )
        _allocator = CSAPHeapAllocator(base: Self.heapBase, size: Self.heapSize)

        try engine.memMap(
            address: Self.stackBase,
            size: Int(Self.stackSize),
            perms: UnicornPerm.read | UnicornPerm.write
        )

        try engine.memMap(
            address: Self.scratchBase,
            size: Int(Self.scratchSize),
            perms: UnicornPerm.read | UnicornPerm.write
        )

        _shim = try UnicornHostShim(
            engine: engine,
            regionBase: Self.shimBase,
            regionSize: Self.shimRegionSize
        )

        _platformState = CSAPPlatformState()

        try CSAPMemoryShims.register(on: _shim, allocator: _allocator)
        try CSAPPlatformShims.register(on: _shim, allocator: _allocator, state: _platformState)

        try _loadFrameworks(
            coreFPData: coreFPData,
            commerceCoreData: commerceCoreData,
            commerceKitData: commerceKitData,
            icxsData: icxsData
        )

        try _shim.startIntercepting()

        let stackTop = Self.stackBase + Self.stackSize - 0x100
        try engine.regWrite(UnicornX86Reg.rsp, value: stackTop)
        try engine.regWrite(UnicornX86Reg.rbp, value: stackTop)

        Logger.sapMachine.info("CSAPMachine initialized successfully")
    }

    private func _loadFrameworks(
        coreFPData: [UInt8],
        commerceCoreData: [UInt8],
        commerceKitData: [UInt8],
        icxsData: [UInt8]
    ) throws {
        func resolve(_ name: String, in image: MachOLoader.ParsedImage, imageBase: UInt64, argCount: Int) throws -> UInt64 {
            guard let offset = image.exportAddress(for: name) else {
                throw MachineError.symbolNotFound(name)
            }
            let address = imageBase + offset

            try _shim.register(name: name) { [weak self] shim, args in
                guard let self else { return 0 }
                return try self._invokeGuest(address, args: args)
            }

            return address
        }

        let coreFPImage = try MachOLoader.parse(coreFPData, preferredCPU: MachOLoader.cpuTypeX86_64)

        try MachOLoader.load(coreFPImage, into: _shim.engineWrapper, at: Self.coreFPBase)

        for (name, offset) in coreFPImage.exports {
            _platformState.resolvedSymbols[name] = Self.coreFPBase + offset
        }

        let commerceCoreBase = Self.coreFPBase + coreFPImage.imageSize
        let commerceCoreImage = try MachOLoader.parse(commerceCoreData, preferredCPU: MachOLoader.cpuTypeX86_64)
        try MachOLoader.load(commerceCoreImage, into: _shim.engineWrapper, at: commerceCoreBase)
        for (name, offset) in commerceCoreImage.exports {
            _platformState.resolvedSymbols[name] = commerceCoreBase + offset
        }

        let commerceKitBase = commerceCoreBase + commerceCoreImage.imageSize
        let commerceKitImage = try MachOLoader.parse(commerceKitData, preferredCPU: MachOLoader.cpuTypeX86_64)
        try MachOLoader.load(commerceKitImage, into: _shim.engineWrapper, at: commerceKitBase)
        for (name, offset) in commerceKitImage.exports {
            _platformState.resolvedSymbols[name] = commerceKitBase + offset
        }

        if !icxsData.isEmpty {
            try _shim.engineWrapper.memWrite(address: Self.scratchBase, bytes: icxsData)
        }

        let initAddr = try resolve("_WIn9UJ86JKdV4dM", in: coreFPImage, imageBase: Self.coreFPBase, argCount: 8)
        let exchangeAddr = try resolve("_YlCJ3lg", in: coreFPImage, imageBase: Self.coreFPBase, argCount: 7)
        let signAddr = try resolve("_X46O5IeS", in: coreFPImage, imageBase: Self.coreFPBase, argCount: 3)
        let teardownAddr = try resolve("_dku592fbFAj", in: coreFPImage, imageBase: Self.coreFPBase, argCount: 1)
        let disposeAddr = try resolve("_lxpgvVMLd0S7uRl", in: coreFPImage, imageBase: Self.coreFPBase, argCount: 1)

        _entryPoints = (
            initialize: initAddr,
            exchange: exchangeAddr,
            sign: signAddr,
            teardown: teardownAddr,
            dispose: disposeAddr
        )

        Logger.sapMachine.info("SAP entry points resolved: init=0x\(String(initAddr, radix: 16)), exchange=0x\(String(exchangeAddr, radix: 16)), sign=0x\(String(signAddr, radix: 16))")
    }

    func initializeSession(hardwareID: [UInt8]) throws -> UInt64 {
        guard let entryPoints = _entryPoints else {
            throw MachineError.sessionError("Entry points not resolved")
        }

        _executionLock.lock()
        defer { _executionLock.unlock() }

        let hwIDAddr = try _allocator.allocate(UInt64(hardwareID.count))
        try _shim.writeBytes(hardwareID, at: hwIDAddr)

        let result = try _invokeGuest(
            entryPoints.initialize,
            args: [hwIDAddr, UInt64(hardwareID.count)]
        )

        try Self._checkStatus(result)

        Logger.sapMachine.info("SAP session initialized, context=0x\(String(result, radix: 16))")
        return result
    }

    func execute(function: String, arguments: [UInt64]) throws -> UInt64 {
        guard let addr = _platformState.resolvedSymbols[function]
                ?? _shim.addressByName[function] else {
            throw MachineError.symbolNotFound(function)
        }

        _executionLock.lock()
        defer { _executionLock.unlock() }

        return try _invokeGuest(addr, args: arguments)
    }

    private func _invokeGuest(_ address: UInt64, args: [UInt64]) throws -> UInt64 {
        let engine = _shim.engineWrapper

        let argRegs = UnicornX86Reg.argumentRegisters
        for (i, arg) in args.prefix(argRegs.count).enumerated() {
            try engine.regWrite(argRegs[i], value: arg)
        }

        let sentinelAddr = Self.shimBase
        let rsp = try engine.regRead(UnicornX86Reg.rsp)
        let newRsp = rsp - 8
        try engine.regWrite(UnicornX86Reg.rsp, value: newRsp)
        try engine.memWrite(address: newRsp, bytes: CSAPPlatformShims._le64(sentinelAddr))

        _shim.pendingError = nil

        try engine.emuStart(begin: address, until: sentinelAddr, timeout: 30_000_000)

        if let error = _shim.pendingError {
            let trace = executionTracer.formatted()
            Logger.sapMachine.error("Guest execution failed. Trace: \(trace)")
            throw error
        }

        let result = try engine.regRead(UnicornX86Reg.rax)

        try engine.regWrite(UnicornX86Reg.rsp, value: rsp)

        return result
    }

    static func mapAndWrite(_ engine: OpaquePointer, base: UInt64, bytes: [UInt8]) throws {
        let alignedBase = base & ~0xFFF
        let alignedEnd = (base + UInt64(bytes.count) + 0xFFF) & ~0xFFF
        let size = Int(alignedEnd - alignedBase)

        let mapErr = uc_mem_map(engine, alignedBase, UInt64(size), UnicornPerm.all)
        if mapErr != UC_ERR_OK && mapErr.rawValue != UnicornError.map.rawValue {
            throw MachineError.unicornError(
                "mem_map failed at 0x\(String(alignedBase, radix: 16)): \(UnicornEngineError.errorName(mapErr.rawValue))"
            )
        }

        try bytes.withUnsafeBufferPointer { buf in
            let writeErr = uc_mem_write(engine, base, buf.baseAddress, UInt64(buf.count))
            guard writeErr == UC_ERR_OK else {
                throw MachineError.unicornError(
                    "mem_write failed at 0x\(String(base, radix: 16)): \(UnicornEngineError.errorName(writeErr.rawValue))"
                )
            }
        }
    }

    private static func _checkStatus(_ status: UInt64) throws {
        guard status != 0 else { return }

        throw MachineError.sessionError(
            "SAP function returned status 0x\(String(status, radix: 16))"
        )
    }
}

extension CSAPMachine: SAPMachineProtocol {

    func sign(_ data: [UInt8]) throws -> [UInt8] {
        guard let entryPoints = _entryPoints else {
            throw MachineError.sessionError("Entry points not resolved")
        }

        _executionLock.lock()
        defer { _executionLock.unlock() }

        let dataAddr = try _allocator.allocate(UInt64(data.count))
        try _shim.writeBytes(data, at: dataAddr)

        let responsePtrAddr = try _allocator.allocate(8)
        let responseLenAddr = try _allocator.allocate(8)

        let status = try _invokeGuest(
            entryPoints.sign,
            args: [dataAddr, UInt64(data.count), responsePtrAddr, responseLenAddr]
        )

        guard status == 0 else {
            throw MachineError.sessionError(
                "SAPSign returned status 0x\(String(status, radix: 16))"
            )
        }

        let responsePtrBytes = try _shim.readBytes(at: responsePtrAddr, count: 8)
        let responsePtr = responsePtrBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        let responseLenBytes = try _shim.readBytes(at: responseLenAddr, count: 8)
        let responseLen = responseLenBytes.withUnsafeBytes { $0.load(as: UInt64.self) }

        guard responsePtr != 0, responseLen > 0 else {
            throw MachineError.sessionError("SAPSign returned empty response")
        }

        let response = try _shim.readBytes(at: responsePtr, count: Int(responseLen))
        Logger.sapMachine.info("sign: signed \(data.count) -> \(response.count) bytes")

        return response
    }
}

