import Foundation

/// Reads the Host's existing projections; per-key cuts prevent late baselines from replacing newer changes.
struct MobileComposerState {
    private var cuts: [String: Int] = [:]
    private(set) var sessionTitle: String?
    private(set) var planActive = false
    private(set) var planPending = false
    private(set) var goalObjective: String?
    private(set) var goalPhase: String?
    private(set) var goalRoundsStarted: Int?
    private(set) var goalMaxRounds: Int?
    private(set) var imageLimits = MobileImageLimits.fallback
    /// Ending sequence of a failed turn eligible for empty-prompt continuation, or nil.
    private(set) var continuationEnding: Int?

    private static let supportedKeys = ["plan", "goal", "title", "imageLimits", "conversationContinuation"]

    mutating func restore(_ baseline: [String: Any]) {
        guard let seq = baseline["asOfSeq"] as? Int, let values = baseline["values"] as? [String: Any] else { return }
        for key in Self.supportedKeys { replace(key, value: values[key], seq: seq) }
    }

    mutating func consume(_ frame: [String: Any]) {
        guard let seq = frame["seq"] as? Int, let changes = frame["changes"] as? [[String: Any]] else { return }
        for change in changes {
            guard let key = change["key"] as? String else { continue }
            replace(key, value: change["val"], seq: seq)
        }
    }

    private mutating func replace(_ key: String, value: Any?, seq: Int) {
        guard Self.supportedKeys.contains(key), seq >= (cuts[key] ?? -1) else { return }
        cuts[key] = seq
        let text = value as? String
        let object = value as? [String: Any]
        switch key {
        case "title": sessionTitle = text.flatMap { $0.isEmpty ? nil : $0 }
        case "plan":
            planActive = object?["active"] as? Bool ?? false
            planPending = object?["pending"] as? Bool ?? false
        case "goal":
            let goal = object?["goal"] as? [String: Any]
            goalObjective = goal?["objective"] as? String
            goalPhase = goal?["phase"] as? String
            goalRoundsStarted = object?["roundsStarted"] as? Int
            goalMaxRounds = goal?["maxGoalRounds"] as? Int
        case "imageLimits":
            if let object, let limits = MobileImageLimits(wire: object) { imageLimits = limits }
        case "conversationContinuation":
            continuationEnding = MobileWireValue.int(value)
        default: break
        }
    }
}
