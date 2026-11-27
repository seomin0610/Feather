//
//  BackupCrypto.swift
//  Feather
//

import CommonCrypto
import CryptoKit
import Foundation

enum BackupCrypto {
	static let minimumPassphraseLength = 8

	private static let _cipher = "aes-256-gcm"
	private static let _kdf = "pbkdf2-sha256"
	private static let _rounds = 600_000
	private static let _allowedRounds = 100_000...10_000_000
	private static let _saltLength = 16
	private static let _checkContext = "check"
	private static let _checkValue = Data("feather-backup".utf8)

	static func isValidPassphrase(_ passphrase: String) -> Bool {
		passphrase.count >= minimumPassphraseLength
	}

	static func makeEncryption(passphrase: String) throws -> (BackupManifest.Encryption, SymmetricKey) {
		guard isValidPassphrase(passphrase) else { throw BackupError.archiveFailed }

		let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
		guard let key = _deriveKey(passphrase: passphrase, salt: salt, rounds: _rounds) else {
			throw BackupError.archiveFailed
		}
		let encryption = BackupManifest.Encryption(
			cipher: _cipher,
			kdf: _kdf,
			rounds: _rounds,
			salt: salt,
			check: try seal(_checkValue, context: _checkContext, key: key)
		)
		return (encryption, key)
	}

	static func validate(_ encryption: BackupManifest.Encryption) throws {
		guard encryption.cipher == _cipher, encryption.kdf == _kdf else {
			throw BackupError.unsupportedVersion
		}
		guard
			_allowedRounds.contains(encryption.rounds),
			encryption.salt.count >= _saltLength,
			!encryption.check.isEmpty
		else {
			throw BackupError.damaged
		}
	}

	static func unlock(_ encryption: BackupManifest.Encryption, passphrase: String) throws -> SymmetricKey {
		try validate(encryption)
		guard let key = _deriveKey(passphrase: passphrase, salt: encryption.salt, rounds: encryption.rounds) else {
			throw BackupError.damaged
		}
		guard (try? open(encryption.check, context: _checkContext, key: key)) == _checkValue else {
			throw BackupError.wrongPassphrase
		}
		return key
	}

	static func seal(_ data: Data, context: String, key: SymmetricKey) throws -> Data {
		guard let combined = try AES.GCM.seal(data, using: key, authenticating: _context(context)).combined else {
			throw BackupError.archiveFailed
		}
		return combined
	}

	static func open(_ data: Data, context: String, key: SymmetricKey) throws -> Data {
		try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: _context(context))
	}

	static func encryptFiles(in root: URL, skipping skipped: Set<String>, key: SymmetricKey) throws {
		for path in try _files(in: root, skipping: skipped) {
			let url = root.appendingPathComponent(path)
			try seal(Data(contentsOf: url), context: path, key: key).write(to: url, options: .atomic)
		}
	}

	static func decryptFiles(in root: URL, skipping skipped: Set<String>, key: SymmetricKey) throws {
		for path in try _files(in: root, skipping: skipped) {
			let url = root.appendingPathComponent(path)
			guard let data = try? open(Data(contentsOf: url), context: path, key: key) else {
				throw BackupError.damaged
			}
			try data.write(to: url, options: .atomic)
		}
	}

	private static func _files(in root: URL, skipping skipped: Set<String>) throws -> [String] {
		guard let enumerator = FileManager.default.enumerator(atPath: root.path) else {
			throw BackupError.damaged
		}

		var files: [String] = []
		while let path = enumerator.nextObject() as? String {
			let type = enumerator.fileAttributes?[.type] as? FileAttributeType
			if skipped.contains(path) {
				if type == .typeDirectory {
					enumerator.skipDescendants()
				}
				continue
			}
			switch type {
			case .typeDirectory:
				continue
			case .typeRegular:
				files.append(path)
			default:
				throw BackupError.damaged
			}
		}
		return files
	}

	private static func _context(_ context: String) -> Data {
		Data(context.precomposedStringWithCanonicalMapping.utf8)
	}

	private static func _deriveKey(passphrase: String, salt: Data, rounds: Int) -> SymmetricKey? {
		let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8).map { CChar(bitPattern: $0) }
		guard !password.isEmpty, !salt.isEmpty else { return nil }

		let length = 32
		var derived = [UInt8](repeating: 0, count: length)
		let status = salt.withUnsafeBytes { salt in
			CCKeyDerivationPBKDF(
				CCPBKDFAlgorithm(kCCPBKDF2),
				password,
				password.count,
				salt.bindMemory(to: UInt8.self).baseAddress,
				salt.count,
				CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
				UInt32(rounds),
				&derived,
				length
			)
		}
		guard status == CCStatus(kCCSuccess) else { return nil }
		return SymmetricKey(data: derived)
	}
}
