import Foundation

/// GitHub's "Hide whitespace": each hunk re-diffed with lines compared ignoring all whitespace, like `git diff -w`.
/// It works on the patch alone, so it covers `gh pr diff` too and toggles without a reload.
enum HiddenWhitespace {
    static let contextLines = 3
    /// A hunk whose old × new lines, past their common ends, exceed this is left as is rather than re-diffed.
    static let maxCells = 4_000_000
    /// A larger patch is left as is: it is data, not code to read, and filtering it takes seconds.
    static let maxBytes = 20_000_000

    /// `filter` off the main actor, which a big patch would hold up.
    @concurrent static func filtered(_ patch: String) async -> String {
        filter(patch)
    }

    static func filter(_ patch: String) -> String {
        guard patch.utf8.count <= maxBytes else { return patch }
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        var output: [String] = []
        output.reserveCapacity(lines.count)
        var index = 0
        while index < lines.count {
            guard let header = HunkHeader(lines[index]) else {
                output.append(String(lines[index]))
                index += 1
                continue
            }
            var end = index + 1
            while end < lines.count, let first = lines[end].first, "+- \\".contains(first) { end += 1 }
            output += hunk(header, body: lines[(index + 1)..<end], original: lines[index..<end])
            index = end
        }
        return output.joined(separator: "\n")
    }

    /// The hunk re-diffed as a whole, split where long context now separates changes.
    private static func hunk(_ header: HunkHeader, body: ArraySlice<Substring>, original: ArraySlice<Substring>) -> [String] {
        // "\ No newline at end of file" ties a line to its side; such hunks are rare enough to leave alone.
        if body.contains(where: { $0.first == "\\" }) { return original.map(String.init) }
        let oldSide = body.filter { $0.first != "+" }.map { $0.dropFirst() }
        let newSide = body.filter { $0.first != "-" }.map { $0.dropFirst() }
        let contextCount = body.count { $0.first == " " }
        guard let steps = align(oldSide, newSide), steps.count(where: \.isSame) > contextCount
        else { return original.map(String.init) }
        var rows: [Row] = [], pendingRemoved: [Row] = [], pendingAdded: [Row] = []
        var old = header.oldStart, new = header.newStart
        for step in steps {
            switch step {
            case .removed(let i):
                pendingRemoved.append(Row(sign: "-", text: oldSide[i], old: old, new: new))
                old += 1
            case .added(let j):
                pendingAdded.append(Row(sign: "+", text: newSide[j], old: old, new: new))
                new += 1
            case .same(_, let j):
                rows += pendingRemoved + pendingAdded
                pendingRemoved = []
                pendingAdded = []
                rows.append(Row(sign: " ", text: newSide[j], old: old, new: new))
                old += 1
                new += 1
            }
        }
        rows += pendingRemoved + pendingAdded
        return groups(of: rows).enumerated().flatMap { number, range in
            hunkLines(rows[range], section: number == 0 ? header.section : "")
        }
    }

    /// Ranges of rows to show: each run of changes with up to three lines of context on either side.
    private static func groups(of rows: [Row]) -> [ClosedRange<Int>] {
        let changes = rows.indices.filter { rows[$0].sign != " " }
        guard var start = changes.first, var last = changes.first else { return [] }
        var groups: [ClosedRange<Int>] = []
        for change in changes.dropFirst() {
            if change - last - 1 > 2 * contextLines {
                groups.append(start...last)
                start = change
            }
            last = change
        }
        groups.append(start...last)
        return groups.map { max(0, $0.lowerBound - contextLines)...min(rows.count - 1, $0.upperBound + contextLines) }
    }

    private static func hunkLines(_ rows: ArraySlice<Row>, section: Substring) -> [String] {
        guard let first = rows.first else { return [] }
        let oldCount = rows.count { $0.sign != "+" }, newCount = rows.count { $0.sign != "-" }
        // An empty side's start names the line before the hunk.
        let oldStart = oldCount > 0 ? first.old : first.old - 1, newStart = newCount > 0 ? first.new : first.new - 1
        let header = "@@ -\(range(oldStart, oldCount)) +\(range(newStart, newCount)) @@\(section)"
        return [header] + rows.map { "\($0.sign)\($0.text)" }
    }

    /// Git leaves out a count of one.
    private static func range(_ start: Int, _ count: Int) -> String {
        count == 1 ? "\(start)" : "\(start),\(count)"
    }

    enum Step: Equatable {
        case same(Int, Int), removed(Int), added(Int)

        var isSame: Bool { if case .same = self { true } else { false } }
    }

    /// The longest common subsequence of the two sides by whitespace-free text, as diff steps; nil when too large.
    static func align(_ removed: [Substring], _ added: [Substring]) -> [Step]? {
        let a = removed.map(key), b = added.map(key)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < a.count - prefix, suffix < b.count - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        guard let middle = lcs(a[prefix..<(a.count - suffix)], b[prefix..<(b.count - suffix)]) else { return nil }
        let tail = (0..<suffix).map { Step.same(a.count - suffix + $0, b.count - suffix + $0) }
        return (0..<prefix).map { Step.same($0, $0) } + middle + tail
    }

    private static func lcs(_ a: ArraySlice<String>, _ b: ArraySlice<String>) -> [Step]? {
        let n = a.count, m = b.count
        guard n > 0, m > 0, Set(a).contains(where: Set(b).contains) else {
            return a.indices.map(Step.removed) + b.indices.map(Step.added)
        }
        guard n * m <= maxCells else { return nil }
        // lengths[i * (m + 1) + j]: the LCS length of a's rows from i and b's rows from j.
        var lengths = [Int32](repeating: 0, count: (n + 1) * (m + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lengths[i * (m + 1) + j] = a[a.startIndex + i] == b[b.startIndex + j]
                    ? lengths[(i + 1) * (m + 1) + j + 1] + 1
                    : max(lengths[(i + 1) * (m + 1) + j], lengths[i * (m + 1) + j + 1])
            }
        }
        var steps: [Step] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[a.startIndex + i] == b[b.startIndex + j] {
                steps.append(.same(a.startIndex + i, b.startIndex + j))
                i += 1
                j += 1
            } else if j == m || (i < n && lengths[(i + 1) * (m + 1) + j] >= lengths[i * (m + 1) + j + 1]) {
                steps.append(.removed(a.startIndex + i))
                i += 1
            } else {
                steps.append(.added(b.startIndex + j))
                j += 1
            }
        }
        return steps
    }

    private static func key(_ line: Substring) -> String {
        String(String.UnicodeScalarView(line.unicodeScalars.filter { !$0.properties.isWhitespace }))
    }

    /// One row of a hunk; `old` and `new` are the line numbers the row's sides take, or would take.
    private struct Row {
        var sign: Character
        var text: Substring
        var old: Int
        var new: Int
    }

    private struct HunkHeader {
        var oldStart: Int
        var newStart: Int
        var section: Substring

        init?(_ line: Substring) {
            guard line.hasPrefix("@@ "),
                  let match = line.wholeMatch(of: #/@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*)/#),
                  let old = Int(match.1), let new = Int(match.3)
            else { return nil }
            // Like the page: a side with no lines names the line before the hunk.
            oldStart = old + (match.2.flatMap { Int($0) } == 0 ? 1 : 0)
            newStart = new + (match.4.flatMap { Int($0) } == 0 ? 1 : 0)
            section = match.5
        }
    }
}
