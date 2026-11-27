//
//  GSASRPClient.swift
//  Feather
//

import Foundation
import CryptoKit
import CommonCrypto

class GSASRPClient {

	static let group = SRP6a.apple2048Group

	struct ClientKeyPair {
		let publicKey: BigUInt
		let privateKey: BigUInt

		var publicKeyBytes: [UInt8] {
			publicKey.bytes
		}
	}

	struct Session {
		let sharedKey: Data
		let clientProof: Data
		let serverProof: Data
	}

	static func generateClientKeyPair() -> ClientKeyPair {
		let (a, A) = SRP6a.generateKeyPair(group: group)
		return ClientKeyPair(publicKey: A, privateKey: a)
	}

	static func computeSession(
		username: String,
		password: String,
		salt: Data,
		iterations: Int,
		protocol proto: String,
		serverPublicKeyBytes: Data,
		keyPair: ClientKeyPair
	) -> Session? {
		let B = BigUInt(data: serverPublicKeyBytes)
		let passwordKey = SRP6a.passwordKey(
			password: password,
			salt: salt,
			iterations: iterations,
			protocol: proto
		)

		guard let values = SRP6a.computeSession(
			username: username,
			passwordKey: passwordKey,
			salt: salt,
			serverPublicKey: B,
			clientPrivateKey: keyPair.privateKey,
			clientPublicKey: keyPair.publicKey,
			group: group
		) else {
			return nil
		}

		return Session(
			sharedKey: values.sharedKey,
			clientProof: values.clientProof,
			serverProof: values.serverProof
		)
	}

	static func verifyServerProof(_ serverProof: Data, expected: Data) -> Bool {
		serverProof == expected
	}

	static func deriveSessionKey(sharedKey: Data, label: String = "extra data key:") -> Data {
		let key = SymmetricKey(data: sharedKey)
		let hmac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key)
		return Data(hmac)
	}

	static func deriveSessionIV(sharedKey: Data, label: String = "extra data iv:") -> Data {
		let key = SymmetricKey(data: sharedKey)
		let hmac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: key)
		return Data(hmac.prefix(16))
	}

	static func decryptToken(encryptedData: Data, sharedKey: Data) -> Data? {
		let key = deriveSessionKey(sharedKey: sharedKey)
		let iv = deriveSessionIV(sharedKey: sharedKey)

		guard encryptedData.count > 0 else { return nil }

		let decryptedCapacity = encryptedData.count + kCCBlockSizeAES128
		var decrypted = Data(count: decryptedCapacity)
		var decryptedLength: size_t = 0

		let status = key.withUnsafeBytes { keyPtr in
			iv.withUnsafeBytes { ivPtr in
				encryptedData.withUnsafeBytes { dataPtr in
					decrypted.withUnsafeMutableBytes { outPtr in
						CCCrypt(
							CCOperation(kCCDecrypt),
							CCAlgorithm(kCCAlgorithmAES),
							CCOptions(kCCOptionPKCS7Padding),
							keyPtr.baseAddress, key.count,
							ivPtr.baseAddress,
							dataPtr.baseAddress, encryptedData.count,
							outPtr.baseAddress, decryptedCapacity,
							&decryptedLength
						)
					}
				}
			}
		}

		guard status == kCCSuccess else { return nil }
		return decrypted.prefix(decryptedLength)
	}
}
