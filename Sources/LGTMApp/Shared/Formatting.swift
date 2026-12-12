import Foundation

extension AttributedString {
    /// `text` with its inline markdown (bold, code, links) applied, or plain when it doesn't parse.
    init(inlineMarkdown text: String) {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        self = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

extension Date {
    /// "5 min ago", as compact as the rows' trailing age needs.
    var shortAge: String {
        formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}
