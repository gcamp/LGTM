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
            struct GitHub: Decodable {
                struct Edit: Decodable { var text: String? }
                var composer: String?
                var replies: [String: String]?
                var editing: Edit?
            }
            var draftText: String?
            var replyDrafts: [String: String]?
            var github: GitHub?
        }
        guard let drafts = try? JSONDecoder().decode(Drafts.self, from: Data(pageState.utf8)) else { return false }
        // An edit in progress counts even when emptied: the user may mean to clear a review's body.
        if drafts.github?.editing != nil { return true }
        let texts = [drafts.draftText ?? "", drafts.github?.composer ?? ""] + (drafts.replyDrafts ?? [:]).values
            + (drafts.github?.replies ?? [:]).values
        return texts.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}
