import Foundation
import LGTMCore

/// The phone settings that aren't secret, in UserDefaults; the pairing key itself is only in the Keychain.
enum PhonePreferences {
    static let relayURLKey = LinkRelay.urlKey
    /// Set while a pairing exists, so an unpaired Mac never reads the Keychain (which can prompt).
    static let pairedKey = LinkRelay.pairedKey
    static let ntfyServerKey = "phoneNtfyServer"
    static let ntfyTopicKey = "phoneNtfyTopic"
    /// How many reviews get a document on the relay; the index still lists every sidebar row.
    static let publishedReviewLimit = 250

    static var relayURL: URL? {
        relayURL(UserDefaults.standard.string(forKey: relayURLKey) ?? "")
    }

    /// An http(s) URL with a host, or nil.
    static func relayURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host() != nil
        else { return nil }
        return url
    }

    /// The ntfy topic URL the Mac posts to, when one is set.
    static var ntfyTopicURL: URL? {
        let defaults = UserDefaults.standard
        let topic = (defaults.string(forKey: ntfyTopicKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topic.isEmpty, let server = relayURL(defaults.string(forKey: ntfyServerKey) ?? "") else { return nil }
        return server.appending(path: topic)
    }

    /// A topic nobody guesses, since anyone who knows it can read and post to it.
    static func newTopic() -> String {
        "lgtm-" + PairingKey.generate().channel.prefix(16)
    }
}

/// The Mac's side of the pairing: the key in the Keychain, and a flag in UserDefaults saying there is one.
struct PhonePairingStore: Sendable {
    static let live = PhonePairingStore(item: KeychainItem(service: "me.gcamp.lgtm.phone-pairing", account: "default"))
    let item: KeychainItem

    var isPaired: Bool { UserDefaults.standard.bool(forKey: PhonePreferences.pairedKey) }

    /// The pairing with the relay URL as set now; nil when unpaired, so nothing phone-related runs.
    func load() -> Pairing? {
        guard isPaired, let relay = PhonePreferences.relayURL,
              let data = try? item.read(), let key = PairingKey(data: data)
        else { return nil }
        return Pairing(key: key, relay: relay, macName: Self.macName)
    }

    /// A new key replaces any old one, so a phone paired before can no longer read or act.
    func pair(relay: URL) throws -> Pairing {
        let key = PairingKey.generate()
        try item.write(key.data)
        UserDefaults.standard.set(relay.absoluteString, forKey: PhonePreferences.relayURLKey)
        UserDefaults.standard.set(true, forKey: PhonePreferences.pairedKey)
        return Pairing(key: key, relay: relay, macName: Self.macName)
    }

    func unpair() {
        try? item.delete()
        UserDefaults.standard.removeObject(forKey: PhonePreferences.pairedKey)
    }

    static var macName: String { Host.current().localizedName ?? "Mac" }
}
