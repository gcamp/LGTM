import Foundation
import LGTMCore

extension Error {
    /// What to show for a failed command or operation: a command's own message, else the error's description.
    var userMessage: String {
        if let failure = self as? Shell.Failure { return failure.message }
        return (self as? LocalizedError)?.errorDescription ?? String(describing: self)
    }
}
