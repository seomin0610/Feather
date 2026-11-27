//
//  ExecutionTracer.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation
import OSLog

final class ExecutionTracer {

    private var _buffer: [UInt64]
    private var _cursor: Int = 0
    private let _capacity: Int

    var recentAddresses: [UInt64] {
        guard _cursor > 0 || _buffer.contains(where: { $0 != 0 }) else { return [] }

        if _cursor < _capacity && _buffer[_cursor] == 0 {
            return Array(_buffer[0..<_cursor])
        }

        let tail = Array(_buffer[_cursor...])
        let head = Array(_buffer[0..<_cursor])
        return tail + head
    }

    init(capacity: Int = 256) {
        _capacity = capacity
        _buffer = [UInt64](repeating: 0, count: capacity)
    }

    func record(_ address: UInt64) {
        _buffer[_cursor] = address
        _cursor = (_cursor + 1) % _capacity
    }

    func reset() {
        _buffer = [UInt64](repeating: 0, count: _capacity)
        _cursor = 0
    }

    func formatted(symbolMap: [UInt64: String]? = nil) -> String {
        let addresses = recentAddresses
        guard !addresses.isEmpty else { return "(empty trace)" }

        return addresses.map { addr in
            let hex = "0x\(String(addr, radix: 16, uppercase: false))"
            if let name = symbolMap?[addr] {
                return "\(hex) (\(name))"
            }
            return hex
        }.joined(separator: " -> ")
    }
}
