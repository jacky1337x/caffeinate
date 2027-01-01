import Foundation

/// Wire frame types placed immediately after the 4-byte length prefix.
public enum WireFrameType: UInt8, Sendable {
    /// Cleartext handshake envelope (only valid before E2EE session establishment).
    case handshake = 0x01
    /// ChaCha20-Poly1305 encrypted application record (`WireMessage`).
    case encryptedApp = 0x02
}

public enum WireFramingError: Error, LocalizedError, Sendable {
    case frameTooLarge(Int)
    case emptyFrame
    case unknownFrameType(UInt8)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let size):
            return String(localized: "Frame exceeds the size limit (\(String(size)) bytes).", bundle: .module)
        case .emptyFrame:
            return String(localized: "Received an empty frame.", bundle: .module)
        case .unknownFrameType(let byte):
            return String(localized: "Unknown frame type (0x\(String(format: "%02X", byte))).", bundle: .module)
        }
    }
}

/// Binary framing utilities: `[UInt32 BE length][UInt8 frameType][payload]`.
/// `length` equals `1 + payload.count`.
public enum WireFraming {
    public static let headerLength = 4
    public static let maxFrameBodyLength = 1_048_576 // 1 MiB ceiling against memory DoS

    public static func encodeFrame(type: WireFrameType, payload: Data) throws -> Data {
        let bodyLength = 1 + payload.count
        guard bodyLength <= maxFrameBodyLength else {
            throw WireFramingError.frameTooLarge(bodyLength)
        }
        var lengthBE = UInt32(bodyLength).bigEndian
        var frame = Data(capacity: headerLength + bodyLength)
        frame.append(Data(bytes: &lengthBE, count: headerLength))
        frame.append(type.rawValue)
        frame.append(payload)
        return frame
    }

    public static func decodeHeader(_ header: Data) throws -> Int {
        guard header.count == headerLength else {
            throw WireFramingError.emptyFrame
        }
        let value: UInt32 = header.reduce(0) { ($0 << 8) | UInt32($1) }
        let length = Int(value)
        guard length >= 1 else {
            throw WireFramingError.emptyFrame
        }
        guard length <= maxFrameBodyLength else {
            throw WireFramingError.frameTooLarge(length)
        }
        return length
    }

    public static func decodeBody(_ body: Data) throws -> (WireFrameType, Data) {
        guard let first = body.first else {
            throw WireFramingError.emptyFrame
        }
        guard let type = WireFrameType(rawValue: first) else {
            throw WireFramingError.unknownFrameType(first)
        }
        let payload = body.dropFirst()
        return (type, Data(payload))
    }

    public static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    public static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
