import Foundation

/// A focus period that ran to its end: what the panel and the notification say about it, and
/// what "What did I miss?" tells the agent.
public struct FinishedFocus: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let blocked: BlockSelection
    public init(start: Date, end: Date, blocked: BlockSelection) {
        self.start = start; self.end = end; self.blocked = blocked
    }

    public var minutes: Int { max(1, Int((end.timeIntervalSince(start) / 60).rounded())) }

    /// "45 min", "1 hour", "90 min", "2 hours", "2 h 30 min".
    public var length: String {
        if minutes == 60 { return "1 hour" }
        if minutes < 120 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) hours" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// Says only what was blocked: a websites-only session never closed an app.
    public var openAgain: String {
        let what = blocked.applications.isEmpty ? "sites" : blocked.websites.isEmpty ? "apps" : "apps and sites"
        return "Your \(what) are open again."
    }

    /// The end is news on the day it happened, not when the panel opens the next morning.
    public func isNews(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        calendar.isDate(end, inSameDayAs: now)
    }
}
