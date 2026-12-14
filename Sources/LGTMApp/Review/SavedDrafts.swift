import Foundation

/// A review page's saved state, kept across launches while it holds unsent comment or reply text.
enum SavedDrafts {
    private static let key = "savedPageDrafts"

    static func load(_ storageKey: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[storageKey]
    }

    static func save(_ pageState: String?, for storageKey: String) {
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        all[storageKey] = pageState.flatMap { hasDrafts($0) ? $0 : nil }
        UserDefaults.standard.set(all, forKey: key)
    }

    static func hasDrafts(_ pageState: String) -> Bool {
        struct Drafts: Decodable {
            var draftText: String?
            var replyDrafts: [String: String]?
        }
        guard let drafts = try? JSONDecoder().decode(Drafts.self, from: Data(pageState.utf8)) else { return false }
        let texts = [drafts.draftText ?? ""] + (drafts.replyDrafts ?? [:]).values
        return texts.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}
