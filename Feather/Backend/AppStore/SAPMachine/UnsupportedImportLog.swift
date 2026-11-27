//
//  UnsupportedImportLog.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation

final class UnsupportedImportLog {

    struct Entry {
        let symbol: String
        let callerAddress: UInt64
        let count: Int
    }

    private var _entries: [String: (caller: UInt64, count: Int)] = [:]
    private let _lock = NSLock()

    func record(symbol: String, callerAddress: UInt64) {
        _lock.lock()
        defer { _lock.unlock() }

        if let existing = _entries[symbol] {
            _entries[symbol] = (caller: existing.caller, count: existing.count + 1)
        } else {
            _entries[symbol] = (caller: callerAddress, count: 1)
        }
    }

    var entries: [Entry] {
        _lock.lock()
        defer { _lock.unlock() }
        return _entries.map { Entry(symbol: $0.key, callerAddress: $0.value.caller, count: $0.value.count) }
            .sorted { $0.count > $1.count }
    }

    var isEmpty: Bool {
        _lock.lock()
        defer { _lock.unlock() }
        return _entries.isEmpty
    }

    var summary: String {
        let sorted = entries
        guard !sorted.isEmpty else { return "(no unsupported imports)" }
        return sorted.map { "\($0.symbol) (x\($0.count), caller=0x\(String($0.callerAddress, radix: 16)))" }
            .joined(separator: "\n")
    }
}
