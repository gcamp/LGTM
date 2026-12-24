import Foundation

/// How much a trial matters, most urgent first. Claude or the user sets it, and the sidebar can sort by it.
public enum TrialPriority: String, Codable, CaseIterable, Hashable, Sendable {
    case critical, high, medium, low

    public var title: String { rawValue.capitalized }

    /// 0 for the most urgent.
    public var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// Just below the last lit bar's share so rounding never lights the next one.
    public var barValue: Double {
        (Double(Self.allCases.count - rank) - 0.5) / Double(Self.allCases.count)
    }
}
