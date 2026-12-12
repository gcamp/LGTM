import Foundation

/// The name the user sees, read from Info.plist's CFBundleName so a rename only touches the plist.
enum AppName {
    static let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "PRDesk"
}
