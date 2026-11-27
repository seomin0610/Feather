//
//  SRP6a.swift
//  Feather
//

import Foundation
import CryptoKit
import CommonCrypto

struct BigUInt: Equatable, Comparable {
	fileprivate var limbs: [UInt32]

	init() { limbs = [] }

	fileprivate init(limbs: [UInt32]) {
		self.limbs = limbs
		_normalize()
	}

	init(_ value: UInt64) {
		self.init(limbs: [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)])
	}

	init(bytes raw: [UInt8]) {
		var result = [UInt32](repeating: 0, count: (raw.count + 3) / 4)
		for (i, byte) in raw.reversed().enumerated() {
			result[i / 4] |= UInt32(byte) << (8 * UInt32(i % 4))
		}
		self.init(limbs: result)
	}

	init(data: Data) {
		self.init(bytes: Array(data))
	}

	init?(hex: String) {
		var hex = hex
		if hex.hasPrefix("0x") || hex.hasPrefix("0X") {
			hex = String(hex.dropFirst(2))
		}
		hex = hex.replacingOccurrences(of: " ", with: "")
		guard hex.count % 2 == 0 else { return nil }
		var buf: [UInt8] = []
		var idx = hex.startIndex
		while idx < hex.endIndex {
			let next = hex.index(idx, offsetBy: 2)
			guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
			buf.append(byte)
			idx = next
		}
		self.init(bytes: buf)
	}

	private mutating func _normalize() {
		while let last = limbs.last, last == 0 { limbs.removeLast() }
	}

	var isZero: Bool { limbs.isEmpty }

	var bytes: [UInt8] {
		guard !isZero else { return [0] }
		var out: [UInt8] = []
		out.reserveCapacity(limbs.count * 4)
		for limb in limbs.reversed() {
			out.append(UInt8(truncatingIfNeeded: limb >> 24))
			out.append(UInt8(truncatingIfNeeded: limb >> 16))
			out.append(UInt8(truncatingIfNeeded: limb >> 8))
			out.append(UInt8(truncatingIfNeeded: limb))
		}
		let first = out.firstIndex(where: { $0 != 0 }) ?? out.endIndex
		return Array(out[first...])
	}

	var data: Data { Data(bytes) }

	var bitWidth: Int {
		guard let top = limbs.last else { return 0 }
		return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
	}

	func paddedBytes(to length: Int) -> [UInt8] {
		let b = bytes
		if b.count >= length { return Array(b.suffix(length)) }
		return [UInt8](repeating: 0, count: length - b.count) + b
	}

	fileprivate func _bit(_ i: Int) -> Bool {
		let limb = i / 32
		guard limb < limbs.count else { return false }
		return (limbs[limb] >> UInt32(i % 32)) & 1 == 1
	}

	static func == (lhs: BigUInt, rhs: BigUInt) -> Bool { lhs.limbs == rhs.limbs }

	static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
		if lhs.limbs.count != rhs.limbs.count { return lhs.limbs.count < rhs.limbs.count }
		for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) where lhs.limbs[i] != rhs.limbs[i] {
			return lhs.limbs[i] < rhs.limbs[i]
		}
		return false
	}

	static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
		let n = max(lhs.limbs.count, rhs.limbs.count)
		var result = [UInt32](repeating: 0, count: n + 1)
		var carry: UInt64 = 0
		for i in 0..<n {
			let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
			let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
			let sum = a + b + carry
			result[i] = UInt32(truncatingIfNeeded: sum)
			carry = sum >> 32
		}
		result[n] = UInt32(carry)
		return BigUInt(limbs: result)
	}

	static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
		precondition(lhs >= rhs, "BigUInt subtraction underflow")
		var result = lhs.limbs
		var borrow: UInt64 = 0
		for i in 0..<result.count {
			let b = (i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0) + borrow
			let a = UInt64(result[i])
			if a >= b {
				result[i] = UInt32(a - b)
				borrow = 0
			} else {
				result[i] = UInt32((a + (1 << 32)) - b)
				borrow = 1
			}
		}
		return BigUInt(limbs: result)
	}

	static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
		if lhs.isZero || rhs.isZero { return BigUInt() }
		var result = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
		for i in 0..<lhs.limbs.count {
			let a = UInt64(lhs.limbs[i])
			var carry: UInt64 = 0
			for j in 0..<rhs.limbs.count {
				let t = a * UInt64(rhs.limbs[j]) + UInt64(result[i + j]) + carry
				result[i + j] = UInt32(truncatingIfNeeded: t)
				carry = t >> 32
			}
			result[i + rhs.limbs.count] = UInt32(carry)
		}
		return BigUInt(limbs: result)
	}

	static func divmod(_ lhs: BigUInt, _ rhs: BigUInt) -> (BigUInt, BigUInt) {
		precondition(!rhs.isZero, "BigUInt division by zero")
		if lhs < rhs { return (BigUInt(), lhs) }
		if rhs.limbs.count == 1 { return _divmodSmall(lhs, rhs.limbs[0]) }
		return _divmodKnuth(lhs, rhs)
	}

	static func / (lhs: BigUInt, rhs: BigUInt) -> BigUInt { divmod(lhs, rhs).0 }
	static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt { divmod(lhs, rhs).1 }

	static func modPow(_ base: BigUInt, _ exp: BigUInt, _ mod: BigUInt) -> BigUInt {
		precondition(!mod.isZero, "BigUInt modPow with zero modulus")
		if mod == BigUInt(1) { return BigUInt() }
		if mod.limbs[0] & 1 == 1 {
			return _Montgomery(modulus: mod).pow(base % mod, exp)
		}
		var result = BigUInt(1)
		let b = base % mod
		for i in stride(from: exp.bitWidth - 1, through: 0, by: -1) {
			result = (result * result) % mod
			if exp._bit(i) { result = (result * b) % mod }
		}
		return result
	}

	private static func _divmodSmall(_ lhs: BigUInt, _ d: UInt32) -> (BigUInt, BigUInt) {
		var quotient = [UInt32](repeating: 0, count: lhs.limbs.count)
		var rem: UInt64 = 0
		for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
			let cur = (rem << 32) | UInt64(lhs.limbs[i])
			quotient[i] = UInt32(cur / UInt64(d))
			rem = cur % UInt64(d)
		}
		return (BigUInt(limbs: quotient), BigUInt(rem))
	}

	private static func _divmodKnuth(_ lhs: BigUInt, _ rhs: BigUInt) -> (BigUInt, BigUInt) {
		let n = rhs.limbs.count
		let m = lhs.limbs.count - n
		let s = UInt32(rhs.limbs[n - 1].leadingZeroBitCount)

		let v = _shiftLeftLimbs(rhs.limbs, s, extra: false)
		var u = _shiftLeftLimbs(lhs.limbs, s, extra: true)
		var q = [UInt32](repeating: 0, count: m + 1)
		let base: UInt64 = 1 << 32
		let vTop = UInt64(v[n - 1])
		let vNext = UInt64(v[n - 2])

		for j in stride(from: m, through: 0, by: -1) {
			let num = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
			var qhat = num / vTop
			var rhat = num % vTop
			while qhat >= base || qhat * vNext > ((rhat << 32) | UInt64(u[j + n - 2])) {
				qhat -= 1
				rhat += vTop
				if rhat >= base { break }
			}

			var borrow: Int64 = 0
			var carry: UInt64 = 0
			for i in 0..<n {
				let p = qhat * UInt64(v[i]) + carry
				carry = p >> 32
				let t = Int64(u[i + j]) - borrow - Int64(p & 0xFFFF_FFFF)
				u[i + j] = UInt32(truncatingIfNeeded: t)
				borrow = t < 0 ? 1 : 0
			}
			let t = Int64(u[j + n]) - borrow - Int64(carry)
			u[j + n] = UInt32(truncatingIfNeeded: t)

			if t < 0 {
				qhat -= 1
				var c: UInt64 = 0
				for i in 0..<n {
					let sum = UInt64(u[i + j]) + UInt64(v[i]) + c
					u[i + j] = UInt32(truncatingIfNeeded: sum)
					c = sum >> 32
				}
				u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + c)
			}
			q[j] = UInt32(qhat)
		}

		var r = [UInt32](repeating: 0, count: n)
		for i in 0..<n {
			r[i] = s == 0 ? u[i] : (u[i] >> s) | (u[i + 1] << (32 - s))
		}
		return (BigUInt(limbs: q), BigUInt(limbs: r))
	}

	private static func _shiftLeftLimbs(_ x: [UInt32], _ s: UInt32, extra: Bool) -> [UInt32] {
		var out = [UInt32](repeating: 0, count: x.count + (extra ? 1 : 0))
		var carry: UInt32 = 0
		for i in 0..<x.count {
			out[i] = s == 0 ? x[i] : (x[i] << s) | carry
			carry = s == 0 ? 0 : x[i] >> (32 - s)
		}
		if extra { out[x.count] = carry }
		return out
	}
}

private struct _Montgomery {
	let n: [UInt32]
	let count: Int
	let nPrime: UInt32
	let rSquared: [UInt32]

	init(modulus: BigUInt) {
		n = modulus.limbs
		count = n.count

		var inv: UInt32 = 1
		for _ in 0..<5 { inv = inv &* (2 &- n[0] &* inv) }
		nPrime = 0 &- inv

		var r2 = [UInt32](repeating: 0, count: 2 * count + 1)
		r2[2 * count] = 1
		rSquared = Self._padded((BigUInt(limbs: r2) % modulus).limbs, count)
	}

	private static func _padded(_ x: [UInt32], _ count: Int) -> [UInt32] {
		x + [UInt32](repeating: 0, count: max(0, count - x.count))
	}

	func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
		var t = [UInt32](repeating: 0, count: count + 2)
		for i in 0..<count {
			var carry: UInt64 = 0
			let ai = UInt64(a[i])
			for j in 0..<count {
				let s = UInt64(t[j]) + ai * UInt64(b[j]) + carry
				t[j] = UInt32(truncatingIfNeeded: s)
				carry = s >> 32
			}
			var s = UInt64(t[count]) + carry
			t[count] = UInt32(truncatingIfNeeded: s)
			t[count + 1] = UInt32(s >> 32)

			let m = UInt64(t[0] &* nPrime)
			s = UInt64(t[0]) + m * UInt64(n[0])
			carry = s >> 32
			for j in 1..<count {
				s = UInt64(t[j]) + m * UInt64(n[j]) + carry
				t[j - 1] = UInt32(truncatingIfNeeded: s)
				carry = s >> 32
			}
			s = UInt64(t[count]) + carry
			t[count - 1] = UInt32(truncatingIfNeeded: s)
			t[count] = t[count + 1] &+ UInt32(s >> 32)
		}

		var geq = t[count] != 0
		if !geq {
			geq = true
			for i in stride(from: count - 1, through: 0, by: -1) where t[i] != n[i] {
				geq = t[i] > n[i]
				break
			}
		}
		var result = Array(t[0..<count])
		if geq {
			var borrow: UInt64 = 0
			for i in 0..<count {
				let sub = UInt64(n[i]) + borrow
				let cur = UInt64(result[i])
				if cur >= sub {
					result[i] = UInt32(cur - sub)
					borrow = 0
				} else {
					result[i] = UInt32((cur + (1 << 32)) - sub)
					borrow = 1
				}
			}
		}
		return result
	}

	func pow(_ base: BigUInt, _ exp: BigUInt) -> BigUInt {
		var one = [UInt32](repeating: 0, count: count)
		one[0] = 1
		let baseM = multiply(Self._padded(base.limbs, count), rSquared)
		var acc = multiply(one, rSquared)
		for i in stride(from: exp.bitWidth - 1, through: 0, by: -1) {
			acc = multiply(acc, acc)
			if exp._bit(i) { acc = multiply(acc, baseM) }
		}
		return BigUInt(limbs: multiply(acc, one))
	}
}

enum SRP6a {

	struct Group {
		let N: BigUInt
		let g: BigUInt
		let hashLength: Int

		var byteLength: Int { N.bytes.count }
	}

	static let apple2048Group: Group = {
		let nHex = """
		AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC319294\
		3DB56050A37329CBB4A099ED8193E0757767A13DD52312AB4B03310D\
		CD7F48A9DA04FD50E8083969EDB767B0CF6095179A163AB3661A05FB\
		D5FAAAE82918A9962F0B93B855F97993EC975EEAA80D740ADBF4FF74\
		7359D041D5C33EA71D281E446B14773BCA97B43A23FB801676BD207A\
		436C6481F1D2B9078717461A5B9D32E688F87748544523B524B0D57D\
		5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6AF874E73\
		03CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB\
		694B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111\
		F9E4AFF73
		"""
		return Group(
			N: BigUInt(hex: nHex)!,
			g: BigUInt(2),
			hashLength: 32
		)
	}()

	static func hash(_ data: Data) -> Data {
		Data(SHA256.hash(data: data))
	}

	static func hash(_ arrays: [UInt8]...) -> Data {
		var combined = Data()
		for a in arrays { combined.append(contentsOf: a) }
		return hash(combined)
	}

	static func pbkdf2(password: Data, salt: Data, iterations: Int, keyLength: Int = 32) -> Data {
		var derivedKey = Data(count: keyLength)
		let status = derivedKey.withUnsafeMutableBytes { derivedKeyPtr in
			password.withUnsafeBytes { passwordPtr in
				salt.withUnsafeBytes { saltPtr in
					CCKeyDerivationPBKDF(
						CCPBKDFAlgorithm(kCCPBKDF2),
						passwordPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
						password.count,
						saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
						salt.count,
						CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
						UInt32(iterations),
						derivedKeyPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
						keyLength
					)
				}
			}
		}
		precondition(status == kCCSuccess, "PBKDF2 failed with status \(status)")
		return derivedKey
	}

	static func passwordKey(password: String, salt: Data, iterations: Int, protocol proto: String) -> Data {
		var digest = Data(SHA256.hash(data: Data(password.utf8)))
		if proto == "s2k_fo" {
			digest = Data(digest.map { String(format: "%02x", $0) }.joined().utf8)
		}
		return pbkdf2(password: digest, salt: salt, iterations: iterations)
	}

	static func privateKey(passwordKey p: Data, salt: [UInt8]) -> BigUInt {
		let inner = hash(Data(":".utf8) + p)
		return BigUInt(data: hash(Data(salt) + inner))
	}

	static func computeK(group: Group) -> BigUInt {
		let nBytes = group.N.paddedBytes(to: group.byteLength)
		let gBytes = group.g.paddedBytes(to: group.byteLength)
		let h = hash(Data(nBytes + gBytes))
		return BigUInt(data: h)
	}

	static func computeU(A: BigUInt, B: BigUInt, group: Group) -> BigUInt {
		let aBytes = A.paddedBytes(to: group.byteLength)
		let bBytes = B.paddedBytes(to: group.byteLength)
		let h = hash(Data(aBytes + bBytes))
		return BigUInt(data: h)
	}

	static func generateKeyPair(group: Group) -> (privateKey: BigUInt, publicKey: BigUInt) {
		var randomBytes = [UInt8](repeating: 0, count: 32)
		_ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
		let a = BigUInt(bytes: randomBytes)
		let A = BigUInt.modPow(group.g, a, group.N)
		return (a, A)
	}

	struct SessionValues {
		let sharedKey: Data
		let clientProof: Data
		let serverProof: Data
	}

	static func computeSession(
		username: String,
		passwordKey p: Data,
		salt: Data,
		serverPublicKey B: BigUInt,
		clientPrivateKey a: BigUInt,
		clientPublicKey A: BigUInt,
		group: Group
	) -> SessionValues? {
		let N = group.N

		guard !(B % N).isZero else { return nil }

		let u = computeU(A: A, B: B, group: group)
		guard !u.isZero else { return nil }

		let saltBytes = BigUInt(data: salt).bytes
		let x = privateKey(passwordKey: p, salt: saltBytes)
		let k = computeK(group: group)

		let gx = BigUInt.modPow(group.g, x, N)
		let kgx = (k * gx) % N
		let base: BigUInt
		if B >= kgx {
			base = (B - kgx) % N
		} else {
			base = (B + N - kgx) % N
		}
		let S = BigUInt.modPow(base, a + u * x, N)

		let sharedKey = hash(S.data)

		let hN = hash(N.data)
		let hG = hash(Data(group.g.paddedBytes(to: group.byteLength)))
		let hNxorG = Data(zip(hN, hG).map { $0 ^ $1 })
		let hI = hash(Data(username.utf8))
		let M1 = hash(hNxorG + hI + Data(saltBytes) + A.data + B.data + sharedKey)

		let M2 = hash(A.data + M1 + sharedKey)

		return SessionValues(
			sharedKey: sharedKey,
			clientProof: M1,
			serverProof: M2
		)
	}
}
