//
//  FetchService.swift
//  Loader
//
//  Created by samara on 14.03.2025.
//

import Foundation

// MARK: - Class
public class NBFetchService {
	
	public enum NBFetchServiceError: Error, LocalizedError {
		case invalidURL
		case networkError(Error)
		case noData
		case parsingError(Error)
		
		public var errorDescription: String? {
			switch self {
			case .invalidURL: NSLocalizedString("The URL is invalid.", comment: "")
			case .networkError(let error): String(format: NSLocalizedString("Network error: %@", comment: ""), error.localizedDescription)
			case .noData: NSLocalizedString("No data received.", comment: "")
			case .parsingError(let error): String(format: NSLocalizedString("Failed to parse data: %@", comment: ""), error.localizedDescription)
			}
		}
	}
	
	public init() {}
}

// MARK: - Class extension: fetch
extension NBFetchService {
	/// The requests to try for a URL, in order: a response that isn't 2xx moves on to the next one, and the last one's result is what you get.
	/// Without it, or when it returns nothing, the URL is fetched on its own.
	nonisolated(unsafe) public static var requestChain: (@Sendable (URL) -> [URLRequest])?

	public func fetch<T: Decodable>(
		from urlString: String,
		completion: @escaping (Result<T, Error>) -> Void
	) {
		guard let url = URL(string: urlString) else {
			completion(.failure(NBFetchServiceError.invalidURL))
			return
		}
		
		fetch(from: url, completion: completion)
	}
	
	public func fetch<T: Decodable>(
		from url: URL,
		completion: @escaping (Result<T, Error>) -> Void
	) {
		DispatchQueue.global(qos: .userInitiated).async {
			var requests = Self.requestChain?(url) ?? []
			if requests.isEmpty {
				requests = [URLRequest(url: url)]
			}
			for index in requests.indices {
				requests[index].cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
			}
			self._perform(requests[...], completion: completion)
		}
	}

	private func _perform<T: Decodable>(
		_ requests: ArraySlice<URLRequest>,
		completion: @escaping (Result<T, Error>) -> Void
	) {
		guard let request = requests.first else { return }
		let remaining = requests.dropFirst()

		let task = URLSession.shared.dataTask(with: request) { data, response, error in
			if
				!remaining.isEmpty,
				let status = (response as? HTTPURLResponse)?.statusCode,
				!(200..<300).contains(status)
			{
				self._perform(remaining, completion: completion)
				return
			}

			if let error = error {
				completion(.failure(NBFetchServiceError.networkError(error)))
				return
			}
			
			guard let data = data else {
				completion(.failure(NBFetchServiceError.noData))
				return
			}
			
			do {
				let decoder = JSONDecoder()
				let decodedData = try decoder.decode(T.self, from: data)
				completion(.success(decodedData))
			} catch {
				completion(.failure(NBFetchServiceError.parsingError(error)))
			}
		}
		
		task.resume()
	}
}
