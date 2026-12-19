//
//  FR.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import Foundation.NSURL
import UIKit.UIImage
import ZsignC
import NimbleJSON
import AltSourceKit
import IDeviceSwift

enum FR {
	static func handlePackageFile(
		_ ipa: URL,
		download: Download? = nil,
		sourceProvenance: SourceAppProvenance? = nil,
		completion: @escaping (Error?) -> Void
	) {
		Task.detached {
			let handler = AppFileHandler(
				file: ipa,
				download: download,
				sourceProvenance: sourceProvenance
			)
			
			do {
				try await handler.copy()
				try await handler.extract()
				try await handler.verify()
				try await handler.move()
				try await handler.addToDatabase()
				try? await handler.clean()
				await MainActor.run {
					completion(nil)
				}
			} catch {
				try? await handler.clean()
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	static func signPackageFile(
		_ app: AppInfoPresentable,
		using options: Options,
		icon: UIImage?,
		certificate: CertificatePair?,
		onProgress: ((Double) -> Void)? = nil,
		completion: @escaping (Error?) -> Void
	) {
		Task.detached {
			let handler = SigningHandler(app: app, options: options)
			handler.appCertificate = certificate
			handler.appIcon = icon
			
			let task = "FeatherSigning_\(app.uuid ?? UUID().uuidString)"
			LiveTask.start(task, title: app.name ?? Bundle.main.name, subtitle: .localized("Signing"), goal: .localized("Signing Complete"))
			handler.onProgress = { progress in
				LiveTask.update(task, progress: progress, subtitle: .localized("Signing"))
				if let onProgress {
					DispatchQueue.main.async { onProgress(progress) }
				}
			}
			
			do {
				try await handler.copy()
				try await handler.modify()
				try? await handler.clean()
				LiveTask.finish(task)
				await MainActor.run {
					completion(nil)
				}
			} catch {
				try? await handler.clean()
				LiveTask.stop(task)
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	static func handleCertificateFiles(
		p12URL: URL,
		provisionURL: URL,
		p12Password: String,
		certificateName: String = "",
		isDefault: Bool = false,
		completion: @escaping (Error?) -> Void
	) {
		Task.detached {
			let handler = CertificateFileHandler(
				key: p12URL,
				provision: provisionURL,
				password: p12Password,
				nickname: certificateName.isEmpty ? nil : certificateName,
				isDefault: isDefault
			)
			
			do {
				try await handler.copy()
				try await handler.addToDatabase()
				await MainActor.run {
					completion(nil)
				}
			} catch {
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	static func checkPasswordForCertificate(
		for key: URL,
		with password: String,
		using provision: URL
	) -> Bool {
		defer {
			password_check_fix_free(provision.path)
		}
		
		password_check_fix(provision.path)
		
		if (!p12_password_check(key.path, password)) {
			return false
		}
		
		return true
	}
	
	static func movePairing(_ url: URL) {
		let fileManager = FileManager.default
		let dest = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")
		
		try? fileManager.removeFileIfNeeded(at: dest)
		
		try? fileManager.copyItem(at: url, to: dest)
		
		HeartbeatManager.shared.start(true)
	}
	
	static func decryptPackageFile(
		_ app: AppInfoPresentable,
		certificate: CertificatePair? = nil,
		onProgress: ((Double, String) -> Void)? = nil,
		completion: @escaping (Result<DecryptPrepareResult, Error>) -> Void
	) {
		Task.detached {
			let handler = DecryptHandler(app: app)

			let task = "FeatherDecrypt_\(app.uuid ?? UUID().uuidString)"
			LiveTask.start(task, title: app.name ?? Bundle.main.name, subtitle: .localized("Detecting Encryption"))
			handler.onProgress = { progress, subtitle in
				LiveTask.update(task, progress: progress, subtitle: subtitle)
				if let onProgress {
					DispatchQueue.main.async { onProgress(progress, subtitle) }
				}
			}

			do {
				let slices = try await handler.detectEncryption()

				await MainActor.run {
					handler.onProgress?(0.2, .localized("Copying App"))
				}

				try await handler.copy()

				await MainActor.run {
					handler.onProgress?(0.4, .localized("Preparing DecryptHelper"))
				}

				do {
					try await handler.prepareDecryptHelper(certificate: certificate)
				} catch DecryptHandlerError.templateNotAvailable {
					try? await handler.clean()
					LiveTask.stop(task)
					await MainActor.run {
						completion(.success(DecryptPrepareResult(
							slices: slices, handler: handler, helperApp: nil)))
					}
					return
				}

				LiveTask.finish(task)
				await MainActor.run {
					completion(.success(DecryptPrepareResult(
						slices: slices, handler: handler, helperApp: handler.helperApp)))
				}
			} catch {
				try? await handler.clean()
				LiveTask.stop(task)
				await MainActor.run {
					completion(.failure(error))
				}
			}
		}
	}

	static func decryptInAppGroup(
		_ app: AppInfoPresentable,
		onProgress: ((Double, String) -> Void)? = nil,
		completion: @escaping (Result<[String], Error>) -> Void
	) {
		Task.detached {
			let handler = DecryptHandler(app: app)

			let task = "FeatherDecrypt_\(app.uuid ?? UUID().uuidString)"
			LiveTask.start(task, title: app.name ?? Bundle.main.name, subtitle: .localized("Detecting Encryption"))
			handler.onProgress = { progress, subtitle in
				LiveTask.update(task, progress: progress, subtitle: subtitle)
				if let onProgress {
					DispatchQueue.main.async { onProgress(progress, subtitle) }
				}
			}

			do {
				let stillEncrypted = try await handler.decryptInAppGroup()
				LiveTask.finish(task)
				await MainActor.run {
					completion(.success(stillEncrypted))
				}
			} catch {
				LiveTask.stop(task)
				await MainActor.run {
					completion(.failure(error))
				}
			}
		}
	}

	static func retrieveDecryptedBinary(
		handler: DecryptHandler,
		helperBundleId: String? = nil,
		onProgress: ((Double, String) -> Void)? = nil,
		completion: @escaping (Result<[String], Error>) -> Void
	) {
		Task.detached {
			let task = "FeatherDecryptRetrieve_\(handler.app.uuid ?? UUID().uuidString)"
			LiveTask.start(task, title: handler.app.name ?? Bundle.main.name, subtitle: .localized("Retrieving Decrypted Binary"))

			do {
				await MainActor.run {
					onProgress?(0.2, .localized("Reconnecting to device"))
				}

				HeartbeatManager.shared.start(true)
				for _ in 0..<20 {
					if HeartbeatManager.shared.isRsd || HeartbeatManager.shared.checkSocketConnection().isConnected {
						break
					}
					try await Task.sleep(nanoseconds: 250_000_000)
				}

				await MainActor.run {
					onProgress?(0.3, .localized("Retrieving Decrypted Binary"))
				}

				let stillEncrypted = try await handler.retrieveDecryptedBinary(helperBundleId: helperBundleId ?? handler.helperBundleId)

				await MainActor.run {
					onProgress?(0.9, .localized("Decryption Complete"))
				}

				try? await handler.clean()
				LiveTask.finish(task)
				await MainActor.run {
					completion(.success(stillEncrypted))
				}
			} catch {
				try? await handler.clean()
				LiveTask.stop(task)
				await MainActor.run {
					completion(.failure(error))
				}
			}
		}
	}

	struct DecryptPrepareResult {
		let slices: [EncryptionSliceInfo]
		let handler: DecryptHandler
		let helperApp: DecryptHelperApp?
	}

	static func handleSource(
		_ urlString: String,
		competion: @escaping () -> Void
	) {
		guard let url = URL(string: urlString) else { return }
		
		NBFetchService().fetch<ASRepository>(from: url) { (result: Result<ASRepository, Error>) in
			switch result {
			case .success(let data):
				let id = data.id ?? url.absoluteString
				
				if !Storage.shared.sourceExists(id) {
					Storage.shared.addSource(url, repository: data, id: id) { _ in
						competion()
					}
				} else {
					DispatchQueue.main.async {
						UIAlertController.showAlertWithOk(title: .localized("Error"), message: .localized("Repository already added."))
					}
				}
			case .failure(let error):
				DispatchQueue.main.async {
					UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
				}
			}
		}
	}
	
	static func exportCertificateAndOpenUrl(using template: String) {
		// Helper that performs the export for a given certificate
		func performExport(for certificate: CertificatePair) {
			guard
				let certificateKeyFile = Storage.shared.getFile(.certificate, from: certificate),
				let certificateKeyFileData = try? Data(contentsOf: certificateKeyFile)
			else {
				return
			}
			
			let base64encodedCert = certificateKeyFileData.base64EncodedString()
			
			var allowedQueryParamAndKey = NSCharacterSet.urlQueryAllowed
			allowedQueryParamAndKey.remove(charactersIn: ";/?:@&=+$, ")
			
			guard let encodedCert = base64encodedCert.addingPercentEncoding(withAllowedCharacters: allowedQueryParamAndKey) else {
				return
			}
			
			let urlStr = template
				.replacingOccurrences(of: "$(BASE64_CERT)", with: encodedCert)
				.replacingOccurrences(of: "$(PASSWORD)", with: certificate.password ?? "")
			
			guard let callbackUrl = URL(string: urlStr) else {
				return
			}
			
			UIApplication.shared.open(callbackUrl)
		}
		
		let certificates = Storage.shared.getAllCertificates()
		guard !certificates.isEmpty else { return }
		
		DispatchQueue.main.async {
			var selectionActions: [UIAlertAction] = []
			
			for cert in certificates {
				var title: String
				let decoded = Storage.shared.getProvisionFileDecoded(for: cert)
				
				title = cert.nickname ?? decoded?.Name ?? .localized("Unknown")
				
				if let getTaskAllow = decoded?.Entitlements?["get-task-allow"]?.value as? Bool, getTaskAllow == true {
					title = "🐞 \(title)"
				}
				
				let selectAction = UIAlertAction(title: title, style: .default) { _ in
					performExport(for: cert)
				}
				selectionActions.append(selectAction)
			}
			
			UIAlertController.showAlertWithCancel(
				title: .localized("Export Certificate"),
				message: .localized("Do you want to export your certificate to an external app? That app will be able to sign apps using your certificate."),
				style: .alert,
				actions: selectionActions
			)
		}
	}
}
