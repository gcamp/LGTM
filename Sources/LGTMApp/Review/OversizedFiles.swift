import Foundation

/// Cuts each file's diff to about what GitHub agrees to show, so one data file can't stall the app and the page.
enum OversizedFiles {
    static let maxLines = 20_000
    static let maxBytes = 1_000_000

    /// A shortened file, by its position in the patch, with the counts its whole diff has.
    struct CutFile: Encodable, Hashable, Sendable {
        var index: Int
        var adds: Int
        var dels: Int
    }

    /// `diff` with its oversized files cut, off the main actor.
    @concurrent static func cut(_ diff: LoadedDiff) async -> LoadedDiff {
        var diff = diff
        (diff.patch, diff.cut) = cut(diff.patch)
        return diff
    }

    static func cut(
        _ patch: String, maxLines: Int = maxLines, maxBytes: Int = maxBytes
    ) -> (patch: String, files: [CutFile]) {
        var patch = patch
        return patch.withUTF8 { bytes in
            var scanner = Scanner(bytes: bytes, maxLines: maxLines, maxBytes: maxBytes)
            return scanner.scan()
        } ?? (patch, [])
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        let maxLines: Int
        let maxBytes: Int
        private var output: [UInt8] = []
        private var copied = 0          // the patch up to here is in `output`, or was cut
        private var files: [CutFile] = []
        private var index = -1
        // The file being read.
        private var bodyStart: Int?     // its first hunk
        private var cutStart: Int?
        private var lines = 0, linesKept = 0, adds = 0, dels = 0

        init(bytes: UnsafeBufferPointer<UInt8>, maxLines: Int, maxBytes: Int) {
            self.bytes = bytes
            self.maxLines = maxLines
            self.maxBytes = maxBytes
        }

        /// Nil when every file fits.
        mutating func scan() -> (String, [CutFile])? {
            var start = 0
            while start < bytes.count {
                let end = lineEnd(from: start)
                if hasPrefix("diff --git ", at: start) {
                    finishFile(at: start)
                    index += 1
                } else {
                    read(start..<end)
                }
                start = end
            }
            finishFile(at: bytes.count)
            guard !files.isEmpty else { return nil }
            output += bytes[copied...]
            return (String(decoding: output, as: UTF8.self), files)
        }

        private mutating func read(_ line: Range<Int>) {
            if bodyStart == nil {
                guard hasPrefix("@@ ", at: line.lowerBound) else { return }
                bodyStart = line.lowerBound
            }
            if cutStart == nil, lines >= maxLines || line.upperBound - (bodyStart ?? 0) > maxBytes {
                cutStart = line.lowerBound
                linesKept = lines
            }
            lines += 1
            switch bytes[line.lowerBound] {
            case UInt8(ascii: "+"): adds += 1
            case UInt8(ascii: "-"): dels += 1
            default: break
            }
        }

        private mutating func finishFile(at end: Int) {
            if let cutStart {
                output += bytes[copied..<cutStart]
                // Written as git's own notes are, which every version of the page shows.
                output += "\\ Too big to show in full: \((lines - linesKept).formatted()) more lines\n".utf8
                copied = end
                files.append(CutFile(index: index, adds: adds, dels: dels))
            }
            bodyStart = nil
            cutStart = nil
            (lines, linesKept, adds, dels) = (0, 0, 0, 0)
        }

        /// Just past the line's newline.
        private func lineEnd(from start: Int) -> Int {
            guard let base = bytes.baseAddress, let newline = memchr(base + start, 0x0A, bytes.count - start) else { return bytes.count }
            return UnsafeRawPointer(newline) - UnsafeRawPointer(base) + 1
        }

        private func hasPrefix(_ prefix: StaticString, at start: Int) -> Bool {
            guard let base = bytes.baseAddress, bytes.count - start >= prefix.utf8CodeUnitCount else { return false }
            return memcmp(base + start, prefix.utf8Start, prefix.utf8CodeUnitCount) == 0
        }
    }
}
