import CryptoKit
import Foundation

/// The secret the Mac and the phone share, from the pairing QR code. Every other key, and the relay channel, derive from it.
public struct PairingKey: Sendable, Equatable {
    public let data: Data

    public init?(data: Data) {
        guard data.count == 32 else { return nil }
        self.data = data
    }

    public static func generate() -> PairingKey {
        PairingKey(data: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })!
    }

    /// Base64url without padding, for the QR code.
    public var encoded: String { Self.base64url(data) }

    public init?(encoded: String) {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        self.init(data: data)
    }

    /// Where the relay files this pair's documents and actions: unguessable without the key, the same on both sides.
    public var channel: String {
        derived("lgtm relay channel").withUnsafeBytes { Data($0) }.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var sealingKey: SymmetricKey { derived("lgtm sealing") }
    var hashingKey: SymmetricKey { derived("lgtm document hash") }

    public static func == (lhs: PairingKey, rhs: PairingKey) -> Bool { lhs.data == rhs.data }

    private func derived(_ purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: data), salt: Data("lgtm-pairing-v1".utf8), info: Data(purpose.utf8),
            outputByteCount: 32)
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What the QR code carries: the key and the relay to reach. Its `lgtm://pair` URL also opens the app from the Camera.
public struct Pairing: Sendable, Equatable, Codable {
    public var key: PairingKey
    public var relay: URL
    public var macName: String

    public init(key: PairingKey, relay: URL, macName: String) {
        self.key = key
        self.relay = relay
        self.macName = macName
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "lgtm"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "relay", value: relay.absoluteString),
            URLQueryItem(name: "key", value: key.encoded),
            URLQueryItem(name: "mac", value: macName),
        ]
        return components.url!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == "lgtm", url.host()?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        let values = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }) { first, _ in first }
        guard values["v"] == "1", let key = values["key"].flatMap(PairingKey.init(encoded:)),
              let relay = values["relay"].flatMap(URL.init(string:)), let scheme = relay.scheme, ["http", "https"].contains(scheme)
        else { return nil }
        self.init(key: key, relay: relay, macName: values["mac"] ?? "Mac")
    }

    private enum CodingKeys: String, CodingKey { case key, relay, macName }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = PairingKey(encoded: try container.decode(String.self, forKey: .key)) else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "not a pairing key")
        }
        self.key = key
        relay = try container.decode(URL.self, forKey: .relay)
        macName = try container.decode(String.self, forKey: .macName)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key.encoded, forKey: .key)
        try container.encode(relay, forKey: .relay)
        try container.encode(macName, forKey: .macName)
    }
}
