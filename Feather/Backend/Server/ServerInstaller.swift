//
//  Server.swift
//  feather
//
//  Created by samara on 22.08.2024.
//  Copyright © 2024 Lakr Aream. All Rights Reserved.
//  ORIGINALLY LICENSED UNDER GPL-3.0, MODIFIED FOR USE FOR FEATHER
//

import Foundation
import Vapor
import NIOSSL
import NIOTLS
import SwiftUI
import IDeviceSwift
import OSLog

// MARK: - Class
class ServerInstaller: Identifiable, ObservableObject {
	let id = UUID()
	let port = Int.random(in: 4000...8000)
	let serverMethod = UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	private var _needsShutdown = false
	
	var packageUrl: URL?
	var app: AppInfoPresentable
	@ObservedObject var viewModel: InstallerStatusViewModel
	private var _server: Application?

	init(app: AppInfoPresentable, viewModel: InstallerStatusViewModel) throws {
		self.app = app
		self.viewModel = viewModel
		try _setup()
		try _configureRoutes()
		try _server?.server.start()
		_needsShutdown = true
	}
	
	deinit {
		_shutdownServer()
		clean()
	}
	
	func clean() {
		guard let packageUrl else { return }
		self.packageUrl = nil
		try? FileManager.default.removeItem(at: packageUrl.deletingLastPathComponent())
	}
	
	private func _setup() throws {
		self._server = try? setupApp(port: port)
	}
		
	private func _configureRoutes() throws {
		_server?.get("*") { [weak self] req in
			guard let self else { return Response(status: .badGateway) }
			Logger.install.notice("GET \(req.url.path, privacy: .public) range=\(req.headers.first(name: .range) ?? "-", privacy: .public) ua=\(req.headers.first(name: .userAgent) ?? "-", privacy: .public)")
			switch req.url.path {
			case plistEndpoint.path:
				self._updateStatus(.sendingManifest)
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "text/xml",
				], body: .init(data: installManifestData))
			case displayImageSmallEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageSmallData))
			case displayImageLargeEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageLargeData))
			case payloadEndpoint.path:
				guard let packageUrl = packageUrl else {
					return Response(status: .notFound)
				}
				
				self._updateStatus(.sendingPayload)
				return self._payload(packageUrl, for: req)
			case "/install":
				var headers = HTTPHeaders()
				headers.add(name: .contentType, value: "text/html")
				return Response(status: .ok, headers: headers, body: .init(string: self.html))
			default:
				return Response(status: .notFound)
			}
		}
	}
	
	private func _payload(_ file: URL, for req: Request) -> Response {
		let response = req.fileio.streamFile(at: file.path) { [weak self] result in
			switch result {
			case .success:
				self?._updateUpload(1)
			case .failure(let error):
				Logger.install.error("Payload stream ended early: \(String(describing: error), privacy: .public)")
			}
			self?._updateStatus(.installing)
		}
		guard
			response.status == .ok || response.status == .partialContent,
			let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
			size > 0
		else {
			return response
		}
		
		let bounds = response.headers.first(name: .contentRange)?
			.split(whereSeparator: { " -/".contains($0) })
			.compactMap { Int64($0) } ?? []
		let start = bounds.count == 3 ? bounds[0] : 0
		let end = bounds.count == 3 ? bounds[1] + 1 : size
		
		response.body = .init(managedAsyncStream: { [weak self] writer in
			var handle: FileIO.FileChunks?
			var sent = start
			var percent = -1
			do {
				let chunks = try await req.fileio.readFile(at: file.path, chunkSize: 1 << 20, offset: start, byteCount: Int(end - start))
				handle = chunks
				for try await chunk in chunks {
					try await writer.writeBuffer(chunk)
					sent += Int64(chunk.readableBytes)
					if Int(sent * 100 / size) != percent {
						percent = Int(sent * 100 / size)
						self?._updateUpload(Double(sent) / Double(size))
					}
				}
			} catch {
				try? await handle?.closeHandle()
				Logger.install.error("Payload stream ended early at \(sent)/\(size): \(String(describing: error), privacy: .public)")
				self?._updateStatus(.installing)
				throw error
			}
			Logger.install.notice("Payload sent (\(start)-\(end)/\(size))")
			self?._updateStatus(.installing)
		}, count: Int(end - start), byteBufferAllocator: req.byteBufferAllocator)
		return response
	}
	
	private func _shutdownServer() {
		guard _needsShutdown else { return }
		
		_needsShutdown = false
		_server?.server.shutdown()
		_server?.shutdown()
	}
	
	nonisolated private func _updateStatus(_ newStatus: InstallerStatusViewModel.InstallerStatus) {
		DispatchQueue.main.async {
			MainActor.assumeIsolated { self.viewModel.status = newStatus }
		}
	}
		
	nonisolated private func _updateUpload(_ fraction: Double) {
		DispatchQueue.main.async {
			MainActor.assumeIsolated {
				if fraction > self.viewModel.uploadProgress { self.viewModel.uploadProgress = fraction }
			}
		}
	}
	
	func getServerMethod() -> Int {
		serverMethod
	}
	
	func getIPFix() -> Bool {
		UserDefaults.standard.bool(forKey: "Feather.ipFix")
	}
}
