/// How the phone follows what the Mac publishes: it holds a request open on the relay, which answers as soon as there is news.
public enum LongPoll {
    /// How many seconds the relay holds a request. Short enough that one a dead connection swallowed is soon given up on.
    public static let hold = 25

    /// How long to wait before asking again. A relay that says "nothing new" at once can't hold requests, so it is polled.
    public static func pause(changed: Bool, after elapsed: Duration) -> Duration {
        changed || elapsed >= .seconds(5) ? .zero : .seconds(5)
    }

    /// The same once `failures` requests in a row failed.
    public static func pause(failures: Int) -> Duration {
        .seconds(min(5 * failures, 30))
    }
}
