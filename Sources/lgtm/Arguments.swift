import Foundation

/// A mistake in how `lgtm` was called; it prints with a pointer to `--help` and exits 2.
struct UsageError: Error, CustomStringConvertible, Equatable {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var description: String { message }
}

/// The options after a subcommand: `options` take one value, `lists` every value up to the next option (and may repeat),
/// `switches` none. `--name=value` works for both kinds that take values.
struct Arguments {
    private(set) var positional: [String] = []
    private var values: [String: [String]] = [:]
    private var switchesSet: Set<String> = []

    init(_ args: [String], command: String, options: Set<String> = [], lists: Set<String> = [], switches: Set<String> = []) throws {
        var index = 0
        while index < args.count {
            let argument = args[index]
            index += 1
            guard argument.hasPrefix("--"), argument.count > 2 else {
                positional.append(argument)
                continue
            }
            var name = String(argument.dropFirst(2))
            var inline: String?
            if let equals = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            }
            if switches.contains(name) {
                guard inline == nil else { throw UsageError("--\(name) takes no value") }
                switchesSet.insert(name)
            } else if options.contains(name) {
                if let inline {
                    values[name, default: []].append(inline)
                } else {
                    guard index < args.count, !args[index].hasPrefix("--") else { throw UsageError("--\(name) needs a value") }
                    values[name, default: []].append(args[index])
                    index += 1
                }
            } else if lists.contains(name) {
                var taken = inline.map { [$0] } ?? []
                while inline == nil, index < args.count, !args[index].hasPrefix("--") {
                    taken.append(args[index])
                    index += 1
                }
                guard !taken.isEmpty else { throw UsageError("--\(name) needs at least one value") }
                values[name, default: []] += taken
            } else {
                throw UsageError("Unknown option --\(name) for `lgtm \(command)`")
            }
        }
    }

    /// The last value given for `name`.
    func value(_ name: String) -> String? {
        values[name]?.last
    }

    /// Every value given for `name`, or nil when it wasn't given at all.
    func list(_ name: String) -> [String]? {
        values[name]
    }

    func isSet(_ name: String) -> Bool {
        switchesSet.contains(name)
    }

    /// The single positional argument, e.g. an id.
    func operand(_ name: String, command: String) throws -> String {
        guard positional.count == 1 else {
            throw UsageError(positional.isEmpty ? "`lgtm \(command)` needs <\(name)>" : "Unexpected arguments: \(positional.dropFirst().joined(separator: " "))")
        }
        return positional[0]
    }

    func noOperands(command: String) throws {
        guard positional.isEmpty else { throw UsageError("Unexpected arguments for `lgtm \(command)`: \(positional.joined(separator: " "))") }
    }
}
