//
//  CSAPMemoryShims.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

enum CSAPMemoryShims {

    enum MemoryShimError: Error, CustomStringConvertible {
        case registrationFailed(String)
        case invalidArgument(function: String, detail: String)

        var description: String {
            switch self {
            case .registrationFailed(let detail):
                return "Memory shim registration failed: \(detail)"
            case .invalidArgument(let fn, let detail):
                return "Invalid argument to \(fn): \(detail)"
            }
        }
    }

    static func register(on shim: UnicornHostShim, allocator: CSAPHeapAllocator) throws {
        func add(_ names: [String], _ handler: @escaping UnicornHostShim.ShimFunction) throws {
            try shim.register(names: names, function: handler)
        }

        try add(["_malloc"]) { s, args in
            let size = args[0]
            return try allocator.allocate(size)
        }

        try add(["_free"]) { _, args in
            allocator.free(args[0])
            return 0
        }

        try add(["_calloc"]) { s, args in
            let count = args[0]
            let size = args[1]
            let totalSize = count &* size
            let ptr = try allocator.allocate(totalSize)
            let zeros = [UInt8](repeating: 0, count: Int(totalSize))
            try s.writeBytes(zeros, at: ptr)
            return ptr
        }

        try add(["_realloc"]) { s, args in
            let oldPtr = args[0]
            let newSize = args[1]

            if oldPtr == 0 {
                return try allocator.allocate(newSize)
            }
            if newSize == 0 {
                allocator.free(oldPtr)
                return 0
            }

            let oldSize = allocator.allocationSize(of: oldPtr)
            let newPtr = try allocator.allocate(newSize)

            let copySize = min(oldSize, newSize)
            if copySize > 0 {
                let data = try s.readBytes(at: oldPtr, count: Int(copySize))
                try s.writeBytes(data, at: newPtr)
            }

            allocator.free(oldPtr)
            return newPtr
        }

        try add(["_memcpy", "_memmove"]) { s, args in
            let dst = args[0]
            let src = args[1]
            let count = args[2]
            if count > 0 {
                let data = try s.readBytes(at: src, count: Int(count))
                try s.writeBytes(data, at: dst)
            }
            return dst
        }

        try add(["_memset"]) { s, args in
            let dst = args[0]
            let byte = UInt8(truncatingIfNeeded: args[1])
            let count = args[2]
            if count > 0 {
                let fill = [UInt8](repeating: byte, count: Int(count))
                try s.writeBytes(fill, at: dst)
            }
            return dst
        }

        try add(["_bzero", "__bzero"]) { s, args in
            let dst = args[0]
            let count = args[1]
            if count > 0 {
                let zeros = [UInt8](repeating: 0, count: Int(count))
                try s.writeBytes(zeros, at: dst)
            }
            return 0
        }

        // bcopy is (src, dst, len), the reverse of memcpy
        try add(["_bcopy"]) { s, args in
            let src = args[0]
            let dst = args[1]
            let count = args[2]
            if count > 0 {
                let data = try s.readBytes(at: src, count: Int(count))
                try s.writeBytes(data, at: dst)
            }
            return 0
        }

        try add(["_memcmp"]) { s, args in
            let ptr1 = args[0]
            let ptr2 = args[1]
            let count = args[2]
            guard count > 0 else { return 0 }
            let buf1 = try s.readBytes(at: ptr1, count: Int(count))
            let buf2 = try s.readBytes(at: ptr2, count: Int(count))
            return Self._signedComparisonResult(buf1, buf2)
        }

        try add(["_strlen"]) { s, args in
            let str = args[0]
            guard str != 0 else { return 0 }
            var offset: UInt64 = 0
            let chunkSize = 256
            while true {
                let chunk = try s.readBytes(at: str + offset, count: chunkSize)
                if let nullIdx = chunk.firstIndex(of: 0) {
                    return offset + UInt64(nullIdx)
                }
                offset += UInt64(chunkSize)
            }
        }

        try add(["_strcmp"]) { s, args in
            let str1 = try s.readCString(at: args[0])
            let str2 = try s.readCString(at: args[1])
            if str1 < str2 { return UInt64(bitPattern: -1) }
            if str1 > str2 { return 1 }
            return 0
        }

        try add(["_strncmp"]) { s, args in
            let str1 = try s.readCString(at: args[0], maxLength: Int(args[2]))
            let str2 = try s.readCString(at: args[1], maxLength: Int(args[2]))
            let s1 = String(str1.prefix(Int(args[2])))
            let s2 = String(str2.prefix(Int(args[2])))
            if s1 < s2 { return UInt64(bitPattern: -1) }
            if s1 > s2 { return 1 }
            return 0
        }

        try add(["_strcpy"]) { s, args in
            let dst = args[0]
            let srcStr = try s.readCString(at: args[1])
            var bytes = Array(srcStr.utf8)
            bytes.append(0)
            try s.writeBytes(bytes, at: dst)
            return dst
        }

        try add(["_strdup"]) { s, args in
            let str = try s.readCString(at: args[0])
            var bytes = Array(str.utf8)
            bytes.append(0)
            let ptr = try allocator.allocate(UInt64(bytes.count))
            try s.writeBytes(bytes, at: ptr)
            return ptr
        }

        Logger.sapMachine.debug("Memory shims registered (\(shim.addressByName.count) symbols)")
    }

    static func register(on shim: UnicornHostShimARM64, allocator: CSAPHeapAllocator) throws {
        func add(_ names: [String], _ handler: @escaping UnicornHostShimARM64.ShimFunction) throws {
            try shim.register(names: names, function: handler)
        }

        try add(["_malloc"]) { _, args in
            return try allocator.allocate(args[0])
        }

        try add(["_free"]) { _, args in
            allocator.free(args[0])
            return 0
        }

        try add(["_calloc"]) { s, args in
            let totalSize = args[0] &* args[1]
            let ptr = try allocator.allocate(totalSize)
            let zeros = [UInt8](repeating: 0, count: Int(totalSize))
            try s.writeBytes(zeros, at: ptr)
            return ptr
        }

        try add(["_realloc"]) { s, args in
            let oldPtr = args[0]
            let newSize = args[1]
            if oldPtr == 0 { return try allocator.allocate(newSize) }
            if newSize == 0 { allocator.free(oldPtr); return 0 }

            let oldSize = allocator.allocationSize(of: oldPtr)
            let newPtr = try allocator.allocate(newSize)
            let copySize = min(oldSize, newSize)
            if copySize > 0 {
                let data = try s.readBytes(at: oldPtr, count: Int(copySize))
                try s.writeBytes(data, at: newPtr)
            }
            allocator.free(oldPtr)
            return newPtr
        }

        try add(["_memcpy", "_memmove"]) { s, args in
            let count = args[2]
            if count > 0 {
                let data = try s.readBytes(at: args[1], count: Int(count))
                try s.writeBytes(data, at: args[0])
            }
            return args[0]
        }

        try add(["_memset"]) { s, args in
            let count = args[2]
            if count > 0 {
                let fill = [UInt8](repeating: UInt8(truncatingIfNeeded: args[1]), count: Int(count))
                try s.writeBytes(fill, at: args[0])
            }
            return args[0]
        }

        try add(["_bzero", "__bzero"]) { s, args in
            let count = args[1]
            if count > 0 {
                let zeros = [UInt8](repeating: 0, count: Int(count))
                try s.writeBytes(zeros, at: args[0])
            }
            return 0
        }

        try add(["_memcmp"]) { s, args in
            let count = args[2]
            guard count > 0 else { return 0 }
            let buf1 = try s.readBytes(at: args[0], count: Int(count))
            let buf2 = try s.readBytes(at: args[1], count: Int(count))
            return Self._signedComparisonResult(buf1, buf2)
        }

        try add(["_strlen"]) { s, args in
            guard args[0] != 0 else { return 0 }
            var offset: UInt64 = 0
            while true {
                let chunk = try s.readBytes(at: args[0] + offset, count: 256)
                if let idx = chunk.firstIndex(of: 0) { return offset + UInt64(idx) }
                offset += 256
            }
        }

        try add(["_strcmp"]) { s, args in
            let str1 = try s.readCString(at: args[0])
            let str2 = try s.readCString(at: args[1])
            if str1 < str2 { return UInt64(bitPattern: -1) }
            if str1 > str2 { return 1 }
            return 0
        }

        try add(["_strncmp"]) { s, args in
            let n = Int(args[2])
            let str1 = String(try s.readCString(at: args[0], maxLength: n).prefix(n))
            let str2 = String(try s.readCString(at: args[1], maxLength: n).prefix(n))
            if str1 < str2 { return UInt64(bitPattern: -1) }
            if str1 > str2 { return 1 }
            return 0
        }

        try add(["_strcpy"]) { s, args in
            let srcStr = try s.readCString(at: args[1])
            var bytes = Array(srcStr.utf8)
            bytes.append(0)
            try s.writeBytes(bytes, at: args[0])
            return args[0]
        }

        try add(["_strdup"]) { s, args in
            let str = try s.readCString(at: args[0])
            var bytes = Array(str.utf8)
            bytes.append(0)
            let ptr = try allocator.allocate(UInt64(bytes.count))
            try s.writeBytes(bytes, at: ptr)
            return ptr
        }

        Logger.sapMachine.debug("ARM64 memory shims registered (\(shim.addressByName.count) symbols)")
    }

    private static func _signedComparisonResult(_ a: [UInt8], _ b: [UInt8]) -> UInt64 {
        for i in 0..<min(a.count, b.count) {
            if a[i] < b[i] { return UInt64(bitPattern: -1) }
            if a[i] > b[i] { return 1 }
        }
        return 0
    }
}
