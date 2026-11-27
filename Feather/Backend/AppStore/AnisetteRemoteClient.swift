//
//  AnisetteRemoteClient.swift
//  Feather
//

import Foundation
import CryptoKit
import Security
import OSLog

class AnisetteRemoteClient {

	static let defaultServerURL = "https://new.ani.sidestore.io"

	private static let _legacyServerURLs: Set<String> = ["https://ani.sidestore.io", "https://ani.sidestore.io/"]

	private static let _serverURLKey = "Feather.appStore.anisetteServerURL"

	static var serverURL: String {
		get {
			guard let stored = UserDefaults.standard.string(forKey: _serverURLKey),
				  !_legacyServerURLs.contains(stored) else {
				return defaultServerURL
			}
			return stored
		}
		set {
			UserDefaults.standard.set(newValue, forKey: _serverURLKey)
		}
	}

	static let defaultClientInfo = "<MacBookPro13,2> <macOS;13.1;22C65> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"

	/// must match the device the anisette data was made for, or GrandSlam answers 403
	static func clientInfo(from headers: [String: String]) -> String {
		headers.first { $0.key.caseInsensitiveCompare("X-MMe-Client-Info") == .orderedSame }?.value
			?? defaultClientInfo
	}

	static func getHeaders() async throws -> [String: String] {
		let server = try _serverBaseURL()
		let clientInfo = try await _fetchClientInfo(server: server)

		var identity: _Identity
		if let stored = _Identity.load(server: server.absoluteString) {
			identity = stored
		} else {
			identity = try await _provision(server: server, clientInfo: clientInfo)
		}

		let otp: [String: String]
		do {
			otp = try await _fetchOTPHeaders(server: server, identity: identity)
		} catch AnisetteError.identityRejected {
			Logger.misc.info("Anisette: stored identity rejected, re-provisioning")
			_Identity.delete()
			identity = try await _provision(server: server, clientInfo: clientInfo)
			otp = try await _fetchOTPHeaders(server: server, identity: identity)
		}

		var headers = identity.baseHeaders(clientInfo: clientInfo)
		headers["X-Apple-I-MD"] = otp["X-Apple-I-MD"]
		headers["X-Apple-I-MD-M"] = otp["X-Apple-I-MD-M"]
		headers["X-Apple-I-MD-RINFO"] = otp["X-Apple-I-MD-RINFO"] ?? "17106176"
		return headers
	}

	static func resetIdentity() {
		_Identity.delete()
	}

	fileprivate struct _ClientInfo: Decodable {
		let clientInfo: String
		let userAgent: String

		enum CodingKeys: String, CodingKey {
			case clientInfo = "client_info"
			case userAgent = "user_agent"
		}
	}

	private static func _serverBaseURL() throws -> URL {
		let trimmed = serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
		guard let url = URL(string: trimmed), url.scheme?.hasPrefix("http") == true else {
			throw AnisetteError.invalidServerURL
		}
		return url
	}

	private static func _fetchClientInfo(server: URL) async throws -> _ClientInfo {
		let (data, response) = try await URLSession.shared.data(from: server.appendingPathComponent("v3/client_info"))
		guard let http = response as? HTTPURLResponse else { throw AnisetteError.invalidResponse }
		guard http.statusCode == 200 else {
			throw AnisetteError.serverError(statusCode: http.statusCode)
		}
		guard let info = try? JSONDecoder().decode(_ClientInfo.self, from: data) else {
			throw AnisetteError.invalidResponse
		}
		return info
	}

	private static func _fetchOTPHeaders(server: URL, identity: _Identity) async throws -> [String: String] {
		var request = URLRequest(url: server.appendingPathComponent("v3/get_headers"))
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = try JSONSerialization.data(withJSONObject: [
			"identifier": identity.identifier.base64EncodedString(),
			"adi_pb": identity.adiPb.base64EncodedString(),
		])

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse else { throw AnisetteError.invalidResponse }
		guard http.statusCode == 200 else { throw AnisetteError.serverError(statusCode: http.statusCode) }
		guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw AnisetteError.invalidResponse
		}

		switch json["result"] as? String {
		case "Headers":
			var headers: [String: String] = [:]
			for (key, value) in json where key.hasPrefix("X-") {
				if let value = value as? String { headers[key] = value }
			}
			guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
				throw AnisetteError.missingHeaders
			}
			return headers
		case "GetHeadersError":
			Logger.misc.error("Anisette: get_headers failed — \(json["message"] as? String ?? "")")
			throw AnisetteError.identityRejected
		default:
			throw AnisetteError.invalidResponse
		}
	}

	private static func _provision(server: URL, clientInfo: _ClientInfo) async throws -> _Identity {
		Logger.misc.info("Anisette: provisioning a new machine identity")

		var identifierBytes = [UInt8](repeating: 0, count: 16)
		_ = SecRandomCopyBytes(kSecRandomDefault, identifierBytes.count, &identifierBytes)
		var identity = _Identity(
			server: server.absoluteString,
			identifier: Data(identifierBytes),
			deviceId: UUID().uuidString.uppercased(),
			adiPb: Data()
		)

		let urls = try await _lookupProvisioningURLs(identity: identity, clientInfo: clientInfo)

		var components = URLComponents(url: server.appendingPathComponent("v3/provisioning_session"), resolvingAgainstBaseURL: false)!
		components.scheme = components.scheme == "http" ? "ws" : "wss"
		let socket = URLSession.shared.webSocketTask(with: components.url!)
		socket.resume()
		defer { socket.cancel(with: .normalClosure, reason: nil) }

		while true {
			let message = try await _receiveJSON(socket)
			switch message["result"] as? String {
			case "GiveIdentifier":
				try await _sendJSON(socket, ["identifier": identity.identifier.base64EncodedString()])

			case "GiveStartProvisioningData":
				let response = try await _postProvisioning(
					url: urls.start,
					request: [:],
					identity: identity,
					clientInfo: clientInfo
				)
				guard let spim = response["spim"] as? String else { throw AnisetteError.provisioningFailed("missing spim") }
				try await _sendJSON(socket, ["spim": spim])

			case "GiveEndProvisioningData":
				guard let cpim = message["cpim"] as? String else { throw AnisetteError.provisioningFailed("missing cpim") }
				let response = try await _postProvisioning(
					url: urls.finish,
					request: ["cpim": cpim],
					identity: identity,
					clientInfo: clientInfo
				)
				guard let ptm = response["ptm"] as? String, let tk = response["tk"] as? String else {
					throw AnisetteError.provisioningFailed("missing ptm/tk")
				}
				try await _sendJSON(socket, ["ptm": ptm, "tk": tk])

			case "ProvisioningSuccess":
				guard
					let adiString = message["adi_pb"] as? String,
					let adiPb = Data(base64Encoded: adiString)
				else {
					throw AnisetteError.provisioningFailed("missing adi_pb")
				}
				identity.adiPb = adiPb
				identity.save()
				Logger.misc.info("Anisette: provisioning succeeded")
				return identity

			default:
				let result = message["result"] as? String ?? "unknown"
				let detail = message["message"] as? String ?? ""
				throw AnisetteError.provisioningFailed("\(result) \(detail)")
			}
		}
	}

	private static func _lookupProvisioningURLs(
		identity: _Identity,
		clientInfo: _ClientInfo
	) async throws -> (start: URL, finish: URL) {
		var request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!)
		identity.applyProvisioningHeaders(to: &request, clientInfo: clientInfo)

		let (data, _) = try await URLSession.shared.data(for: request)
		guard
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let urls = plist["urls"] as? [String: String],
			let start = urls["midStartProvisioning"].flatMap(URL.init(string:)),
			let finish = urls["midFinishProvisioning"].flatMap(URL.init(string:))
		else {
			throw AnisetteError.provisioningFailed("lookup")
		}
		return (start, finish)
	}

	private static func _postProvisioning(
		url: URL,
		request body: [String: Any],
		identity: _Identity,
		clientInfo: _ClientInfo
	) async throws -> [String: Any] {
		var request = URLRequest(url: url)
		request.httpMethod = "POST"
		identity.applyProvisioningHeaders(to: &request, clientInfo: clientInfo)
		request.httpBody = try PropertyListSerialization.data(
			fromPropertyList: ["Header": [String: Any](), "Request": body],
			format: .xml,
			options: 0
		)

		let (data, _) = try await URLSession.shared.data(for: request)
		guard
			let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
			let response = plist["Response"] as? [String: Any]
		else {
			throw AnisetteError.provisioningFailed(url.lastPathComponent)
		}
		if let status = response["Status"] as? [String: Any], let ec = status["ec"] as? Int, ec != 0 {
			throw AnisetteError.provisioningFailed("\(url.lastPathComponent) (\(ec))")
		}
		return response
	}

	private static func _receiveJSON(_ socket: URLSessionWebSocketTask) async throws -> [String: Any] {
		let message = try await socket.receive()
		let data: Data
		switch message {
		case .string(let text): data = Data(text.utf8)
		case .data(let raw): data = raw
		@unknown default: throw AnisetteError.invalidResponse
		}
		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw AnisetteError.invalidResponse
		}
		return json
	}

	private static func _sendJSON(_ socket: URLSessionWebSocketTask, _ object: [String: String]) async throws {
		let data = try JSONSerialization.data(withJSONObject: object)
		try await socket.send(.string(String(decoding: data, as: UTF8.self)))
	}
}

private struct _Identity: Codable {
	let server: String
	let identifier: Data
	let deviceId: String
	var adiPb: Data

	private static let _service = "Feather.appStore.anisette"
	private static let _account = "identity"

	var localUserId: String {
		SHA256.hash(data: identifier).map { String(format: "%02X", $0) }.joined()
	}

	func baseHeaders(clientInfo: AnisetteRemoteClient._ClientInfo) -> [String: String] {
		[
			"X-MMe-Client-Info": clientInfo.clientInfo,
			"X-Apple-I-MD-LU": localUserId,
			"X-Mme-Device-Id": deviceId,
			"X-Apple-I-SRL-NO": "0",
			"X-Apple-I-Client-Time": ISO8601DateFormatter().string(from: Date()),
			"X-Apple-I-TimeZone": TimeZone.current.abbreviation() ?? "UTC",
			"X-Apple-Locale": Locale.current.identifier,
		]
	}

	func applyProvisioningHeaders(to request: inout URLRequest, clientInfo: AnisetteRemoteClient._ClientInfo) {
		for (key, value) in baseHeaders(clientInfo: clientInfo) {
			request.setValue(value, forHTTPHeaderField: key)
		}
		request.setValue(clientInfo.userAgent, forHTTPHeaderField: "User-Agent")
		request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
		request.setValue("*/*", forHTTPHeaderField: "Accept")
	}

	private static var _query: [String: Any] {
		[
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: _service,
			kSecAttrAccount as String: _account,
		]
	}

	static func load(server: String) -> _Identity? {
		var query = _query
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne

		var result: AnyObject?
		guard
			SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
			let data = result as? Data,
			let identity = try? JSONDecoder().decode(_Identity.self, from: data),
			identity.server == server,
			!identity.adiPb.isEmpty
		else {
			return nil
		}
		return identity
	}

	func save() {
		guard let data = try? JSONEncoder().encode(self) else { return }
		Self.delete()
		var attributes = Self._query
		attributes[kSecValueData as String] = data
		attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		let status = SecItemAdd(attributes as CFDictionary, nil)
		if status != errSecSuccess {
			Logger.misc.error("Anisette: failed to store identity (\(status))")
		}
	}

	static func delete() {
		SecItemDelete(_query as CFDictionary)
	}
}

enum AnisetteError: LocalizedError {
	case invalidServerURL
	case invalidResponse
	case serverError(statusCode: Int)
	case missingHeaders
	case identityRejected
	case provisioningFailed(String)

	var errorDescription: String? {
		switch self {
		case .invalidServerURL:
			return "Invalid anisette server URL."
		case .invalidResponse:
			return "The anisette server returned an invalid response."
		case .serverError(let code):
			return "The anisette server returned HTTP \(code). Make sure it supports anisette v3."
		case .missingHeaders:
			return "The anisette server did not provide the required headers."
		case .identityRejected:
			return "The anisette server rejected this device's identity."
		case .provisioningFailed(let step):
			return "Anisette provisioning failed (\(step))."
		}
	}
}
