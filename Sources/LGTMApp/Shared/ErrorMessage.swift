import Foundation

extension Error {
    /// What to show the user for a failed command or operation, with a fix for gh's common setup failures.
    var userMessage: String {
        if let failure = self as? Shell.Failure { return failure.messageWithSetupHint }
        if let localized = (self as? LocalizedError)?.errorDescription { return localized }
        if type(of: self) is NSError.Type { return (self as NSError).localizedDescription }
        return String(describing: self)
    }
}

extension Shell.Failure {
    fileprivate var messageWithSetupHint: String {
        guard command == "gh" || command.hasPrefix("gh ") else { return message }
        if stderr.contains("auth login") { return "gh is not logged in. Run `gh auth login`." }
        if status == 127 { return "gh was not found. Install it with `brew install gh`." }
        return message
    }
}
