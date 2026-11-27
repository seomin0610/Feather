//
//  UnicornWrapper.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

final class UnicornEngineWrapper {

    typealias CodeHookCallback = @convention(c) (
        OpaquePointer?, UInt64, UInt32, UnsafeMutableRawPointer?
    ) -> Void

    typealias MemHookCallback = @convention(c) (
        OpaquePointer?, UInt32, UInt64, Int32, Int64, UnsafeMutableRawPointer?
    ) -> Bool

    let engine: OpaquePointer

    init(arch: Int32, mode: Int32) throws {
        var handle: OpaquePointer?
        let err = uc_open(uc_arch(rawValue: UInt32(bitPattern: arch)),
                          uc_mode(rawValue: UInt32(bitPattern: mode)),
                          &handle)
        guard err == UC_ERR_OK, let engine = handle else {
            throw UnicornEngineError.openFailed(errorCode: err.rawValue)
        }
        self.engine = engine
        Logger.sapMachine.debug("Unicorn engine opened (arch=\(arch), mode=\(mode))")
    }

    deinit {
        uc_close(engine)
        Logger.sapMachine.debug("Unicorn engine closed")
    }

    func memMap(address: UInt64, size: Int, perms: UInt32 = UnicornPerm.all) throws {
        let err = uc_mem_map(engine, address, UInt64(size), perms)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.memMap(address: address, size: UInt64(size), errorCode: err.rawValue)
        }
    }

    func memWrite(address: UInt64, bytes: [UInt8]) throws {
        try bytes.withUnsafeBufferPointer { buf in
            let err = uc_mem_write(engine, address, buf.baseAddress, UInt64(buf.count))
            guard err == UC_ERR_OK else {
                throw UnicornEngineError.memWrite(address: address, errorCode: err.rawValue)
            }
        }
    }

    func memWrite(address: UInt64, buffer: UnsafeRawPointer, size: Int) throws {
        let err = uc_mem_write(engine, address, buffer, UInt64(size))
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.memWrite(address: address, errorCode: err.rawValue)
        }
    }

    func memRead(address: UInt64, count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        let err = uc_mem_read(engine, address, &buffer, UInt64(count))
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.memRead(address: address, errorCode: err.rawValue)
        }
        return buffer
    }

    func regWrite(_ regID: Int32, value: UInt64) throws {
        var val = value
        let err = uc_reg_write(engine, regID, &val)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.regWrite(register: regID, errorCode: err.rawValue)
        }
    }

    func regRead(_ regID: Int32) throws -> UInt64 {
        var value: UInt64 = 0
        let err = uc_reg_read(engine, regID, &value)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.regRead(register: regID, errorCode: err.rawValue)
        }
        return value
    }

    func emuStart(begin: UInt64, until: UInt64 = 0, timeout: UInt64 = 0, count: Int = 0) throws {
        let err = uc_emu_start(engine, begin, until, timeout, count)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.emuStart(address: begin, errorCode: err.rawValue)
        }
    }

    func emuStop() throws {
        let err = uc_emu_stop(engine)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.emuStop(errorCode: err.rawValue)
        }
    }

    @discardableResult
    func hookAdd(
        type: Int32,
        callback: CodeHookCallback,
        userData: UnsafeMutableRawPointer?,
        begin: UInt64 = 1,
        end: UInt64 = 0
    ) throws -> Int {
        var hookHandle: uc_hook = 0
        let err = feather_uc_hook_add(
            engine, &hookHandle, type,
            unsafeBitCast(callback, to: UnsafeMutableRawPointer.self),
            userData, begin, end
        )
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.hookAdd(errorCode: err.rawValue)
        }
        return hookHandle
    }

    func hookDel(_ hookHandle: Int) throws {
        let err = uc_hook_del(engine, hookHandle)
        guard err == UC_ERR_OK else {
            throw UnicornEngineError.hookDel(errorCode: err.rawValue)
        }
    }
}

enum UnicornEngineError: Error, CustomStringConvertible {
    case openFailed(errorCode: UInt32)
    case memMap(address: UInt64, size: UInt64, errorCode: UInt32)
    case memWrite(address: UInt64, errorCode: UInt32)
    case memRead(address: UInt64, errorCode: UInt32)
    case regWrite(register: Int32, errorCode: UInt32)
    case regRead(register: Int32, errorCode: UInt32)
    case emuStart(address: UInt64, errorCode: UInt32)
    case emuStop(errorCode: UInt32)
    case hookAdd(errorCode: UInt32)
    case hookDel(errorCode: UInt32)

    var description: String {
        switch self {
        case .openFailed(let code):
            return "Failed to open Unicorn engine (error \(code))"
        case .memMap(let addr, let size, let code):
            return "Failed to map memory at 0x\(String(addr, radix: 16)), size 0x\(String(size, radix: 16)) (error \(code))"
        case .memWrite(let addr, let code):
            return "Failed to write memory at 0x\(String(addr, radix: 16)) (error \(code))"
        case .memRead(let addr, let code):
            return "Failed to read memory at 0x\(String(addr, radix: 16)) (error \(code))"
        case .regWrite(let reg, let code):
            return "Failed to write register \(reg) (error \(code))"
        case .regRead(let reg, let code):
            return "Failed to read register \(reg) (error \(code))"
        case .emuStart(let addr, let code):
            return "Emulation failed at 0x\(String(addr, radix: 16)) (error \(code))"
        case .emuStop(let code):
            return "Failed to stop emulation (error \(code))"
        case .hookAdd(let code):
            return "Failed to add hook (error \(code))"
        case .hookDel(let code):
            return "Failed to remove hook (error \(code))"
        }
    }

    static func errorName(_ code: UInt32) -> String {
        guard let err = UnicornError(rawValue: code) else {
            return "UNKNOWN(\(code))"
        }
        return String(describing: err)
    }
}