//
//  SAPGuestMachine.swift
//  Feather
//

import Foundation
import OSLog

enum SAPGuestError: LocalizedError {
	case image(String)
	case guest(String)

	var errorDescription: String? {
		switch self {
		case .image(let detail): return "SAP image: \(detail)"
		case .guest(let detail): return "SAP guest: \(detail)"
		}
	}
}

final class SAPGuestImage {
	private struct Segment {
		let name: String
		let address: UInt64
		let size: UInt64
		let fileOffset: UInt64
		let fileSize: UInt64
	}

	private struct Bind {
		let name: String
		let segment: Int
		let offset: UInt64
		let addend: Int64
		let type: UInt8
	}

	private struct Rebase {
		let segment: Int
		let offset: UInt64
		let type: UInt8
	}

	let name: String
	private var _data: [UInt8]
	private var _segments: [Segment] = []
	private var _symbols: [String: UInt64] = [:]
	private var _binds: [Bind] = []
	private var _rebases: [Rebase] = []
	private(set) var base: UInt64 = 0
	private var _loadBase: UInt64?

	init(name: String, data input: [UInt8]) throws {
		self.name = name
		_data = try Self._x86Slice(input, name: name)
		try _parse()
	}

	private static func _x86Slice(_ input: [UInt8], name: String) throws -> [UInt8] {
		guard input.count >= 8 else { throw SAPGuestError.image("\(name) is truncated") }
		let magic = _be32(input, 0)
		guard magic == 0xCAFE_BABE else { return input }

		let count = Int(_be32(input, 4))
		for index in 0..<count {
			let entry = 8 + index * 20
			guard entry + 20 <= input.count else { break }
			guard _be32(input, entry) == 0x0100_0007 else { continue }
			let offset = Int(_be32(input, entry + 8))
			let size = Int(_be32(input, entry + 12))
			guard offset + size <= input.count else {
				throw SAPGuestError.image("\(name) x86_64 slice exceeds file")
			}
			return Array(input[offset..<(offset + size)])
		}
		throw SAPGuestError.image("\(name) has no x86_64 slice")
	}

	private func _parse() throws {
		guard _data.count >= 32, _le32(0) == 0xFEED_FACF else {
			throw SAPGuestError.image("\(name) is not a 64-bit Mach-O")
		}
		guard _le32(4) == 0x0100_0007 else {
			throw SAPGuestError.image("\(name) is not x86_64")
		}

		let commandCount = Int(_le32(16))
		var cursor = 32
		var symtab: (symoff: Int, nsyms: Int, stroff: Int, strsize: Int)?
		var dyldInfo: (rebaseOff: Int, rebaseSize: Int, bindOff: Int, bindSize: Int, lazyOff: Int, lazySize: Int)?

		for _ in 0..<commandCount {
			guard cursor + 8 <= _data.count else { throw SAPGuestError.image("\(name) load commands truncated") }
			let command = _le32(cursor)
			let size = Int(_le32(cursor + 4))
			guard size >= 8, cursor + size <= _data.count else {
				throw SAPGuestError.image("\(name) load command exceeds file")
			}

			switch command {
			case 0x19:
				let nameBytes = _data[(cursor + 8)..<(cursor + 24)].prefix { $0 != 0 }
				_segments.append(Segment(
					name: String(decoding: nameBytes, as: UTF8.self),
					address: _le64(cursor + 24),
					size: _le64(cursor + 32),
					fileOffset: _le64(cursor + 40),
					fileSize: _le64(cursor + 48)
				))
			case 0x2:
				symtab = (Int(_le32(cursor + 8)), Int(_le32(cursor + 12)), Int(_le32(cursor + 16)), Int(_le32(cursor + 20)))
			case 0x22, 0x8000_0022:
				dyldInfo = (
					Int(_le32(cursor + 8)), Int(_le32(cursor + 12)),
					Int(_le32(cursor + 16)), Int(_le32(cursor + 20)),
					Int(_le32(cursor + 32)), Int(_le32(cursor + 36))
				)
			default:
				break
			}
			cursor += size
		}

		for segment in _segments {
			guard segment.fileSize <= segment.size,
				  segment.fileOffset + segment.fileSize <= UInt64(_data.count) else {
				throw SAPGuestError.image("\(name) segment \(segment.name) exceeds file")
			}
		}

		base = _segments.first { $0.fileOffset == 0 && $0.fileSize != 0 }?.address ?? 0

		if let symtab {
			for index in 0..<symtab.nsyms {
				let entry = symtab.symoff + index * 16
				guard entry + 16 <= _data.count else { break }
				let type = _data[entry + 4]
				guard type & 0xE0 == 0, type & 0x0E == 0x0E else { continue }
				let strx = Int(_le32(entry))
				guard strx < symtab.strsize else { continue }
				let start = symtab.stroff + strx
				guard start < _data.count else { continue }
				var end = start
				while end < _data.count, _data[end] != 0 { end += 1 }
				let symbol = String(decoding: _data[start..<end], as: UTF8.self)
				if _symbols[symbol] == nil {
					_symbols[symbol] = _le64(entry + 8)
				}
			}
		}

		if let dyldInfo {
			_rebases = try _parseRebases(offset: dyldInfo.rebaseOff, size: dyldInfo.rebaseSize)
			_binds = try _parseBinds(offset: dyldInfo.bindOff, size: dyldInfo.bindSize, lazy: false)
			_binds += try _parseBinds(offset: dyldInfo.lazyOff, size: dyldInfo.lazySize, lazy: true)
		}
	}

	private func _parseRebases(offset: Int, size: Int) throws -> [Rebase] {
		guard size > 0 else { return [] }
		guard offset + size <= _data.count else { throw SAPGuestError.image("\(name) rebase info exceeds file") }

		var result: [Rebase] = []
		var cursor = offset
		let end = offset + size
		var type: UInt8 = 0
		var segment = 0
		var address: UInt64 = 0

		while cursor < end {
			let byte = _data[cursor]
			cursor += 1
			let immediate = byte & 0x0F
			switch byte & 0xF0 {
			case 0x00:
				return result
			case 0x10:
				type = immediate
			case 0x20:
				segment = Int(immediate)
				address = _uleb(&cursor)
			case 0x30:
				address &+= _uleb(&cursor)
			case 0x40:
				address &+= UInt64(immediate) * 8
			case 0x50:
				for _ in 0..<immediate {
					result.append(Rebase(segment: segment, offset: address, type: type))
					address &+= 8
				}
			case 0x60:
				let count = _uleb(&cursor)
				for _ in 0..<count {
					result.append(Rebase(segment: segment, offset: address, type: type))
					address &+= 8
				}
			case 0x70:
				result.append(Rebase(segment: segment, offset: address, type: type))
				address &+= _uleb(&cursor) &+ 8
			case 0x80:
				let count = _uleb(&cursor)
				let skip = _uleb(&cursor)
				for _ in 0..<count {
					result.append(Rebase(segment: segment, offset: address, type: type))
					address &+= skip &+ 8
				}
			default:
				throw SAPGuestError.image("\(name) uses unknown rebase opcode 0x\(String(byte, radix: 16))")
			}
		}
		return result
	}

	private func _parseBinds(offset: Int, size: Int, lazy: Bool) throws -> [Bind] {
		guard size > 0 else { return [] }
		guard offset + size <= _data.count else { throw SAPGuestError.image("\(name) bind info exceeds file") }

		var result: [Bind] = []
		var cursor = offset
		let end = offset + size
		var symbol = ""
		var type: UInt8 = lazy ? 0 : 1
		var addend: Int64 = 0
		var segment = 0
		var address: UInt64 = 0

		func emit() { result.append(Bind(name: symbol, segment: segment, offset: address, addend: addend, type: type)) }

		while cursor < end {
			let byte = _data[cursor]
			cursor += 1
			let immediate = byte & 0x0F
			switch byte & 0xF0 {
			case 0x00:
				if !lazy { return result }
			case 0x10, 0x30:
				break
			case 0x20:
				_ = _uleb(&cursor)
			case 0x40:
				var stop = cursor
				while stop < end, _data[stop] != 0 { stop += 1 }
				symbol = String(decoding: _data[cursor..<stop], as: UTF8.self)
				cursor = stop + 1
			case 0x50:
				type = immediate
			case 0x60:
				addend = _sleb(&cursor)
			case 0x70:
				segment = Int(immediate)
				address = _uleb(&cursor)
			case 0x80:
				address &+= _uleb(&cursor)
			case 0x90:
				emit()
				address &+= 8
			case 0xA0:
				emit()
				address &+= _uleb(&cursor) &+ 8
			case 0xB0:
				emit()
				address &+= UInt64(immediate) * 8 + 8
			case 0xC0:
				let count = _uleb(&cursor)
				let skip = _uleb(&cursor)
				for _ in 0..<count {
					emit()
					address &+= skip &+ 8
				}
			default:
				throw SAPGuestError.image("\(name) uses unknown bind opcode 0x\(String(byte, radix: 16))")
			}
		}
		return result
	}

	func export(_ symbol: String, loadBase: UInt64) throws -> UInt64 {
		guard let address = _symbols[symbol] else {
			throw SAPGuestError.image("\(symbol) not found in \(name)")
		}
		guard address >= base else { throw SAPGuestError.image("\(symbol) precedes \(name) base") }
		return loadBase + (address - base)
	}

	func relocate(loadBase: UInt64, resolve: (String) throws -> UInt64) throws {
		guard _loadBase == nil else { throw SAPGuestError.image("\(name) is already relocated") }

		for rebase in _rebases {
			guard rebase.type == 1 else {
				throw SAPGuestError.image("\(name) uses unsupported rebase type \(rebase.type)")
			}
			let offset = try _fileOffset(segment: rebase.segment, offset: rebase.offset)
			let value = _le64(offset)
			guard value >= base else { throw SAPGuestError.image("\(name) has a rebase below its base") }
			_put64(offset, loadBase + (value - base))
		}

		for bind in _binds {
			guard bind.type == 0 || bind.type == 1 else {
				throw SAPGuestError.image("\(name) uses unsupported bind type \(bind.type) for \(bind.name)")
			}
			let offset = try _fileOffset(segment: bind.segment, offset: bind.offset)
			let target = try resolve(bind.name)
			_put64(offset, UInt64(bitPattern: Int64(bitPattern: target) &+ bind.addend))
		}

		_loadBase = loadBase
	}

	func load(into engine: UnicornEngineWrapper) throws {
		guard let loadBase = _loadBase else { throw SAPGuestError.image("\(name) must be relocated first") }

		var span: UInt64 = 0
		for segment in _segments where segment.name != "__PAGEZERO" && segment.size != 0 {
			guard segment.address >= base else { throw SAPGuestError.image("\(name) segment precedes base") }
			span = max(span, segment.address - base + segment.size)
		}
		span = (span + 0xFFF) & ~0xFFF
		guard span > 0, span <= 1 << 30 else { throw SAPGuestError.image("\(name) has an invalid image span") }

		try engine.memMap(address: loadBase, size: Int(span), perms: UnicornPerm.all)

		for segment in _segments where segment.name != "__PAGEZERO" && segment.fileSize != 0 {
			let start = Int(segment.fileOffset)
			let end = start + Int(segment.fileSize)
			try _data.withUnsafeBufferPointer { buffer in
				try engine.memWrite(
					address: loadBase + (segment.address - base),
					buffer: UnsafeRawPointer(buffer.baseAddress! + start),
					size: end - start
				)
			}
		}
	}

	private func _fileOffset(segment index: Int, offset: UInt64) throws -> Int {
		guard index < _segments.count else {
			throw SAPGuestError.image("\(name) fixup references segment \(index)")
		}
		let segment = _segments[index]
		guard offset + 8 <= segment.fileSize else {
			throw SAPGuestError.image("\(name) fixup at 0x\(String(offset, radix: 16)) exceeds \(segment.name)")
		}
		return Int(segment.fileOffset + offset)
	}

	private static func _be32(_ data: [UInt8], _ offset: Int) -> UInt32 {
		UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
	}

	private func _le32(_ offset: Int) -> UInt32 {
		UInt32(_data[offset]) | UInt32(_data[offset + 1]) << 8 | UInt32(_data[offset + 2]) << 16 | UInt32(_data[offset + 3]) << 24
	}

	private func _le64(_ offset: Int) -> UInt64 {
		UInt64(_le32(offset)) | UInt64(_le32(offset + 4)) << 32
	}

	private func _put64(_ offset: Int, _ value: UInt64) {
		for index in 0..<8 {
			_data[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
		}
	}

	private func _uleb(_ cursor: inout Int) -> UInt64 {
		var result: UInt64 = 0
		var shift: UInt64 = 0
		while cursor < _data.count {
			let byte = _data[cursor]
			cursor += 1
			if shift < 64 { result |= UInt64(byte & 0x7F) << shift }
			shift += 7
			if byte & 0x80 == 0 { break }
		}
		return result
	}

	private func _sleb(_ cursor: inout Int) -> Int64 {
		var result: Int64 = 0
		var shift: Int64 = 0
		var byte: UInt8 = 0
		while cursor < _data.count {
			byte = _data[cursor]
			cursor += 1
			if shift < 64 { result |= Int64(byte & 0x7F) << shift }
			shift += 7
			if byte & 0x80 == 0 { break }
		}
		if shift < 64, byte & 0x40 != 0 { result |= -(Int64(1) << shift) }
		return result
	}
}

private final class SAPGuestServices {
	typealias Handler = () throws -> Void

	static let base: UInt64 = 0x0000_2000_0000_0000
	static let codeSize: UInt64 = 0x80000
	static let size: UInt64 = 0x100000
	private static let _slotSize: UInt64 = 16
	private static let _fakeHandle = UInt64.max
	private static let _icxsDescriptor: UInt64 = 3
	private static let _maxTransfer: UInt64 = 64 << 20

	let engine: UnicornEngineWrapper
	private let _heapBase: UInt64
	private let _heapSize: UInt64
	private let _coreExports: [String: UInt64]
	private let _icxs: [UInt8]
	private var _icxsOffset = 0

	private var _entries: [UInt64: (name: String, handler: Handler)] = [:]
	private(set) var symbols: [String: UInt64] = [:]
	private var _codeCursor = SAPGuestServices.base
	private var _dataCursor = SAPGuestServices.base + SAPGuestServices.codeSize
	private var _errno: UInt64 = 0
	private var _iterator: UInt32 = 0

	private var _heapCursor: UInt64 = 0
	private var _allocations: [UInt64: (size: UInt64, reserved: UInt64)] = [:]
	private var _freeBlocks: [(address: UInt64, size: UInt64)] = []

	private(set) var fault: Error?
	private var _hook: Int = 0

	init(engine: UnicornEngineWrapper, heapBase: UInt64, heapSize: UInt64, coreExports: [String: UInt64], icxs: [UInt8]) throws {
		self.engine = engine
		_heapBase = heapBase
		_heapSize = heapSize
		_coreExports = coreExports
		_icxs = icxs

		try engine.memMap(address: Self.base, size: Int(Self.size), perms: UnicornPerm.all)
		try _registerMemoryServices()
		try _registerPlatformServices()

		_hook = try engine.hookAdd(
			type: UnicornHookType.code,
			callback: Self._dispatchCallback,
			userData: Unmanaged.passUnretained(self).toOpaque(),
			begin: Self.base,
			end: Self.base + Self.codeSize - 1
		)
	}

	func close() {
		if _hook != 0 {
			try? engine.hookDel(_hook)
			_hook = 0
		}
	}

	func resetFault() { fault = nil }

	func resolve(_ name: String) throws -> UInt64 {
		if let address = symbols[name] { return address }
		return try _addFunction(name) { throw SAPGuestError.guest("called unsupported import \(name)") }
	}

	private func _add(_ names: [String], _ handler: @escaping Handler) throws {
		for name in names { _ = try _addFunction(name, handler) }
	}

	private func _addFunction(_ name: String, _ handler: @escaping Handler) throws -> UInt64 {
		if let address = symbols[name] { return address }
		guard _codeCursor + Self._slotSize <= Self.base + Self.codeSize else {
			throw SAPGuestError.guest("service code area is full")
		}
		let address = _codeCursor
		_codeCursor += Self._slotSize
		try engine.memWrite(address: address, bytes: [0xC3])
		_entries[address] = (name, handler)
		symbols[name] = address
		return address
	}

	@discardableResult
	private func _addData(_ name: String, _ data: [UInt8]) throws -> UInt64 {
		if let address = symbols[name] { return address }
		_dataCursor = (_dataCursor + 7) & ~7
		guard _dataCursor + UInt64(data.count) <= Self.base + Self.size else {
			throw SAPGuestError.guest("service data area is full")
		}
		let address = _dataCursor
		_dataCursor += UInt64(max(data.count, 8))
		try engine.memWrite(address: address, bytes: data)
		symbols[name] = address
		return address
	}

	private static let _dispatchCallback: UnicornEngineWrapper.CodeHookCallback = { _, address, _, userData in
		guard let userData else { return }
		Unmanaged<SAPGuestServices>.fromOpaque(userData).takeUnretainedValue()._dispatch(address)
	}

	private func _dispatch(_ address: UInt64) {
		guard let entry = _entries[address] else {
			_fail(SAPGuestError.guest("entered unknown service address 0x\(String(address, radix: 16))"))
			return
		}
		do {
			try entry.handler()
		} catch {
			_fail(SAPGuestError.guest("\(entry.name): \(error.localizedDescription)"))
		}
	}

	private func _fail(_ error: Error) {
		if fault == nil { fault = error }
		try? engine.emuStop()
	}

	private func _arg(_ index: Int) throws -> UInt64 {
		let registers = UnicornX86Reg.argumentRegisters
		if index < registers.count { return try engine.regRead(registers[index]) }
		let stack = try engine.regRead(UnicornX86Reg.rsp)
		return try _read64(stack + 8 + UInt64(index - registers.count) * 8)
	}

	private func _result(_ value: UInt64) throws {
		try engine.regWrite(UnicornX86Reg.rax, value: value)
	}

	private func _read32(_ address: UInt64) throws -> UInt32 {
		let bytes = try engine.memRead(address: address, count: 4)
		return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
	}

	private func _write32(_ address: UInt64, _ value: UInt32) throws {
		try withUnsafeBytes(of: value.littleEndian) { try engine.memWrite(address: address, bytes: Array($0)) }
	}

	private func _read64(_ address: UInt64) throws -> UInt64 {
		let bytes = try engine.memRead(address: address, count: 8)
		return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
	}

	private func _write64(_ address: UInt64, _ value: UInt64) throws {
		try withUnsafeBytes(of: value.littleEndian) { try engine.memWrite(address: address, bytes: Array($0)) }
	}

	private func _readCString(_ address: UInt64) throws -> [UInt8] {
		var result: [UInt8] = []
		var cursor = address
		while result.count < 4096 {
			let chunk = Int(min(0x1000 - (cursor & 0xFFF), 256))
			let bytes = try engine.memRead(address: cursor, count: chunk)
			if let terminator = bytes.firstIndex(of: 0) {
				result += bytes[..<terminator]
				return result
			}
			result += bytes
			cursor += UInt64(chunk)
		}
		throw SAPGuestError.guest("guest string exceeds 4096 bytes")
	}

	private func _checkedSize(_ value: UInt64) throws -> Int {
		guard value <= Self._maxTransfer else { throw SAPGuestError.guest("transfer of \(value) bytes exceeds limit") }
		return Int(value)
	}

	private func _registerMemoryServices() throws {
		try _add(["_malloc"]) { [unowned self] in try _result(try _allocate(try _arg(0))) }
		try _add(["_malloc_good_size"]) { [unowned self] in try _result((max(try _arg(0), 1) + 15) & ~15) }
		try _add(["_malloc_size"]) { [unowned self] in try _result(_allocations[try _arg(0)]?.reserved ?? 0) }
		try _add(["_calloc"]) { [unowned self] in
			let count = try _arg(0), size = try _arg(1)
			let (total, overflow) = count.multipliedReportingOverflow(by: size)
			guard !overflow else { throw SAPGuestError.guest("calloc size overflows") }
			let address = try _allocate(total)
			if total != 0 { try engine.memWrite(address: address, bytes: [UInt8](repeating: 0, count: try _checkedSize(total))) }
			try _result(address)
		}
		try _add(["_realloc", "_reallocf"]) { [unowned self] in
			let old = try _arg(0), size = try _arg(1)
			guard old != 0 else { return try _result(try _allocate(size)) }
			guard var allocation = _allocations[old] else {
				throw SAPGuestError.guest("realloc of unknown pointer 0x\(String(old, radix: 16))")
			}
			if size <= allocation.reserved {
				allocation.size = size
				_allocations[old] = allocation
				return try _result(old)
			}
			let address = try _allocate(size)
			if allocation.size > 0 {
				let bytes = try engine.memRead(address: old, count: Int(allocation.size))
				try engine.memWrite(address: address, bytes: bytes)
			}
			try _release(old)
			try _result(address)
		}
		try _add(["_free"]) { [unowned self] in
			let address = try _arg(0)
			if address != 0 { try _release(address) }
			try _result(0)
		}
		try _add(["_memcpy", "_memmove"]) { [unowned self] in try _memmove() }
		try _add(["_memset"]) { [unowned self] in try _memset() }
		try _add(["___bzero"]) { [unowned self] in
			let destination = try _arg(0)
			let size = try _checkedSize(try _arg(1))
			if size > 0 { try engine.memWrite(address: destination, bytes: [UInt8](repeating: 0, count: size)) }
			try _result(destination)
		}
		try _add(["___memcpy_chk"]) { [unowned self] in
			guard try _arg(2) <= _arg(3) else { throw SAPGuestError.guest("checked copy exceeds destination") }
			try _memmove()
		}
		try _add(["___memset_chk"]) { [unowned self] in
			guard try _arg(2) <= _arg(3) else { throw SAPGuestError.guest("checked fill exceeds destination") }
			try _memset()
		}
		try _add(["_memcmp"]) { [unowned self] in
			let size = try _checkedSize(try _arg(2))
			guard size > 0 else { return try _result(0) }
			let left = try engine.memRead(address: try _arg(0), count: size)
			let right = try engine.memRead(address: try _arg(1), count: size)
			try _result(Self._compare(left, right))
		}
		try _add(["_strcmp"]) { [unowned self] in
			try _result(Self._compare(try _readCString(try _arg(0)), try _readCString(try _arg(1))))
		}
		try _add(["_strncmp"]) { [unowned self] in
			let limit = try _checkedSize(try _arg(2))
			let left = try _readCString(try _arg(0))
			let right = try _readCString(try _arg(1))
			for index in 0..<limit {
				let a = index < left.count ? left[index] : 0
				let b = index < right.count ? right[index] : 0
				if a != b { return try _result(UInt64(bitPattern: Int64(a) - Int64(b))) }
				if a == 0 { break }
			}
			try _result(0)
		}
		try _add(["_strlen"]) { [unowned self] in try _result(UInt64(try _readCString(try _arg(0)).count)) }
	}

	private static func _compare<S: Collection>(_ left: S, _ right: S) -> UInt64 where S.Element == UInt8 {
		for (a, b) in zip(left, right) where a != b {
			return a < b ? UInt64(bitPattern: -1) : 1
		}
		if left.count == right.count { return 0 }
		return left.count < right.count ? UInt64(bitPattern: -1) : 1
	}

	private func _memmove() throws {
		let destination = try _arg(0), source = try _arg(1)
		let size = try _checkedSize(try _arg(2))
		if size > 0 {
			let bytes = try engine.memRead(address: source, count: size)
			try engine.memWrite(address: destination, bytes: bytes)
		}
		try _result(destination)
	}

	private func _memset() throws {
		let destination = try _arg(0), value = UInt8(truncatingIfNeeded: try _arg(1))
		let size = try _checkedSize(try _arg(2))
		if size > 0 { try engine.memWrite(address: destination, bytes: [UInt8](repeating: value, count: size)) }
		try _result(destination)
	}

	private func _allocate(_ size: UInt64) throws -> UInt64 {
		guard size <= Self._maxTransfer else { throw SAPGuestError.guest("allocation of \(size) bytes exceeds limit") }
		let reserved = (max(size, 1) + 15) & ~15

		if let index = _freeBlocks.firstIndex(where: { $0.size >= reserved }) {
			let block = _freeBlocks[index]
			if block.size == reserved {
				_freeBlocks.remove(at: index)
			} else {
				_freeBlocks[index] = (block.address + reserved, block.size - reserved)
			}
			_allocations[block.address] = (size, reserved)
			return block.address
		}

		guard reserved <= _heapSize - _heapCursor else { throw SAPGuestError.guest("guest heap exhausted") }
		let address = _heapBase + _heapCursor
		_heapCursor += reserved
		_allocations[address] = (size, reserved)
		return address
	}

	private func _release(_ address: UInt64) throws {
		guard let allocation = _allocations.removeValue(forKey: address) else {
			throw SAPGuestError.guest("free of unknown pointer 0x\(String(address, radix: 16))")
		}
		try engine.memWrite(address: address, bytes: [UInt8](repeating: 0, count: Int(allocation.reserved)))
		_freeBlocks.append((address, allocation.reserved))
		_freeBlocks.sort { $0.address < $1.address }

		var merged: [(address: UInt64, size: UInt64)] = []
		for block in _freeBlocks {
			if let last = merged.last, last.address + last.size == block.address {
				merged[merged.count - 1].size += block.size
			} else {
				merged.append(block)
			}
		}
		while let last = merged.last, last.address + last.size == _heapBase + _heapCursor {
			_heapCursor -= last.size
			merged.removeLast()
		}
		_freeBlocks = merged
	}

	private func _registerPlatformServices() throws {
		let zero: Handler = { [unowned self] in try _result(0) }
		let minusOne: Handler = { [unowned self] in try _result(UInt64.max) }
		let fake: Handler = { [unowned self] in try _result(Self._fakeHandle) }

		try _add([
			"_CFBundleGetMainBundle", "_CFDataGetBytePtr", "_CFDataGetLength", "_CFStringGetLength",
			"_CFStringGetMaximumSizeForEncoding", "_CFUUIDCreateString", "_IORegistryEntryFromPath",
			"_IORegistryEntrySearchCFProperty", "_IOServiceMatching", "_getenv", "_pthread_self",
			"_CFRelease", "_IOObjectRelease", "_close", "_close$UNIX2003",
			"_pthread_mutex_lock", "_pthread_mutex_unlock",
			"_pthread_rwlock_init", "_pthread_rwlock_init$UNIX2003",
			"_pthread_rwlock_unlock", "_pthread_rwlock_unlock$UNIX2003",
			"_pthread_rwlock_wrlock", "_pthread_rwlock_wrlock$UNIX2003",
			"_CFStringCreateWithCStringNoCopy",
		], zero)
		try _add([
			"_CFDictionaryGetValue", "_DADiskCopyDescription", "_DADiskCreateFromBSDName",
			"_DASessionCreate", "_IORegistryEntryCreateCFProperty",
		], fake)
		try _add(["_fcntl", "_fcntl$UNIX2003", "_lstat$INODE64", "_statfs", "_statfs$INODE64", "_sysctl"], minusOne)
		try _add(["_IOServiceGetMatchingService"]) { [unowned self] in try _result(UInt64(UInt32.max)) }

		try _add(["_CFStringCreateWithCString"]) { [unowned self] in
			let value = String(decoding: try _readCString(try _arg(1)), as: UTF8.self)
			let known = ["IOPlatformSerialNumber", "IOPlatformUUID", "board-id"]
			try _result(known.contains(value) ? Self._fakeHandle : 0)
		}
		try _add(["_CFStringGetCString"]) { [unowned self] in
			let buffer = try _arg(1), capacity = try _arg(2)
			guard buffer != 0, capacity != 0 else { return try _result(0) }
			try engine.memWrite(address: buffer, bytes: [0])
			try _result(1)
		}
		try _add(["_IOIteratorNext"]) { [unowned self] in
			_iterator &+= 1
			try _result(UInt64(_iterator % 2))
		}
		try _add(["_IORegistryEntryGetParentEntry"]) { [unowned self] in
			let parent = try _arg(2)
			guard parent != 0 else { throw SAPGuestError.guest("parent entry output is null") }
			try _write32(parent, .max)
			try _result(0)
		}
		try _add(["_IOServiceGetMatchingServices"]) { [unowned self] in
			let iterator = try _arg(2)
			guard iterator != 0 else { throw SAPGuestError.guest("iterator output is null") }
			_iterator = 0
			try _write32(iterator, .max)
			try _result(0)
		}
		try _add(["_OSAtomicCompareAndSwap32Barrier"]) { [unowned self] in
			let old = UInt32(truncatingIfNeeded: try _arg(0))
			let new = UInt32(truncatingIfNeeded: try _arg(1))
			let address = try _arg(2)
			guard try _read32(address) == old else { return try _result(0) }
			try _write32(address, new)
			try _result(1)
		}
		try _add(["___error"]) { [unowned self] in try _result(_errno) }
		try _add(["_abort", "___stack_chk_fail", "dyld_stub_binder"]) { throw SAPGuestError.guest("guest aborted") }
		try _add(["_arc4random"]) { [unowned self] in try _result(UInt64(UInt32.random(in: .min ... .max))) }
		try _add(["_dlopen"]) { [unowned self] in
			let path = String(decoding: try _readCString(try _arg(0)), as: UTF8.self)
			try _result(path == "/System/Library/PrivateFrameworks/CoreFP.framework/CoreFP" ? Self._fakeHandle : 0)
		}
		try _add(["_dlsym"]) { [unowned self] in
			let name = String(decoding: try _readCString(try _arg(1)), as: UTF8.self)
			try _result(_coreExports["_" + name] ?? 0)
		}
		try _add(["_gettimeofday"]) { [unowned self] in
			let timeAddress = try _arg(0), zoneAddress = try _arg(1)
			if timeAddress != 0 {
				let now = Date().timeIntervalSince1970
				try _write64(timeAddress, UInt64(now))
				try _write64(timeAddress + 8, UInt64((now - now.rounded(.down)) * 1_000_000))
			}
			if zoneAddress != 0 { try _write64(zoneAddress, 0) }
			try _result(0)
		}
		try _add(["_objc_msgSend"]) { [unowned self] in
			let selector = String(decoding: try _readCString(try _arg(1)), as: UTF8.self)
			try _result(selector == "objectForKey:" ? Self._fakeHandle : 0)
		}
		try _add(["_open", "_open$UNIX2003"]) { [unowned self] in
			let path = String(decoding: try _readCString(try _arg(0)), as: UTF8.self)
			if path == "./../CoreFP.icxs" {
				_icxsOffset = 0
				try _result(Self._icxsDescriptor)
			} else {
				try _result(UInt64.max)
			}
		}
		try _add(["_read", "_read$UNIX2003"]) { [unowned self] in
			let descriptor = try _arg(0), buffer = try _arg(1)
			guard descriptor == Self._icxsDescriptor else { return try _result(UInt64.max) }
			let size = min(try _checkedSize(try _arg(2)), _icxs.count - _icxsOffset)
			if size > 0 {
				try engine.memWrite(address: buffer, bytes: Array(_icxs[_icxsOffset..<(_icxsOffset + size)]))
				_icxsOffset += size
			}
			try _result(UInt64(size))
		}
		try _add(["_pthread_once"]) { [unowned self] in
			let control = try _arg(0), initializer = try _arg(1)
			guard try _read64(control) != 0 else { return try _result(0) }
			try _write64(control, 0)
			let stack = try engine.regRead(UnicornX86Reg.rsp) - 8
			try _write64(stack, initializer)
			try engine.regWrite(UnicornX86Reg.rsp, value: stack)
			try _result(0)
		}
		try _add(["_sysctlbyname"]) { [unowned self] in
			let length = try _arg(2)
			if length != 0 { try _write64(length, 0) }
			try _result(0)
		}

		_errno = try _addData("guest.errno", [UInt8](repeating: 0, count: 8))
		try _addData("___stack_chk_guard", [0xA5, 0x71, 0x3C, 0xD9, 0x86, 0x42, 0xEF, 0x10])
		for name in ["_kCFAllocatorDefault", "_kCFAllocatorNull", "_kDADiskDescriptionVolumeUUIDKey", "_kIOMasterPortDefault"] {
			try _addData(name, [UInt8](repeating: 0, count: 8))
		}
	}
}

final class SAPGuestMachine {
	private static let _returnAddress: UInt64 = 0x0000_0001_0000_0000
	private static let _coreFPBase: UInt64 = 0x0000_1000_0000_0000
	private static let _commerceBase: UInt64 = 0x0000_1000_4000_0000
	private static let _kitBase: UInt64 = 0x0000_1000_8000_0000
	private static let _scratchBase: UInt64 = 0x0000_3000_0000_0000
	private static let _scratchSize: UInt64 = 32 << 20
	private static let _heapBase: UInt64 = 0x0000_4000_0000_0000
	private static let _heapSize: UInt64 = 64 << 20
	private static let _stackBase: UInt64 = 0x0000_5000_0000_0000
	private static let _stackSize: UInt64 = 8 << 20
	private static let _maxOutput: UInt64 = 16 << 20

	private static let _coreExportNames = [
		"_WIn9UJ86JKdV4dM", "_X46O5IeS", "_YlCJ3lg", "_dku592fbFAj", "_fdjkDSAFjklaf2s", "_lxpgvVMLd0S7uRl",
	]

	private let _engine: UnicornEngineWrapper
	private let _services: SAPGuestServices
	private let _entry: (initialize: UInt64, exchange: UInt64, sign: UInt64, teardown: UInt64, dispose: UInt64)
	private var _scratchCursor: UInt64 = 0

	init(coreFP: [UInt8], commerceCore: [UInt8], commerceKit: [UInt8], icxs: [UInt8]) throws {
		let start = Date()
		let coreImage = try SAPGuestImage(name: "CoreFP", data: coreFP)
		let commerceImage = try SAPGuestImage(name: "CommerceCore", data: commerceCore)
		let kitImage = try SAPGuestImage(name: "CommerceKit", data: commerceKit)

		var exports: [String: UInt64] = [:]
		var coreExports: [String: UInt64] = [:]
		for name in Self._coreExportNames {
			let address = try coreImage.export(name, loadBase: Self._coreFPBase)
			exports[name] = address
			coreExports[name] = address
		}
		exports["_get_mac_address"] = try commerceImage.export("_get_mac_address", loadBase: Self._commerceBase)

		let entryNames = ["_cp2g1b9ro", "_Mib5yocT", "_Fc3vhtJDvr", "_IPaI1oem5iL", "_jEHf8Xzsv8K"]
		var entries: [UInt64] = []
		for name in entryNames {
			let address = try kitImage.export(name, loadBase: Self._kitBase)
			exports[name] = address
			entries.append(address)
		}
		_entry = (entries[0], entries[1], entries[2], entries[3], entries[4])

		_engine = try UnicornEngineWrapper(arch: UnicornArch.x86, mode: UnicornMode.mode64)
		for (address, size) in [
			(Self._returnAddress, UInt64(0x1000)),
			(Self._scratchBase, Self._scratchSize),
			(Self._heapBase, Self._heapSize),
			(Self._stackBase, Self._stackSize),
		] {
			try _engine.memMap(address: address, size: Int(size), perms: UnicornPerm.all)
		}
		try _engine.memWrite(address: Self._returnAddress, bytes: [0xF4])

		_services = try SAPGuestServices(
			engine: _engine,
			heapBase: Self._heapBase,
			heapSize: Self._heapSize,
			coreExports: coreExports,
			icxs: icxs
		)

		let services = _services
		let resolve: (String) throws -> UInt64 = { name in
			if let address = exports[name] { return address }
			return try services.resolve(name)
		}
		for (image, base) in [(coreImage, Self._coreFPBase), (commerceImage, Self._commerceBase), (kitImage, Self._kitBase)] {
			try image.relocate(loadBase: base, resolve: resolve)
			try image.load(into: _engine)
		}

		Logger.sapMachine.info("SAP guest ready in \(Date().timeIntervalSince(start), format: .fixed(precision: 2))s")
	}

	deinit {
		_services.close()
	}

	func initialize(hardwareID: [UInt8]) throws -> UInt64 {
		let hardware = try Self._hardwareBlock(hardwareID)
		_scratchCursor = 0
		defer { _clearScratch() }

		let contextField = try _scratch(nil, 8)
		let hardwareAddress = try _scratch(hardware, UInt64(hardware.count))
		let status = try _invoke(_entry.initialize, [contextField, hardwareAddress])
		guard Int32(truncatingIfNeeded: status) == 0 else {
			throw SAPGuestError.guest("initialize returned \(Int32(truncatingIfNeeded: status))")
		}
		let context = try _read64(contextField)
		guard context != 0 else { throw SAPGuestError.guest("initialize returned a null context") }
		return context
	}

	func exchange(version: UInt32, hardwareID: [UInt8], context: UInt64, input: [UInt8]) throws -> (output: [UInt8], state: Int32) {
		let hardware = try Self._hardwareBlock(hardwareID)
		_scratchCursor = 0
		defer { _clearScratch() }

		let hardwareAddress = try _scratch(hardware, UInt64(hardware.count))
		let inputAddress = try _scratch(input, UInt64(input.count))
		let outputField = try _scratch(nil, 8)
		let lengthField = try _scratch(nil, 8)
		let stateField = try _scratch(nil, 4)

		let status = try _invoke(_entry.exchange, [
			UInt64(version), hardwareAddress, context, inputAddress, UInt64(input.count),
			outputField, lengthField, stateField,
		])
		guard Int32(truncatingIfNeeded: status) == 0 else {
			throw SAPGuestError.guest("exchange returned \(Int32(truncatingIfNeeded: status))")
		}
		let output = try _consumeOutput(pointerField: outputField, lengthField: lengthField)
		let state = Int32(bitPattern: UInt32(truncatingIfNeeded: try _read64(stateField)))
		return (output, state)
	}

	func sign(context: UInt64, input: [UInt8]) throws -> [UInt8] {
		_scratchCursor = 0
		defer { _clearScratch() }

		let inputAddress = try _scratch(input, UInt64(input.count))
		let outputField = try _scratch(nil, 8)
		let lengthField = try _scratch(nil, 8)
		let status = try _invoke(_entry.sign, [context, inputAddress, UInt64(input.count), outputField, lengthField])
		guard Int32(truncatingIfNeeded: status) == 0 else {
			throw SAPGuestError.guest("sign returned \(Int32(truncatingIfNeeded: status))")
		}
		return try _consumeOutput(pointerField: outputField, lengthField: lengthField)
	}

	func teardown(context: UInt64) throws {
		let status = try _invoke(_entry.teardown, [context])
		guard Int32(truncatingIfNeeded: status) == 0 else {
			throw SAPGuestError.guest("teardown returned \(Int32(truncatingIfNeeded: status))")
		}
	}

	private func _invoke(_ function: UInt64, _ arguments: [UInt64]) throws -> UInt64 {
		let registers = UnicornX86Reg.argumentRegisters
		for (index, register) in registers.enumerated() {
			try _engine.regWrite(register, value: index < arguments.count ? arguments[index] : 0)
		}

		let extra = max(arguments.count - registers.count, 0)
		var stack = Self._stackBase + Self._stackSize - UInt64(extra + 1) * 8
		if stack % 16 != 8 { stack -= 8 }
		try _write64(stack, Self._returnAddress)
		for index in 0..<extra {
			try _write64(stack + 8 + UInt64(index) * 8, arguments[registers.count + index])
		}
		try _engine.regWrite(UnicornX86Reg.rsp, value: stack)

		_services.resetFault()
		do {
			try _engine.emuStart(begin: function, until: Self._returnAddress, timeout: 60_000_000)
		} catch {
			if let fault = _services.fault { throw fault }
			let rip = (try? _engine.regRead(UnicornX86Reg.rip)) ?? 0
			throw SAPGuestError.guest("execution failed at 0x\(String(rip, radix: 16)): \(error)")
		}
		if let fault = _services.fault { throw fault }

		let rip = try _engine.regRead(UnicornX86Reg.rip)
		guard rip == Self._returnAddress else {
			throw SAPGuestError.guest("stopped unexpectedly at 0x\(String(rip, radix: 16))")
		}
		return try _engine.regRead(UnicornX86Reg.rax)
	}

	private func _scratch(_ data: [UInt8]?, _ size: UInt64) throws -> UInt64 {
		let reserved = (max(size, 1) + 15) & ~15
		guard reserved <= Self._scratchSize - _scratchCursor else {
			throw SAPGuestError.guest("scratch space exhausted")
		}
		let address = Self._scratchBase + _scratchCursor
		_scratchCursor += reserved
		if let data, !data.isEmpty {
			try _engine.memWrite(address: address, bytes: data)
		} else if size > 0 {
			try _engine.memWrite(address: address, bytes: [UInt8](repeating: 0, count: Int(size)))
		}
		return address
	}

	private func _clearScratch() {
		if _scratchCursor > 0 {
			try? _engine.memWrite(address: Self._scratchBase, bytes: [UInt8](repeating: 0, count: Int(_scratchCursor)))
		}
		_scratchCursor = 0
	}

	private func _consumeOutput(pointerField: UInt64, lengthField: UInt64) throws -> [UInt8] {
		let pointer = try _read64(pointerField)
		let length = try _read64(lengthField)
		defer {
			if pointer != 0 { _ = try? _invoke(_entry.dispose, [pointer]) }
		}
		guard length <= Self._maxOutput else { throw SAPGuestError.guest("output of \(length) bytes exceeds limit") }
		guard length > 0 else { return [] }
		guard pointer != 0 else { throw SAPGuestError.guest("returned a null output pointer") }
		return try _engine.memRead(address: pointer, count: Int(length))
	}

	private func _read64(_ address: UInt64) throws -> UInt64 {
		try _engine.memRead(address: address, count: 8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
	}

	private func _write64(_ address: UInt64, _ value: UInt64) throws {
		try withUnsafeBytes(of: value.littleEndian) { try _engine.memWrite(address: address, bytes: Array($0)) }
	}

	private static func _hardwareBlock(_ hardwareID: [UInt8]) throws -> [UInt8] {
		guard (1...20).contains(hardwareID.count) else {
			throw SAPGuestError.guest("hardware ID must be 1-20 bytes")
		}
		var block = [UInt8](repeating: 0, count: 24)
		block[0] = UInt8(hardwareID.count)
		block.replaceSubrange(4..<(4 + hardwareID.count), with: hardwareID)
		return block
	}
}
