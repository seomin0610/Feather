//
//  UnicornHostShimARM64.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

final class UnicornHostShimARM64 {

    typealias ShimFunction = (UnicornHostShimARM64, [UInt64]) throws -> UInt64

    enum ShimError: Error, CustomStringConvertible {
        case shimRegionFull
        case hookInstallFailed(String)
        case engineError(String)

        var description: String {
            switch self {
            case .shimRegionFull:
                return "ARM64 shim trampoline region exhausted"
            case .hookInstallFailed(let detail):
                return "Failed to install ARM64 shim hook: \(detail)"
            case .engineError(let detail):
                return "Unicorn engine error in ARM64 shim: \(detail)"
            }
        }
    }

    let engineWrapper: UnicornEngineWrapper

    var engine: OpaquePointer { engineWrapper.engine }

    var addressByName: [String: UInt64] = [:]

    var pendingError: Error?

    private let _regionBase: UInt64
    private let _regionSize: UInt64
    private static let _slotSize: UInt64 = 4
    private var _nextSlotOffset: UInt64 = 0

    private var _functionsByAddress: [UInt64: ShimFunction] = [:]
    private var _hook: Int = 0

    init(engine: UnicornEngineWrapper, regionBase: UInt64, regionSize: UInt64) throws {
        self.engineWrapper = engine
        _regionBase = regionBase
        _regionSize = regionSize

        try engine.memMap(
            address: regionBase,
            size: Int(regionSize),
            perms: UnicornPerm.read | UnicornPerm.exec
        )

        var brkFill = [UInt8](repeating: 0, count: Int(regionSize))
        let brkInstr: [UInt8] = [0x00, 0x00, 0x20, 0xD4]
        for i in stride(from: 0, to: brkFill.count, by: 4) {
            let remaining = min(4, brkFill.count - i)
            for j in 0..<remaining {
                brkFill[i + j] = brkInstr[j]
            }
        }
        try engine.memWrite(address: regionBase, bytes: brkFill)

        Logger.sapMachine.debug(
            "ARM64 shim region at 0x\(String(regionBase, radix: 16)) size=0x\(String(regionSize, radix: 16))"
        )
    }

    @discardableResult
    func register(name: String, function: @escaping ShimFunction) throws -> UInt64 {
        guard _nextSlotOffset + Self._slotSize <= _regionSize else {
            throw ShimError.shimRegionFull
        }

        let address = _regionBase + _nextSlotOffset
        _nextSlotOffset += Self._slotSize

        _functionsByAddress[address] = function
        addressByName[name] = address

        return address
    }

    @discardableResult
    func register(names: [String], function: @escaping ShimFunction) throws -> UInt64 {
        let address = try register(name: names[0], function: function)
        for name in names.dropFirst() {
            addressByName[name] = address
        }
        return address
    }

    func startIntercepting() throws {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        _hook = try engineWrapper.hookAdd(
            type: UnicornHookType.code,
            callback: Self._dispatchTrampoline,
            userData: selfPtr,
            begin: _regionBase,
            end: _regionBase + _regionSize - 1
        )

        Logger.sapMachine.debug(
            "ARM64 shim intercepting (\(self._functionsByAddress.count) functions registered)"
        )
    }

    private static let _dispatchTrampoline: UnicornEngineWrapper.CodeHookCallback = {
        (engine, address, size, userData) in
        guard let userData else { return }
        let shim = Unmanaged<UnicornHostShimARM64>.fromOpaque(userData).takeUnretainedValue()
        shim._handleHit(engine: engine!, address: address)
    }

    private func _handleHit(engine: OpaquePointer, address: UInt64) {
        guard let handler = _functionsByAddress[address] else {
            Logger.sapMachine.warning(
                "ARM64 shim hit unknown address 0x\(String(address, radix: 16))"
            )
            return
        }

        do {
            let args = try _readArgumentRegisters()
            let result = try handler(self, args)

            try engineWrapper.regWrite(UnicornARM64Reg.x0, value: result)

            let lr = try engineWrapper.regRead(UnicornARM64Reg.x30)
            try engineWrapper.regWrite(UnicornARM64Reg.pc, value: lr)

        } catch {
            pendingError = error
            Logger.sapMachine.error(
                "ARM64 shim error at 0x\(String(address, radix: 16)): \(error.localizedDescription)"
            )
            do {
                try engineWrapper.emuStop()
            } catch {
                Logger.sapMachine.error("Failed to stop emulation after ARM64 shim error")
            }
        }
    }

    private func _readArgumentRegisters() throws -> [UInt64] {
        try UnicornARM64Reg.argumentRegisters.map { reg in
            try engineWrapper.regRead(reg)
        }
    }

    func readBytes(at address: UInt64, count: Int) throws -> [UInt8] {
        try engineWrapper.memRead(address: address, count: count)
    }

    func writeBytes(_ bytes: [UInt8], at address: UInt64) throws {
        try engineWrapper.memWrite(address: address, bytes: bytes)
    }

    func readRegister(_ reg: Int32) throws -> UInt64 {
        try engineWrapper.regRead(reg)
    }

    func writeRegister(_ reg: Int32, value: UInt64) throws {
        try engineWrapper.regWrite(reg, value: value)
    }

    func readCString(at address: UInt64, maxLength: Int = 1024) throws -> String {
        guard address != 0 else { return "" }
        let bytes = try engineWrapper.memRead(address: address, count: maxLength)
        guard let nullIdx = bytes.firstIndex(of: 0) else {
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
        return String(bytes: bytes[0..<nullIdx], encoding: .utf8) ?? ""
    }
}
