import Foundation

/// The phone relay as links use it: once a phone is paired, its web links open LGTM on both devices.
public enum LinkRelay {
    /// The app's preferences, which `lgtm` reads too.
    private static let appDomain = "me.gcamp.PRDesk"
    public static let urlKey = "phoneRelayURL"
    public static let pairedKey = "phonePaired"

    /// The paired relay, or nil without one. Tests never see the user's.
    public static var current: URL? {
        LGTMPaths.isTesting ? nil : relay(paired: preference(pairedKey), url: preference(urlKey))
    }

    static func relay(paired: Any?, url: Any?) -> URL? {
        guard paired as? Bool == true, let text = url as? String,
              let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil
        else { return nil }
        return url
    }

    private static func preference(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, appDomain as CFString)
    }
}
