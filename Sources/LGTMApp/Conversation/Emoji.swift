import Foundation

extension ConversationClient {
    @MainActor private static var emojiList: Task<[EmojiCandidate], any Error>?

    /// GitHub's emoji shortcodes, fetched once for the app's lifetime; a failed fetch is retried on the next ask.
    @MainActor static func emojis() async throws -> [EmojiCandidate] {
        let task = emojiList ?? Task { try parseEmojis(Data(try await Shell.run(["gh", "api", "emojis"]).utf8)) }
        emojiList = task
        do { return try await task.value } catch { emojiList = nil; throw error }
    }

    /// `gh api emojis` maps each name to an image whose file names the unicode code points, as in `unicode/1f468-200d-1f469.png`.
    static func parseEmojis(_ data: Data) throws -> [EmojiCandidate] {
        let images = try JSONDecoder().decode([String: String].self, from: data)
        return images.map { name, url in EmojiCandidate(name: name, glyph: emojiGlyph(url), imageURL: url) }
            .sorted { $0.name < $1.name }
    }

    /// The file name leaves out zero-width joiners and variation selectors, so they are put back: a joiner between people
    /// and objects, but not before a keycap, tag, skin tone or a flag's second letter, and FE0F after text-style symbols.
    static func emojiGlyph(_ url: String) -> String? {
        guard let path = URL(string: url)?.path(), path.contains("/unicode/") else { return nil }
        let points = (path as NSString).lastPathComponent.replacing(".png", with: "").split(separator: "-")
        let scalars = points.compactMap { UInt32($0, radix: 16).flatMap(Unicode.Scalar.init) }
        guard !scalars.isEmpty, scalars.count == points.count else { return nil }
        var glyph = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let attaches = scalar == "\u{20E3}" || (0xE0020...0xE007F).contains(scalar.value) || scalar.properties.isEmojiModifier
                || (isRegionalIndicator(scalar) && index > 0 && isRegionalIndicator(scalars[index - 1]))
            if index > 0 && !attaches { glyph.append("\u{200D}") }
            glyph.append(scalar)
            let nextAttaches = index + 1 < scalars.count && scalars[index + 1].properties.isEmojiModifier
            if !attaches && !scalar.properties.isEmojiPresentation && !nextAttaches { glyph.append("\u{FE0F}") }
        }
        return String(glyph)
    }

    private static func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool {
        (0x1F1E6...0x1F1FF).contains(scalar.value)
    }

    /// Up to `limit` shortcodes containing `query`: names starting with it first, then a word in them, shorter names first.
    static func matchingEmoji(_ query: String, in emojis: [EmojiCandidate], limit: Int = 8) -> [EmojiCandidate] {
        let needle = query.lowercased()
        func rank(_ emoji: EmojiCandidate) -> Int? {
            if emoji.name.hasPrefix(needle) { return 0 }
            if emoji.name.contains("_" + needle) { return 1 }
            return emoji.name.contains(needle) ? 2 : nil
        }
        let ranked = emojis.compactMap { emoji in rank(emoji).map { (rank: $0, emoji: emoji) } }
        return ranked.sorted { ($0.rank, $0.emoji.name.count, $0.emoji.name) < ($1.rank, $1.emoji.name.count, $1.emoji.name) }
            .prefix(limit).map(\.emoji)
    }
}
