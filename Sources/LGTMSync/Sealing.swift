import CryptoKit
import Foundation

/// What a sealed blob is, bound into its authentication so the relay can't serve one in place of another.
public enum SealedPurpose: Sendable, Equatable {
    case document(String)
    case action(String)
    case result(String)

    var associatedData: Data {
        switch self {
        case .document(let id): Data("lgtm/v1/document/\(id)".utf8)
        case .action(let id): Data("lgtm/v1/action/\(id)".utf8)
        case .result(let id): Data("lgtm/v1/result/\(id)".utf8)
        }
    }
}

public enum SealingError: Error, Equatable, CustomStringConvertible {
    case unauthentic
    case malformed

    public var description: String {
        switch self {
        case .unauthentic: "It wasn't sealed with this pairing's key."
        case .malformed: "It couldn't be read."
        }
    }
}

/// AES-GCM under the pairing key, over LZFSE-compressed JSON. The relay only ever holds what this produces.
public struct Sealer: Sendable {
    public let key: PairingKey

    public init(key: PairingKey) {
        self.key = key
    }

    public func seal(_ plaintext: Data, as purpose: SealedPurpose) throws -> Data {
        let compressed = try (plaintext as NSData).compressed(using: .lzfse) as Data
        let box = try AES.GCM.seal(compressed, using: key.sealingKey, authenticating: purpose.associatedData)
        guard let combined = box.combined else { throw SealingError.malformed }
        return combined
    }

    public func open(_ sealed: Data, as purpose: SealedPurpose) throws -> Data {
        let compressed: Data
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            compressed = try AES.GCM.open(box, using: key.sealingKey, authenticating: purpose.associatedData)
        } catch {
            throw SealingError.unauthentic
        }
        do {
            return try (compressed as NSData).decompressed(using: .lzfse) as Data
        } catch {
            throw SealingError.malformed
        }
    }

    public func seal(_ value: some Encodable, as purpose: SealedPurpose) throws -> Data {
        try seal(try SyncCoding.encoder.encode(value), as: purpose)
    }

    public func open<T: Decodable>(_ type: T.Type, from sealed: Data, as purpose: SealedPurpose) throws -> T {
        let plaintext = try open(sealed, as: purpose)
        do {
            return try SyncCoding.decoder.decode(type, from: plaintext)
        } catch {
            throw SealingError.malformed
        }
    }

    /// A keyed hash of a document's plaintext: the same content always hashes the same, and the relay can't test guesses.
    public func hash(_ plaintext: Data) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: plaintext, using: key.hashingKey)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The JSON both sides write: sorted keys so the same content hashes the same, dates as seconds.
public enum SyncCoding {
    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
