import Foundation

/// Parsed context-window budget for both the settings sheet and the optional in-chat usage pill.
struct MobileContextUsage: Equatable {
    let contextWindow: Int
    let projectedTokens: Int

    /// Tokens remaining in the model's context window, clamped at zero.
    var remainingTokens: Int { max(0, contextWindow - projectedTokens) }

    /// Percentage of the context window still available, from 0 to 100.
    var remainingPercent: Int {
        guard contextWindow > 0 else { return 0 }
        let ratio = Double(remainingTokens) / Double(contextWindow)
        return min(100, max(0, Int((ratio * 100).rounded())))
    }

    /// Whether remaining context is low enough to highlight as a warning.
    var isLow: Bool { remainingPercent <= 20 }

    /// Detailed line shown in Session settings.
    var detailedText: String {
        "上下文可用约 \(remainingTokens.formatted()) / \(contextWindow.formatted()) tokens"
    }

    /// Compact label shown inside the conversation when context-usage display is enabled.
    var compactText: String {
        "上下文余 \(remainingPercent)% · \(Self.compactTokens(remainingTokens))"
    }

    /// Decodes the Host `contextPressure` projection value.
    /// - Parameter wire: projection object from `session/follow` or `session/observeProjections`.
    /// - Returns: decoded usage when `contextWindow > 0` and `projectedTokens >= 0`.
    static func decode(_ wire: [String: Any]?) -> MobileContextUsage? {
        guard let wire,
              let window = MobileWireValue.int(wire["contextWindow"]), window > 0,
              let projected = MobileWireValue.int(wire["projectedTokens"]), projected >= 0 else {
            return nil
        }
        return MobileContextUsage(contextWindow: window, projectedTokens: projected)
    }

    /// Formats a token count cleanly for compact UI pills (e.g. `128k`, `1.2M`, `850`).
    /// - Parameter count: non-negative token count.
    /// - Returns: compact human-readable token string.
    static func compactTokens(_ count: Int) -> String {
        let value = max(0, count)
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 10_000 {
            return "\(value / 1_000)k"
        }
        if value >= 1_000 {
            return String(format: "%.1fk", Double(value) / 1_000)
        }
        return "\(value)"
    }
}
