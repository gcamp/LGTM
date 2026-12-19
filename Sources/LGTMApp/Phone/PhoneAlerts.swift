import Foundation

/// Notifications for the phone through ntfy. The text only names the review ("Claude replied on repo#12"), never code;
/// tapping one opens the review in the iPhone app. Nothing is sent unless a phone is paired and a topic is set.
enum PhoneAlerts {
    struct Message: Equatable {
        var text: String
        /// What tapping opens: `lgtm://review/<key>`, or the app itself.
        var click: URL

        static func claudeReplied(on label: String, review key: String) -> Message {
            Message(text: "Claude replied on \(label)", click: reviewURL(key))
        }

        static func claudePushed(on label: String, review key: String) -> Message {
            Message(text: "Claude pushed new commits on \(label)", click: reviewURL(key))
        }

        static func ciFailed(on label: String, review key: String) -> Message {
            Message(text: "CI failed on \(label)", click: reviewURL(key))
        }

        static func queuedActionsRan(_ count: Int) -> Message {
            Message(text: count == 1 ? "Your queued action ran" : "Your \(count) queued actions ran", click: URL(string: "lgtm://actions")!)
        }
    }

    /// The link that opens a review in the iPhone app.
    static func reviewURL(_ key: String) -> URL {
        var components = URLComponents()
        components.scheme = "lgtm"
        components.host = "review"
        components.path = "/" + key
        return components.url ?? URL(string: "lgtm://")!
    }

    static func post(_ message: Message) {
        guard PhonePairingStore.live.isPaired, let topic = PhonePreferences.ntfyTopicURL else { return }
        let request = request(for: message, topic: topic)
        Task.detached {
            do {
                _ = try await URLSession.shared.data(for: request)
            } catch {
                NSLog("LGTM: couldn't notify the phone: \(error)")
            }
        }
    }

    /// ntfy's publish call: the text as the body, the rest as headers.
    static func request(for message: Message, topic: URL) -> URLRequest {
        var request = URLRequest(url: topic)
        request.httpMethod = "POST"
        request.httpBody = Data(message.text.utf8)
        request.setValue(AppName.display, forHTTPHeaderField: "Title")
        request.setValue(message.click.absoluteString, forHTTPHeaderField: "Click")
        request.setValue("eyes", forHTTPHeaderField: "Tags")
        request.timeoutInterval = 15
        return request
    }
}
