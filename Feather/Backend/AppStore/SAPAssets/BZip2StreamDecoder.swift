//
//  BZip2StreamDecoder.swift
//  Feather
//

import Foundation
import SWCompression

final class BZip2StreamDecoder {

    enum BZip2Error: LocalizedError {
        case decompressFailed
        case emptyInput

        var errorDescription: String? {
            switch self {
            case .decompressFailed: return "BZip2 decompression failed"
            case .emptyInput:       return "Empty input data for BZip2 decompression"
            }
        }
    }

    static func decompress(data: Data) throws -> Data {
        guard !data.isEmpty else {
            throw BZip2Error.emptyInput
        }
        return try BZip2.decompress(data: data)
    }

    static func decompress(data: Data, to outputURL: URL) throws {
        guard !data.isEmpty else {
            throw BZip2Error.emptyInput
        }

        let decompressed = try BZip2.decompress(data: data)
        try decompressed.write(to: outputURL, options: .atomic)
    }

    static func decompress(from inputURL: URL, to outputURL: URL) throws {
        let inputData = try Data(contentsOf: inputURL)
        try decompress(data: inputData, to: outputURL)
    }
}
