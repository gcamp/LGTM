import Foundation
import LGTMSync
import Security

/// The pairing, in the keychain: its key is what unlocks everything the Mac sends.
enum PairingKeychain {
    private static var query: [String: Any] {
        [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "me.gcamp.lgtm.phone.pairing",
        kSecAttrAccount as String: "default",
        ]
    }

    static func load() -> Pairing? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing) throws {
        let data = try JSONEncoder().encode(pairing)
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Sealed documents as the relay served them, so the app opens on the last copy before the network answers.
struct DocumentCache: Sendable {
    let folder: URL

    static let shared = DocumentCache(
        folder: URL.cachesDirectory.appending(path: "Documents", directoryHint: .isDirectory))

    func hash(of id: String) -> String? {
        try? String(contentsOf: folder.appending(path: "\(id).hash"), encoding: .utf8)
    }

    func sealed(_ id: String) -> Data? {
        try? Data(contentsOf: folder.appending(path: "\(id).sealed"))
    }

    func store(_ id: String, sealed: Data, hash: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? sealed.write(to: folder.appending(path: "\(id).sealed"), options: [.atomic, .completeFileProtection])
        try? hash.write(to: folder.appending(path: "\(id).hash"), atomically: true, encoding: .utf8)
    }

    func clear() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// An action the user took, and where it stands: sent to the relay, then run (or not) by the Mac.
struct QueuedAction: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable {
        /// Not on the relay yet: the phone couldn't reach it; sent again on the next refresh.
        case unsent
        /// On the relay, waiting for the Mac.
        case queued
        case done, failed, refused

        var isFinished: Bool { self == .done || self == .failed || self == .refused }
    }

    var action: RemoteAction
    var reviewTitle: String
    var state: State
    var message: String?
    var updatedAt: Date
    var id: UUID { action.id }
}

/// The phone's own state between launches: its actions, comments typed but not sent, and the page's saved state.
struct PhoneState: Codable {
    var actions: [QueuedAction] = []
    /// The page's unsent comments, by review key, as the page reported them.
    var draftComments: [String: [JSONValue]] = [:]
    /// Scroll, folds and reply drafts the page saved, by review key.
    var viewStates: [String: String] = [:]

    static let keptActions = 100
    private static var url: URL { URL.applicationSupportDirectory.appending(path: "PhoneState.json") }

    static func load() -> PhoneState {
        guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(PhoneState.self, from: data) else {
            return PhoneState()
        }
        return state
    }

    func save() {
        try? FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.url, options: [.atomic, .completeFileProtection])
    }
}
