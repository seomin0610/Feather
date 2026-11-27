//
//  CSAPPlatformShims.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

enum CSAPPlatformShims {

    enum PlatformError: Error, CustomStringConvertible {
        case registrationFailed(String)
        case unsupportedSysctl(String)
        case symbolNotFound(library: String, symbol: String)
        case cfObjectNotFound(handle: UInt64)

        var description: String {
            switch self {
            case .registrationFailed(let detail):
                return "Platform shim registration failed: \(detail)"
            case .unsupportedSysctl(let name):
                return "Unsupported sysctl: \(name)"
            case .symbolNotFound(let lib, let sym):
                return "Symbol not found: \(lib):\(sym)"
            case .cfObjectNotFound(let handle):
                return "CF object not found for handle 0x\(String(handle, radix: 16))"
            }
        }
    }

    static func register(
        on shim: UnicornHostShim,
        allocator: CSAPHeapAllocator,
        state: CSAPPlatformState
    ) throws {
        func add(_ names: [String], _ handler: @escaping UnicornHostShim.ShimFunction) throws {
            try shim.register(names: names, function: handler)
        }

        try add(["_sysctl"]) { _, args in
            return 0
        }

        try add(["_sysctlbyname"]) { s, args in
            let name = try s.readCString(at: args[0])
            let oldp = args[1]
            let oldlenp = args[2]

            let identity = state.sysctlIdentity

            func writeStringResult(_ value: String) throws {
                let bytes = Array(value.utf8) + [0]
                if oldp != 0 {
                    try s.writeBytes(bytes, at: oldp)
                }
                if oldlenp != 0 {
                    try s.writeBytes(_le64(UInt64(bytes.count)), at: oldlenp)
                }
            }

            func writeUInt64Result(_ value: UInt64) throws {
                if oldp != 0 {
                    try s.writeBytes(_le64(value), at: oldp)
                }
                if oldlenp != 0 {
                    try s.writeBytes(_le64(8), at: oldlenp)
                }
            }

            switch name {
            case "hw.model":
                try writeStringResult(identity.hwModel)
            case "kern.osproductversion":
                try writeStringResult(identity.osProductVersion)
            case "kern.osversion":
                try writeStringResult(identity.osBuildVersion)
            case "kern.ostype":
                try writeStringResult(identity.kernOSType)
            case "kern.osrelease":
                try writeStringResult(identity.kernOSRelease)
            case "hw.machine":
                try writeStringResult(identity.hwMachine)
            case "hw.memsize":
                try writeUInt64Result(identity.hwMemSize)
            default:
                Logger.sapMachine.debug("sysctlbyname stub: \(name)")
            }

            return 0
        }

        try add(["_dlopen"]) { s, args in
            let path = try s.readCString(at: args[0])
            let name = (path as NSString).lastPathComponent
            Logger.sapMachine.debug("dlopen: \(name)")
            return state.dlopenHandle(for: name)
        }

        try add(["_dlsym"]) { s, args in
            let symbol = try s.readCString(at: args[1])
            if let addr = shim.addressByName[symbol] {
                return addr
            }
            if let addr = state.resolvedSymbols[symbol] {
                return addr
            }
            Logger.sapMachine.debug("dlsym miss: \(symbol)")
            return 0
        }

        try add(["_dlclose"]) { _, _ in
            return 0
        }

        try add(["_dlerror"]) { _, _ in
            return 0
        }

        try add(["_CFStringCreateWithCString"]) { s, args in
            let cString = try s.readCString(at: args[1])
            return state.createCFString(cString)
        }

        try add(["_CFStringGetCString"]) { s, args in
            let handle = args[0]
            let buffer = args[1]
            let bufSize = Int(args[2])

            guard let str = state.getCFString(handle) else {
                return 0
            }
            var bytes = Array(str.utf8)
            if bytes.count >= bufSize { bytes = Array(bytes.prefix(bufSize - 1)) }
            bytes.append(0)
            try s.writeBytes(bytes, at: buffer)
            return 1
        }

        try add(["_CFStringGetLength"]) { _, args in
            guard let str = state.getCFString(args[0]) else { return 0 }
            return UInt64(str.utf16.count)
        }

        try add(["_CFStringGetCStringPtr"]) { _, _ in
            return 0
        }

        try add(["_CFRelease"]) { _, args in
            state.releaseCFObject(args[0])
            return 0
        }

        try add(["_CFRetain"]) { _, args in
            return args[0]
        }

        try add(["_CFDataCreate"]) { s, args in
            let length = Int(args[2])
            let bytes = length > 0 ? try s.readBytes(at: args[1], count: length) : []
            return state.createCFData(bytes)
        }

        try add(["_CFDataGetBytePtr"]) { s, args in
            guard let data = state.getCFData(args[0]) else { return 0 }
            let ptr = try allocator.allocate(UInt64(data.count))
            try s.writeBytes(data, at: ptr)
            return ptr
        }

        try add(["_CFDataGetLength"]) { _, args in
            return UInt64(state.getCFData(args[0])?.count ?? 0)
        }

        try add(["_dispatch_once", "dispatch_once_f"]) { s, args in
            let predicate = args[0]
            if state.dispatchOnceCheck(predicate) {
                Logger.sapMachine.debug("dispatch_once at predicate 0x\(String(predicate, radix: 16))")
            }
            return 0
        }

        try add(["_pthread_once"]) { s, args in
            let control = args[0]
            if state.pthreadOnceCheck(control) {
                Logger.sapMachine.debug("pthread_once at control 0x\(String(control, radix: 16))")
            }
            return 0
        }

        try add(["_pthread_mutex_init"]) { _, _ in return 0 }
        try add(["_pthread_mutex_lock"]) { _, _ in return 0 }
        try add(["_pthread_mutex_unlock"]) { _, _ in return 0 }
        try add(["_pthread_mutex_destroy"]) { _, _ in return 0 }

        try add(["_pthread_rwlock_init"]) { _, _ in return 0 }
        try add(["_pthread_rwlock_rdlock"]) { _, _ in return 0 }
        try add(["_pthread_rwlock_wrlock"]) { _, _ in return 0 }
        try add(["_pthread_rwlock_unlock"]) { _, _ in return 0 }

        try add(["_NSLog"]) { s, args in
            let fmt = try s.readCString(at: args[0])
            Logger.sapMachine.info("NSLog (emulated): \(fmt)")
            return 0
        }

        try add(["_mach_task_self", "_mach_task_self_"]) { _, _ in
            return 0x0103
        }
        try add(["_mach_host_self"]) { _, _ in
            return 0x0203
        }

        try add(["_mach_port_deallocate"]) { _, _ in
            return 0
        }

        try add(["_host_info"]) { _, _ in
            return 0
        }

        try add(["_objc_msgSend"]) { s, args in
            let selAddr = args[1]
            let selName = try s.readCString(at: selAddr)
            Logger.sapMachine.debug("objc_msgSend stub: sel=\(selName)")
            return 0
        }

        try add(["_abort", "__abort"]) { s, _ in
            s.pendingError = PlatformError.registrationFailed("Emulated code called abort()")
            try s.engineWrapper.emuStop()
            return 0
        }
        try add(["_exit", "__exit"]) { s, _ in
            try s.engineWrapper.emuStop()
            return 0
        }

        Logger.sapMachine.debug("Platform shims registered (\(shim.addressByName.count) symbols total)")
    }

    static func register(
        on shim: UnicornHostShimARM64,
        allocator: CSAPHeapAllocator,
        state: CSAPPlatformState
    ) throws {
        func add(_ names: [String], _ handler: @escaping UnicornHostShimARM64.ShimFunction) throws {
            try shim.register(names: names, function: handler)
        }

        try add(["_sysctl"]) { _, _ in return 0 }

        try add(["_sysctlbyname"]) { s, args in
            let name = try s.readCString(at: args[0])
            let oldp = args[1]
            let oldlenp = args[2]
            let identity = state.sysctlIdentity

            func writeStr(_ value: String) throws {
                let bytes = Array(value.utf8) + [0]
                if oldp != 0 { try s.writeBytes(bytes, at: oldp) }
                if oldlenp != 0 { try s.writeBytes(_le64(UInt64(bytes.count)), at: oldlenp) }
            }
            func writeU64(_ value: UInt64) throws {
                if oldp != 0 { try s.writeBytes(_le64(value), at: oldp) }
                if oldlenp != 0 { try s.writeBytes(_le64(8), at: oldlenp) }
            }

            switch name {
            case "hw.model": try writeStr(identity.hwModel)
            case "kern.osproductversion": try writeStr(identity.osProductVersion)
            case "kern.osversion": try writeStr(identity.osBuildVersion)
            case "kern.ostype": try writeStr(identity.kernOSType)
            case "kern.osrelease": try writeStr(identity.kernOSRelease)
            case "hw.machine": try writeStr(identity.hwMachine)
            case "hw.memsize": try writeU64(identity.hwMemSize)
            default:
                Logger.sapMachine.debug("sysctlbyname stub (arm64): \(name)")
            }
            return 0
        }

        try add(["_dlopen"]) { s, args in
            let path = try s.readCString(at: args[0])
            let name = (path as NSString).lastPathComponent
            return state.dlopenHandle(for: name)
        }
        try add(["_dlsym"]) { s, args in
            let symbol = try s.readCString(at: args[1])
            return shim.addressByName[symbol] ?? state.resolvedSymbols[symbol] ?? 0
        }
        try add(["_dlclose"]) { _, _ in return 0 }
        try add(["_dlerror"]) { _, _ in return 0 }

        try add(["_CFStringCreateWithCString"]) { s, args in
            let str = try s.readCString(at: args[1])
            return state.createCFString(str)
        }
        try add(["_CFStringGetCString"]) { s, args in
            guard let str = state.getCFString(args[0]) else { return 0 }
            var bytes = Array(str.utf8)
            let bufSize = Int(args[2])
            if bytes.count >= bufSize { bytes = Array(bytes.prefix(bufSize - 1)) }
            bytes.append(0)
            try s.writeBytes(bytes, at: args[1])
            return 1
        }
        try add(["_CFStringGetLength"]) { _, args in
            UInt64(state.getCFString(args[0])?.utf16.count ?? 0)
        }
        try add(["_CFStringGetCStringPtr"]) { _, _ in return 0 }

        try add(["_CFRelease"]) { _, args in state.releaseCFObject(args[0]); return 0 }
        try add(["_CFRetain"]) { _, args in return args[0] }

        try add(["_CFDataCreate"]) { s, args in
            let len = Int(args[2])
            let bytes = len > 0 ? try s.readBytes(at: args[1], count: len) : []
            return state.createCFData(bytes)
        }
        try add(["_CFDataGetBytePtr"]) { s, args in
            guard let data = state.getCFData(args[0]) else { return 0 }
            let ptr = try allocator.allocate(UInt64(data.count))
            try s.writeBytes(data, at: ptr)
            return ptr
        }
        try add(["_CFDataGetLength"]) { _, args in
            UInt64(state.getCFData(args[0])?.count ?? 0)
        }

        try add(["_dispatch_once", "dispatch_once_f"]) { _, args in
            _ = state.dispatchOnceCheck(args[0])
            return 0
        }

        try add(["_pthread_once"]) { _, args in
            _ = state.pthreadOnceCheck(args[0])
            return 0
        }

        try add(["_pthread_mutex_init"]) { _, _ in 0 }
        try add(["_pthread_mutex_lock"]) { _, _ in 0 }
        try add(["_pthread_mutex_unlock"]) { _, _ in 0 }
        try add(["_pthread_mutex_destroy"]) { _, _ in 0 }

        try add(["_NSLog"]) { s, args in
            let fmt = try s.readCString(at: args[0])
            Logger.sapMachine.info("NSLog (arm64 emulated): \(fmt)")
            return 0
        }

        try add(["_mach_task_self", "_mach_task_self_"]) { _, _ in 0x0103 }
        try add(["_mach_host_self"]) { _, _ in 0x0203 }
        try add(["_mach_port_deallocate"]) { _, _ in 0 }
        try add(["_host_info"]) { _, _ in 0 }

        try add(["_objc_msgSend"]) { s, args in
            let selName = try s.readCString(at: args[1])
            Logger.sapMachine.debug("objc_msgSend stub (arm64): sel=\(selName)")
            return 0
        }

        try add(["_abort", "__abort"]) { s, _ in
            s.pendingError = PlatformError.registrationFailed("Emulated code called abort()")
            try s.engineWrapper.emuStop()
            return 0
        }
        try add(["_exit", "__exit"]) { s, _ in
            try s.engineWrapper.emuStop()
            return 0
        }

        Logger.sapMachine.debug("ARM64 platform shims registered (\(shim.addressByName.count) symbols total)")
    }

    static func _le32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    static func _le64(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    static func _le32ToUInt32(_ bytes: [UInt8]) -> UInt32 {
        precondition(bytes.count >= 4)
        return bytes.withUnsafeBytes { $0.load(as: UInt32.self) }
    }

    static func _le64ToUInt64(_ bytes: [UInt8]) -> UInt64 {
        precondition(bytes.count >= 8)
        return bytes.withUnsafeBytes { $0.load(as: UInt64.self) }
    }
}
