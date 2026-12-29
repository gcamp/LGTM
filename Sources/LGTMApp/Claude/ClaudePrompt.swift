import Foundation

/// A question for `claude -p`, which only reads and answers: it has no tools and keeps no session.
struct ClaudePrompt<Answer: Decodable & Sendable>: Sendable {
    var model: String
    var instructions: String
    var schema: String
    var timeout: Duration = .seconds(300)

    @concurrent func ask(_ prompt: String) async throws -> Answer {
        let command = [
            "claude", "-p", "--model", model, "--safe-mode", "--tools", "", "--no-session-persistence", "--output-format", "json",
            "--system-prompt", instructions, "--json-schema", schema,
        ]
        do {
            return try Self.answer(in: await Shell.run(
                command, in: NSTemporaryDirectory(), stdin: prompt, environment: .withoutClaudeSession, timeout: timeout))
        } catch let failure as Shell.Failure {
            if failure.status == 127 { throw ClaudePromptError(description: "claude was not found.") }
            // It explains itself in the same JSON, e.g. that nobody is logged in.
            throw ClaudePromptError(description: Self.result(in: failure.stdout) ?? failure.message)
        }
    }

    private struct Output: Decodable {
        var structured_output: Answer?
        var result: String?
    }

    static func answer(in output: String) throws -> Answer {
        guard let answer = try? JSONDecoder().decode(Output.self, from: Data(output.utf8)).structured_output else {
            throw ClaudePromptError(description: result(in: output) ?? "Claude's answer wasn't readable.")
        }
        return answer
    }

    private static func result(in output: String) -> String? {
        (try? JSONDecoder().decode(Output.self, from: Data(output.utf8)))?.result.flatMap { $0.isEmpty ? nil : $0 }
    }
}

struct ClaudePromptError: Error, CustomStringConvertible {
    var description: String
}
