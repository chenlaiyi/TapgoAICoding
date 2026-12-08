import Foundation

/// The next submission uses the Host's command handlers, never a prompt-only imitation.
enum MobileComposerMode: String, CaseIterable, Codable {
    case message, plan, goal
    var title: String {
        switch self {
        case .message: "普通对话"
        case .plan: "方案模式"
        case .goal: "追求目标"
        }
    }
    var command: String? {
        switch self {
        case .message: nil
        case .plan: "plan"
        case .goal: "goal"
        }
    }
}

/// How a prompt enters a Session that is already running a turn.
enum MobilePromptDelivery: String, Codable {
    /// Wait until the running turn finishes.
    case queue
    /// Hand the message to the running turn as steering.
    case steer
}

struct MobileDraftAttachment: Identifiable, Codable, Equatable {
    var id = UUID()
    let name: String
    let data: Data
    let image: Bool
}

enum MobileComposerFailure: LocalizedError, Equatable {
    case invalidImage, unavailable, draftStorage, rejected(String)
    /// Typed Host RPC refusal carrying its machine error code and optional nested detail code.
    case hostRejected(code: String, message: String?, detailsCode: String? = nil)

    var errorDescription: String? {
        switch self {
        case .invalidImage: "照片格式不可用"
        case .draftStorage: "无法保存本机草稿，请保留输入并重试"
        case .unavailable: "连接不可用或此电脑不支持该操作"
        case .rejected(let message): message
        case .hostRejected(let code, let message, _):
            Self.localizedHostMessage(code: code, fallback: message)
        }
    }

    /// Maps typed Host prompt/command/subagent error codes to actionable Chinese feedback.
    /// - Parameters:
    ///   - code: machine error code returned by the Host RPC envelope.
    ///   - fallback: server message when no specific mapping applies.
    /// - Returns: user-facing Chinese error explanation.
    static func localizedHostMessage(code: String, fallback: String?) -> String {
        switch code {
        case "session/steer-unavailable":
            return "当前回合已结束，未插话；可重新发送"
        case "session/agent-busy":
            return "当前回合已不再支持此操作，请刷新后重试"
        case "session/model-unavailable":
            return "当前模型不可用，请先切换可用模型"
        case "session/attachment-invalid", "subagent/attachment-invalid":
            if let fallback, fallback.localizedCaseInsensitiveContains("does not support image") {
                return "当前模型不支持图片输入，请切换支持视觉的模型或移除图片"
            }
            return fallback ?? "附件超出限制或格式不受支持"
        case "subagent/not-resumable":
            return "此子智能体不支持继续对话"
        case "subagent/unauthorized":
            return "无权向该子智能体发送消息"
        case "subagent/delivery-unavailable":
            return "子智能体当前无法接收消息，请稍后重试"
        case "subagent/model-unavailable":
            return "该模型不可用于此子智能体，请切换其他模型"
        case "subagent/model-selection-unavailable":
            return "当前子智能体暂不支持切换模型"
        case "subagent/model-selection-unconfirmed":
            return "模型切换结果未确认，请刷新查看当前模型"
        default:
            return fallback ?? "连接不可用或此电脑不支持该操作"
        }
    }
}

/// The original payload and delivery identity retained across process restarts.
struct MobilePendingSubmission: Codable, Equatable {
    var requestId = UUID().uuidString
    let text: String
    let mode: MobileComposerMode
    let attachments: [MobileDraftAttachment]
    var delivery: MobilePromptDelivery = .queue
    var awaitingReceipt = false

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The Host deduplicates ordinary session prompts. Commands and child deliveries can only retry before dispatch.
    func canReplay(isSubagent: Bool = false) -> Bool {
        !awaitingReceipt || (mode == .message && !isSubagent)
    }

    /// Errors without a definitive Host refusal leave a dispatched request unresolved.
    func isUnconfirmed(after error: Error) -> Bool {
        guard awaitingReceipt else { return false }
        switch error {
        case MobileComposerFailure.hostRejected(let code, _, _):
            return code.hasPrefix("gateway/") || code.hasSuffix("/not-found")
        case MobileComposerFailure.rejected:
            return false
        default:
            return true
        }
    }
}

/// Whether a send can release the persisted delivery identity.
enum MobileSendOutcome {
    case accepted, rejected, notSent, unconfirmed
}

/// Authenticated wire requests shared by new and existing conversation composers.
@MainActor
struct MobileComposerTransport {
    let session: URLSession
    let origin: URL

    /// Sends one authenticated client request.
    /// - Parameters:
    ///   - method: Host endpoint name.
    ///   - args: Wire arguments for that endpoint.
    ///   - timeout: Request timeout; `nil` keeps the session's default.
    /// - Returns: the endpoint's result value.
    func call(_ method: String, args: [String: Any], timeout: TimeInterval? = nil) async throws -> Any {
        var request = URLRequest(url: origin.appendingPathComponent("api/\(method)"))
        request.httpMethod = "POST"
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "type": "client-request", "rpcId": UUID().uuidString, "method": method, "payload": ["args": args]
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = body["result"] as? [String: Any] else {
            throw MobileComposerFailure.unavailable
        }
        guard result["ok"] as? Bool == true else {
            if let error = result["error"] as? [String: Any],
               let code = error["code"] as? String, !code.isEmpty {
                let details = error["details"] as? [String: Any]
                let detailsCode = details?["code"] as? String
                throw MobileComposerFailure.hostRejected(
                    code: code,
                    message: error["message"] as? String,
                    detailsCode: detailsCode)
            }
            throw MobileComposerFailure.unavailable
        }
        return result["value"] ?? NSNull()
    }

    func content(text: String, attachments: [MobileDraftAttachment], sessionId: String) async throws -> [[String: Any]] {
        var content: [[String: Any]] = []
        for attachment in attachments {
            if attachment.image {
                content.append(["type": "image", "mediaType": "image/jpeg", "data": attachment.data.base64EncodedString(),
                                "name": attachment.name])
            } else {
                var components = URLComponents(url: origin.appendingPathComponent("api/session/uploadFileBinary"),
                                               resolvingAgainstBaseURL: false)
                components?.queryItems = [URLQueryItem(name: "sessionId", value: sessionId),
                                          URLQueryItem(name: "name", value: attachment.name)]
                guard let url = components?.url else { throw MobileComposerFailure.unavailable }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = Self.promptTimeout
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                let (data, response) = try await session.upload(for: request, from: attachment.data)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      result["ok"] as? Bool == true,
                      let value = result["value"] as? [String: Any], let receipt = value["receiptId"] as? String else {
                    throw MobileComposerFailure.rejected("文件上传失败，附件已保留，请重试")
                }
                content.append(["type": "file", "receiptId": receipt])
            }
        }
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        return content
    }

    /// Sends one chat prompt, composer command, or continuable subagent prompt.
    /// - Parameters:
    ///   - text: Message text exactly as typed.
    ///   - attachments: Draft attachments submitted with the text.
    ///   - mode: Composer mode that selects the command path (ignored for subagents).
    ///   - sessionId: Session receiving the message.
    ///   - requestId: Submission identity the Host deduplicates by.
    ///   - delivery: whether a busy Session queues the message or steers the running turn.
    ///   - imageLimits: Host image validation limits.
    ///   - subagent: optional child subagent context; when present, routes through `subagents/prompt`.
    ///   - beforeDelivery: persists the submission after preparation and before the final request.
    func submit(text: String, attachments: [MobileDraftAttachment], mode: MobileComposerMode,
                sessionId: String, requestId: String,
                delivery: MobilePromptDelivery = .queue,
                imageLimits: MobileImageLimits = .fallback,
                subagent: MobileSubagentContext? = nil,
                beforeDelivery: () throws -> Void = {}) async throws {
        if let subagent {
            guard subagent.isContinuable else {
                throw MobileComposerFailure.rejected(subagent.readOnlyNotice)
            }
            try MobileImageNormalizer.validateBatch(attachments, limits: imageLimits)
            let content = try await content(text: text, attachments: attachments, sessionId: subagent.childSessionId)
            try beforeDelivery()
            _ = try await call("subagents/prompt",
                               args: MobileSubagentContext.promptArguments(
                                   childSessionId: subagent.childSessionId,
                                   requestId: requestId,
                                   delivery: delivery,
                                   content: content,
                                   timeZoneIdentifier: TimeZone.current.identifier),
                               timeout: Self.promptTimeout)
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .goal {
            let control = trimmed.lowercased()
            if trimmed.isEmpty || ["clear", "pause", "resume", "edit"].contains(control)
                || control.split(whereSeparator: \.isWhitespace).first == "edit" {
                throw MobileComposerFailure.rejected("请填写具体目标，目标不能只包含控制命令")
            }
        }
        if mode == .plan && trimmed == "off" {
            throw MobileComposerFailure.rejected("请填写具体方案要求；退出方案模式请使用退出按钮")
        }
        try MobileImageNormalizer.validateBatch(attachments, limits: imageLimits)
        let content = try await content(text: text, attachments: attachments, sessionId: sessionId)
        try beforeDelivery()
        if let command = mode.command {
            try await execute(line: "/\(command)\(text.isEmpty ? "" : " " + text)",
                              attachments: content.filter { $0["type"] as? String != "text" }, sessionId: sessionId)
        } else {
            _ = try await call("session/prompt", args: ["request": ["requestId": requestId,
                "sessionId": sessionId, "mode": delivery.rawValue, "content": content,
                "clientTimeZone": TimeZone.current.identifier]], timeout: Self.promptTimeout)
        }
    }

    /// Requests cancellation of a running continuable child subagent via `subagents/interruptByUser`.
    /// - Parameter childSessionId: child Session id.
    func interruptSubagent(childSessionId: String) async throws {
        _ = try await call("subagents/interruptByUser",
                           args: MobileSubagentContext.interruptArguments(childSessionId: childSessionId),
                           timeout: 15)
    }

    /// Switches the model route of a continuable child subagent via `subagents/selectModelByUser`.
    /// - Parameters:
    ///   - childSessionId: child Session id.
    ///   - provider: provider id.
    ///   - model: model id.
    ///   - effort: optional reasoning effort id.
    func selectSubagentModel(childSessionId: String, provider: String, model: String, effort: String?) async throws {
        _ = try await call("subagents/selectModelByUser",
                           args: MobileSubagentContext.selectModelArguments(
                               childSessionId: childSessionId,
                               provider: provider,
                               model: model,
                               reasoningEffort: effort),
                           timeout: 15)
    }

    /// Reads the Host's speech-to-text catalog (`speech/catalog`).
    /// - Parameter timeout: request timeout in seconds.
    /// - Returns: decoded speech catalog.
    func fetchSpeechCatalog(timeout: TimeInterval = 5) async throws -> MobileSpeechCatalog {
        let value = try await call("speech/catalog", args: [:], timeout: timeout)
        guard let catalog = MobileSpeechCatalog.parse(value) else {
            throw MobileComposerFailure.unavailable
        }
        return catalog
    }

    /// Sends canonical 16 kHz mono PCM16 WAV audio to `speech/transcribe`.
    /// - Parameters:
    ///   - wavData: canonical WAV bytes produced by `MobileWaveEncoder`.
    ///   - providerId: optional Host provider id.
    ///   - language: optional BCP-47 / ISO language hint.
    ///   - timeout: transcription request timeout in seconds.
    /// - Returns: transcribed text.
    func transcribeSpeech(wavData: Data, providerId: String? = nil, language: String? = nil,
                          timeout: TimeInterval = 90) async throws -> String {
        var request: [String: Any] = ["audioBase64": wavData.base64EncodedString()]
        if let providerId, !providerId.isEmpty { request["providerId"] = providerId }
        if let language, !language.isEmpty { request["language"] = language }
        let value = try await call("speech/transcribe", args: ["request": request], timeout: timeout)
        guard let object = value as? [String: Any], let text = object["text"] as? String else {
            throw MobileComposerFailure.unavailable
        }
        return text
    }

    /// Plans reading segments for one completed assistant reply via `readAloud/plan`.
    /// - Parameters:
    ///   - sessionId: owning Session id.
    ///   - messageId: assistant message id.
    ///   - timeout: request timeout in seconds.
    /// - Returns: decoded reading plan.
    func planReadAloud(sessionId: String, messageId: String, timeout: TimeInterval = 20) async throws -> MobileReadingPlan {
        let value = try await call("readAloud/plan",
                                   args: ["target": ["sessionId": sessionId, "messageId": messageId]],
                                   timeout: timeout)
        guard let plan = MobileReadingPlan.parse(value) else {
            throw MobileComposerFailure.unavailable
        }
        return plan
    }

    /// Persists the preferred read-aloud voice via `readAloud/configure`.
    /// - Parameters:
    ///   - voice: provider voice id.
    ///   - timeout: request timeout in seconds.
    func configureReadAloud(voice: String, timeout: TimeInterval = 15) async throws {
        _ = try await call("readAloud/configure", args: ["selection": ["voice": voice]], timeout: timeout)
    }

    /// Installs one official or external plugin bundle package on the Host via `pluginManager/installBundle`.
    /// - Parameters:
    ///   - spec: package specifier (for example `"@deepseek-ai/dsh-im-bundle"`).
    ///   - timeout: installation timeout in seconds.
    /// - Returns: Host change result payload.
    func installBundle(spec: String, timeout: TimeInterval = 180) async throws -> [String: Any] {
        let value = try await call("pluginManager/installBundle", args: ["spec": spec], timeout: timeout)
        guard let object = value as? [String: Any] else {
            throw MobileComposerFailure.unavailable
        }
        return object
    }

    /// Requests an empty-content continuation turn for an eligible failed Session.
    /// - Parameters:
    ///   - sessionId: Session eligible for continuation.
    ///   - requestId: deduplication identity reused on timeout retries.
    func continueGeneration(sessionId: String, requestId: String) async throws {
        _ = try await call("session/prompt", args: ["request": [
            "requestId": requestId,
            "sessionId": sessionId,
            "mode": MobilePromptDelivery.queue.rawValue,
            "content": [[String: Any]](),
            "clientTimeZone": TimeZone.current.identifier,
        ]], timeout: Self.promptTimeout)
    }

    /// A message carrying a photo may need longer than the session's default before the Host answers.
    static let promptTimeout: TimeInterval = 120

    func execute(line: String, attachments: [[String: Any]] = [], sessionId: String,
                 timeout: TimeInterval? = nil) async throws {
        let value = try await call("commands/execute", args: ["agentId": sessionId, "line": line,
                                                             "submittedAttachments": attachments], timeout: timeout)
        guard let execution = value as? [String: Any], let result = execution["result"] as? [String: Any] else {
            throw MobileComposerFailure.unavailable
        }
        guard result["kind"] as? String == "success" else {
            throw MobileComposerFailure.rejected(result["text"] as? String ?? "此电脑无法执行该操作")
        }
    }
}
