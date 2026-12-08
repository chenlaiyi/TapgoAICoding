import Foundation

/// Identifies a child subagent session opened from a parent conversation on iOS.
struct MobileSubagentContext: Identifiable, Equatable {
    let parentSessionId: String
    let childSessionId: String
    /// `"continuable"`, `"one-shot"`, `"external"`, or `"unknown"`.
    let mode: String
    let displayName: String

    var id: String { childSessionId }

    /// Only continuable local children accept user prompts, image attachments, and model switching.
    var isContinuable: Bool { mode == "continuable" }

    /// One-shot and unknown-mode children are readable transcripts without a live composer.
    var isReadOnly: Bool { !isContinuable }

    /// External runs have no local child Session log to open.
    var isLocalOpenable: Bool { mode != "external" }

    /// Localized badge shown in the child chat header and subagent sheet.
    var modeLabel: String {
        Self.localizedMode(mode)
    }

    var headerBadge: String {
        "子智能体 · \(modeLabel)"
    }

    var readOnlyNotice: String {
        switch mode {
        case "one-shot":
            return "此单次任务子智能体仅支持查看执行记录"
        default:
            return "当前子智能体模式仅支持查看记录"
        }
    }

    /// Maps upstream `SubagentCatalogEntry.mode` values to concise Chinese labels.
    /// - Parameter mode: raw mode string (`"continuable"`, `"one-shot"`, `"external"`, `"unknown"`).
    /// - Returns: localized Chinese mode label.
    static func localizedMode(_ mode: String) -> String {
        switch mode {
        case "continuable", "persistent": return "可续接"
        case "one-shot": return "单次任务"
        case "external": return "外部执行"
        case "unknown": return "未知模式"
        default: return mode
        }
    }

    /// Builds a child context from a parent catalog entry.
    /// - Parameters:
    ///   - entry: parent catalog entry.
    ///   - parentSessionId: owning parent session id.
    /// - Returns: subagent navigation context, or `nil` for external non-local runs.
    static func from(entry: MobileSubagentEntry, parentSessionId: String) -> MobileSubagentContext? {
        guard entry.mode != "external" else { return nil }
        return MobileSubagentContext(
            parentSessionId: parentSessionId,
            childSessionId: entry.id,
            mode: entry.mode,
            displayName: entry.displayName)
    }

    /// Builds the `subagents/prompt` RPC arguments for a continuable child.
    /// - Parameters:
    ///   - childSessionId: target child session id.
    ///   - requestId: deduplication identity minted before sending.
    ///   - delivery: `"queue"` or `"steer"`.
    ///   - content: prompt content parts (text, images, uploaded files).
    ///   - timeZoneIdentifier: IANA time zone identifier.
    /// - Returns: named RPC arguments for `subagents/prompt`.
    static func promptArguments(
        childSessionId: String,
        requestId: String,
        delivery: MobilePromptDelivery,
        content: [[String: Any]],
        timeZoneIdentifier: String
    ) -> [String: Any] {
        [
            "request": [
                "requestId": requestId,
                "childSessionId": childSessionId,
                "delivery": delivery.rawValue,
                "content": content,
                "clientTimeZone": timeZoneIdentifier,
            ]
        ]
    }

    /// Builds the `subagents/interruptByUser` RPC arguments.
    /// - Parameter childSessionId: target child session id.
    /// - Returns: named RPC arguments for `subagents/interruptByUser`.
    static func interruptArguments(childSessionId: String) -> [String: Any] {
        ["childSessionId": childSessionId]
    }

    /// Builds the `subagents/selectModelByUser` RPC arguments.
    /// - Parameters:
    ///   - childSessionId: target child session id.
    ///   - provider: provider id.
    ///   - model: model id.
    ///   - reasoningEffort: optional reasoning effort id.
    /// - Returns: named RPC arguments for `subagents/selectModelByUser`.
    static func selectModelArguments(
        childSessionId: String,
        provider: String,
        model: String,
        reasoningEffort: String?
    ) -> [String: Any] {
        var request: [String: Any] = [
            "childSessionId": childSessionId,
            "provider": provider,
            "model": model,
        ]
        if let reasoningEffort { request["reasoningEffort"] = reasoningEffort }
        return ["request": request]
    }
}
