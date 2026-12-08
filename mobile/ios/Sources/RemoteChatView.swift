import SwiftUI
import UIKit
import WebKit
import os

private struct ChatLine: Identifiable, Equatable {
    let id: Int
    let role: String
    var text: String
    var reasoning: String?
    var attachments: [MobileMessageAttachment] = []
    var activities: [MobileChatActivity] = []
    var turn: Int?
    var startedAt: TimeInterval?
    var endedAt: TimeInterval?
    var endReason: String?
    var mergedEventIds: Set<Int> = []
    var messageID: String?
    var timestamp: Double?
    var changesSequence: Int?
    var endSequence: Int?
    var step: Int?
    var lastActivityAt: TimeInterval?
    /// Paths this turn declared as final deliverables.
    var deliverables: [String] = []
    var live = false
    var interrupted = false
    var presentationID: String {
        if role == "assistant", let turn, let step { return "assistant-\(turn)-\(step)" }
        if role == "process", let turn, let step { return "process-\(turn)-\(step)" }
        return "event-\(id)"
    }

    init(id: Int, role: String, text: String, reasoning: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.reasoning = reasoning
    }
}

private struct RemotePermission: Identifiable {
    let id: String
    let name: String
    let description: String
}

@MainActor
private final class RemoteChat: ObservableObject {
    private let connectionLog = Logger(subsystem: "com.devtools.terminalSimple", category: "remote-chat")
    @Published var lines: [ChatLine] = []
    @Published private(set) var subagents: [MobileSubagentEntry] = []
    @Published private(set) var liveSubagentMode: String?
    @Published var speechCatalog: MobileSpeechCatalog?
    @Published private(set) var hasOlderHistory = false
    @Published private(set) var loadingOlderHistory = false
    private var oldestSequence: Int?
    @Published var nextPrompts = MobileNextPrompts()
    @Published var toolOutputs: [String: MobileToolOutput] = [:]
    @Published var toolOutputUnavailable = false
    @Published var feedbackItems: [String: MobileMessageFeedback] = [:]
    @Published var feedbackLoaded = false
    @Published var feedbackPending: String?
    @Published var feedbackPendingRating: MobileMessageFeedback.Rating?
    @Published var feedbackError: String?
    @Published var feedbackIssueMessageID: String?
    @Published var forkPending: Int?
    @Published var forkUnknown: Set<Int> = []
    private var feedbackLoading = false
    private var feedbackTouched: Set<String> = []
    private var jobStreams: [String: String] = [:]
    private var issuedJobStreams: Set<String> = []
    private var visibleJobs: [String: String] = [:]
    private var toolOutputOrder: [String] = []
    @Published var loading = true
    @Published var isFork = false
    @Published var sending = false
    #if DEBUG
    @Published var testSendPending = false
    private var testSendCompletion: CheckedContinuation<Bool, Never>?
    @Published var testModelPending = false
    private var testModelCompletion: CheckedContinuation<Bool, Never>?

    private var testOutputBatch = 0
    private var testReplyIndex = 0
    private var testStreamStep = 0
    private var testAssistantBatch = 0
    private var testFeedbackRecords: [String: [String: Any]] = [:]

    func appendTestToolOutput() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--dsh-mobile-test-tool-output"), arguments.indices.contains(index + 1),
              let data = arguments[index + 1].data(using: .utf8),
              let batches = try? JSONSerialization.jsonObject(with: data) as? [[[String: Any]]],
              batches.indices.contains(testOutputBatch), let owner = sessionId else { return }
        let bindings = Set(lines.flatMap { $0.activities.flatMap(\.jobIDs) })
        for item in batches[testOutputBatch] {
            guard let id = item["jobId"] as? String, bindings.contains(id), let frame = item["frame"] as? [String: Any] else { continue }
            if toolOutputs[id] == nil { toolOutputs[id] = MobileToolOutput(id: id, owner: owner) }
            toolOutputs[id]?.receive(frame)
        }
        testOutputBatch += 1
    }

    func completeTestModelSelection() {
        let success = ProcessInfo.processInfo.arguments.contains("model-success")
        testModelCompletion?.resume(returning: success)
        testModelCompletion = nil
        testModelPending = false
    }

    func completeTestSend() {
        let succeeds = ProcessInfo.processInfo.arguments.contains("controlled-success")
            || ProcessInfo.processInfo.arguments.contains("controlled-timeout")
        testSendCompletion?.resume(returning: succeeds)
        testSendCompletion = nil
        testSendPending = false
    }

    func appendTestReply() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--dsh-mobile-test-append"),
              arguments.indices.contains(index + 1),
              let data = arguments[index + 1].data(using: .utf8),
              let replies = try? JSONDecoder().decode([String].self, from: data),
              replies.indices.contains(testReplyIndex) else { return }
        if !liveActive { receiveStream(["type": "start"]) }
        receiveStream(["type": "chunk", "chunk": ["type": "text-delta", "text": replies[testReplyIndex]]])
        testReplyIndex += 1
    }

    func appendTestAssistantBatch() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--dsh-mobile-test-assistant-batches"), arguments.indices.contains(index + 1),
              let data = arguments[index + 1].data(using: .utf8),
              let batches = try? JSONSerialization.jsonObject(with: data) as? [[[String: Any]]],
              batches.indices.contains(testAssistantBatch) else { return }
        for item in batches[testAssistantBatch] {
            if let frame = item["stream"] as? [String: Any] { receiveStream(frame) }
            if let event = item["event"] as? [String: Any] {
                if assistantStream.matches(event), let seq = event["seq"] as? Int {
                    pendingAssistantEvents[seq] = event
                } else {
                    var projected = lines
                    Self.consume(event, into: &projected, owner: sessionId)
                    lines = projected
                    if let seq = event["seq"] as? Int, ["assistant/message", "assistant/attempt"].contains(event["type"] as? String ?? "") {
                        seenAssistantSettlements.insert(seq)
                    }
                    if event["type"] as? String == "turn/end" {
                        assistantStream.retire()
                        publishStream(immediate: true)
                    }
                }
            }
        }
        testAssistantBatch += 1
    }

    private static func debugQueueState() -> MobileQueueState? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--dsh-mobile-test-state"),
              arguments.indices.contains(index + 1),
              let data = arguments[index + 1].data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return MobileQueueState.decode(value)
    }
    #endif
    @Published var error: String?
    @Published var models: [MobileModel] = []
    @Published var selectedModel: String?
    @Published var selectedEffort: String?
    @Published var selectingModelID: String?
    @Published var modelSelectionError: String?
    @Published var permissions: [RemotePermission] = []
    @Published var selectedPermission: String?
    @Published var funds = MobileBalanceSnapshot()
    @Published var balancesLoading = false
    private var balanceRevision = UUID()
    var balance: String? { funds.available(provider: selectedModel?.split(separator: "/").first.map(String.init)) }

    /// Balance shown beside one provider's model section.
    /// - Parameter provider: model provider id.
    /// - Returns: the formatted available balance, when the Host provided it.
    func balance(for provider: String) -> String? {
        funds.available(provider: provider)
    }
    var balanceDetails: [String] { funds.accountDetails }
    @Published var tokenUsage: String?
    @Published var contextBudget: String?
    @Published var contextUsage: MobileContextUsage?
    @Published var settingsLoading = false
    @Published var continuing = false
    @Published var liveText = ""
    @Published var liveReasoning = ""
    @Published var liveActive = false
    private var assistantStream = MobileAssistantStream()
    private var pendingAssistantEvents: [Int: [String: Any]] = [:]
    private var seenAssistantSettlements: Set<Int> = []
    private var streamPublication: Task<Void, Never>?
    private var streamNeedsResync = false
    var displayLines: [ChatLine] {
        var visible = lines
        if !liveActive {
            if running, !visible.contains(where: { $0.role == "process" && $0.live }) {
                var line = ChatLine(id: -2, role: "process", text: "", reasoning: "")
                line.turn = visible.last(where: { $0.role == "turn" })?.turn
                line.live = true
                visible.append(line)
            }
            return visible
        }
        var liveProcessIndex: Int?
        if let turn = assistantStream.turn, let step = assistantStream.step,
           let index = visible.lastIndex(where: { $0.role == "process" && $0.turn == turn && $0.step == step }) {
            visible[index].live = true
            if !liveReasoning.isEmpty { visible[index].reasoning = liveReasoning }
            liveProcessIndex = index
        } else if !liveReasoning.isEmpty, let turn = assistantStream.turn, let step = assistantStream.step {
            var line = ChatLine(id: -1, role: "process", text: "", reasoning: liveReasoning)
            line.turn = turn
            line.step = step
            line.live = true
            let index = MobileTranscriptOrder.insertionIndex(ids: visible.map(\.id),
                                                             after: assistantStream.startedAfterSequence)
            visible.insert(line, at: min(index, visible.count))
            liveProcessIndex = index
        }
        if !liveText.isEmpty {
            var line = ChatLine(id: -1, role: "assistant", text: MobileStreamPreview.stableTail(liveText))
            line.turn = assistantStream.turn
            line.step = assistantStream.step
            line.live = true
            // While the step streams, its reply stays above the process row so the eye follows the
            // growing text; the committed message settles below the row (DSH's final order).
            let fallback = MobileTranscriptOrder.insertionIndex(ids: visible.map(\.id),
                                                                after: assistantStream.startedAfterSequence)
            let index = liveProcessIndex.map { $0 + 1 } ?? fallback
            visible.insert(line, at: min(index, visible.count))
        }
        if running, liveText.isEmpty, !visible.contains(where: { $0.role == "process" && $0.live }) {
            var line = ChatLine(id: -2, role: "process", text: "", reasoning: "")
            line.turn = visible.last(where: { $0.role == "turn" })?.turn
            line.live = true
            visible.append(line)
        }
        return visible
    }
    @Published var cancelling = false
    @Published var reconnecting = false
    @Published var connected = false
    @Published var lastFrameAt: Date?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private let heartbeat = MobileSocketHeartbeat()
    private var generation = UUID()
    private var retryCount = 0
    private var origin: URL?
    @Published private var composerState = MobileComposerState()
    @Published var composerStatusError: String?
    @Published var queuedItems: [MobileQueuedItem] = []
    @Published var queueRunning = false
    @Published var queueCursor: Int?
    @Published var queueUnavailable = false
    @Published var queueBusyItemID: String?
    @Published var queueError: String?
    var imageLimits: MobileImageLimits { composerState.imageLimits }
    var continuationEnding: Int? { composerState.continuationEnding }
    var sessionTitle: String? { composerState.sessionTitle }
    var planActive: Bool { composerState.planActive }
    var planPending: Bool { composerState.planPending }
    var goalObjective: String? { composerState.goalObjective }
    var goalPhase: String? { composerState.goalPhase }
    var goalRoundsStarted: Int? { composerState.goalRoundsStarted }
    var goalMaxRounds: Int? { composerState.goalMaxRounds }
    private var sessionId: String?
    /// Deduplication identity reused if an empty continuation request times out.
    private var pendingContinuation: (ending: Int, requestId: String)?
    /// Pairing needed to read attachment bytes through the Host.
    private var computer: SavedComputer?
    /// Owner of the paired routes, consulted when the active one stops answering.
    var connection: MobileConnection?
    /// Last transport failure, which decides whether the fallback route may be tried.
    private var lastFailure: Error?
    /// Turn disclosures the reader left expanded, keyed by turn number.
    private var expansion: [String: Bool] = [:]
    /// Code blocks the reader left expanded, keyed by line identity and block index.
    private var codeExpansion: [String: Bool] = [:]

    /// The Live Activity registration to resend after a reconnect.
    private var pendingLiveActivity: (token: String, activityId: String, project: String)?
    @Published private var attachmentImages: [String: UIImage] = [:]
    @Published private var failedAttachments: Set<String> = []
    @Published private var attachmentErrors: [String: String] = [:]
    private var attachmentRetries: [String: Int] = [:]
    private var loadingAttachments: Set<String> = []
    private var attachmentOrder: [String] = []
    /// Transcript thumbnails kept in memory; older ones are dropped first.
    private static let attachmentImageLimit = 24

    var running: Bool {
        liveActive || lines.last(where: { $0.role == "turn" })?.endedAt == nil
            && lines.contains(where: { $0.role == "turn" })
    }

    /// Whether a step's process row was left expanded.
    /// - Parameters:
    ///   - turn: durable turn number.
    ///   - step: step number inside the turn.
    /// - Returns: the stored flag, defaulting to collapsed.
    func processExpanded(turn: Int, step: Int) -> Bool {
        expansion[MobileExpansionStore.entryKey(turn: turn, step: step)] ?? false
    }

    /// Whether a code block was left expanded.
    /// - Parameters:
    ///   - lineID: transcript row's presentation identity.
    ///   - block: Markdown block index within that row.
    /// - Returns: the stored flag, defaulting to collapsed.
    func codeBlockExpanded(lineID: String, block: Int) -> Bool {
        codeExpansion["\(lineID):\(block)"] ?? false
    }

    /// Records a code block's expand or collapse for the next visit.
    /// - Parameters:
    ///   - lineID: transcript row's presentation identity.
    ///   - block: Markdown block index within that row.
    ///   - expanded: whether the block is open.
    func setCodeBlockExpanded(lineID: String, block: Int, expanded: Bool) {
        codeExpansion["\(lineID):\(block)"] = expanded
        guard let computer, let sessionId else { return }
        MobileCodeExpansionStore.save(codeExpansion, computerID: computer.id, sessionID: sessionId)
    }

    /// Records a step process-row change for the next visit.
    /// - Parameters:
    ///   - turn: durable turn number.
    ///   - step: step number inside the turn.
    ///   - expanded: whether the row is open.
    func setProcessExpanded(turn: Int, step: Int, expanded: Bool) {
        expansion[MobileExpansionStore.entryKey(turn: turn, step: step)] = expanded
        guard let computer, let sessionId else { return }
        MobileExpansionStore.save(expansion, computerID: computer.id, sessionID: sessionId)
    }

    /// Current work summary for the Live Activity and any other surface showing progress.
    var liveActivityDetail: String {
        let turn = lines.last(where: { $0.role == "turn" })
        let activeTool = turn?.activities.last(where: { !$0.finished })?.liveLine
        let lastTool = turn?.activities.last?.liveLine
        return MobileLiveActivityFormatting.liveDetail(
            activeToolLine: activeTool,
            liveAssistantText: liveText,
            liveReasoning: liveReasoning,
            lastToolLine: lastTool)
    }

    /// When the running turn started, as reported by the Host.
    var runningStartedAt: Date? {
        guard let started = lines.last(where: { $0.role == "turn" })?.startedAt else { return nil }
        return Date(timeIntervalSince1970: started / 1000)
    }

    func connect(computer: SavedComputer, sessionId: String, reconnect: Bool = false) async {
        self.sessionId = sessionId
        self.computer = computer
        if !reconnect {
            expansion = MobileExpansionStore.load(computerID: computer.id, sessionID: sessionId)
            codeExpansion = MobileCodeExpansionStore.load(computerID: computer.id, sessionID: sessionId)
        }
        #if DEBUG
        isFork = sessionId == "fixture-fork"
        let queueFixture = Self.debugQueueState()
        if let queueFixture { applyQueue(queueFixture) }
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-composer-projections"),
           arguments.indices.contains(index + 1), let data = arguments[index + 1].data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            composerState.restore(value)
        }
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-messages"),
           arguments.indices.contains(index + 1),
           let data = arguments[index + 1].data(using: .utf8),
           let fixture = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            lines = fixture.compactMap { item in
                guard let id = item["id"] as? Int,
                      let role = item["role"] as? String,
                      let text = item["text"] as? String else { return nil }
                var line = ChatLine(id: id, role: role, text: text,
                                    reasoning: item["reasoning"] as? String)
                line.messageID = item["messageId"] as? String
                line.timestamp = item["time"] as? Double
                return line
            }
            loading = false
            connected = true
            return
        }
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-events"),
           arguments.indices.contains(index + 1),
           let data = arguments[index + 1].data(using: .utf8),
           let fixture = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            var projected: [ChatLine] = []
            for event in fixture {
                Self.consume(event, into: &projected, owner: sessionId)
                nextPrompts.consume(event)
            }
            lines = projected
            appendTestToolOutput()
            if let streamIndex = arguments.firstIndex(of: "--dsh-mobile-test-stream"),
               arguments.indices.contains(streamIndex + 1),
               let streamData = arguments[streamIndex + 1].data(using: .utf8),
               let stream = try? JSONSerialization.jsonObject(with: streamData) as? [[String: Any]] {
                for frame in stream { receiveStream(frame) }
            }
            appendTestAssistantBatch()
            loading = false
            connected = true
            return
        }
        #endif
        guard let origin = URL(string: computer.origin), let pairing = URL(string: computer.connectionURL) else { return }
        disconnect()
        pendingAssistantEvents = [:]
        streamNeedsResync = false
        feedbackLoading = false
        feedbackPending = nil
        feedbackPendingRating = nil
        forkPending = nil
        self.origin = origin
        connected = false
        reconnecting = reconnect
        if !reconnect {
            lines = []
            seenAssistantSettlements = []
            toolOutputs = [:]
            toolOutputOrder = []
            toolOutputUnavailable = false
            feedbackItems = [:]
            feedbackLoaded = false
            feedbackError = nil
            feedbackIssueMessageID = nil
            feedbackLoading = false
            feedbackPending = nil
            feedbackTouched = []
            forkUnknown = []
            queuedItems = []
            queueRunning = false
            queueCursor = nil
            queueUnavailable = false
            queueBusyItemID = nil
            queueError = nil
            lastFrameAt = nil
            pendingContinuation = nil
            continuing = false
            contextUsage = nil
            contextBudget = nil
            attachmentImages = [:]
            failedAttachments = []
            loadingAttachments = []
            attachmentOrder = []
            liveActive = false
            liveText = ""
            liveReasoning = ""
            assistantStream = MobileAssistantStream()
            retryCount = 0
            loading = true
            error = nil
        }
        #if DEBUG
        if let queueFixture { applyQueue(queueFixture) }
        #endif
        let current = generation
        do {
            let configuration = URLSessionConfiguration.default
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpShouldSetCookies = true
            let cookies = await withCheckedContinuation { continuation in
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                    continuation.resume(returning: $0)
                }
            }
            guard current == generation else { return }
            for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
                configuration.httpCookieStorage?.setCookie(cookie)
            }
            let session = URLSession(configuration: configuration)
            self.session = session
            var pairingRequest = URLRequest(url: pairing)
            // The pairing exchange decides whether this route answers at all, so a dead
            // route must fail in seconds or the fallback switch waits for the default timeout.
            pairingRequest.timeoutInterval = 8
            let (_, response) = try await session.data(for: pairingRequest)
            if (response as? HTTPURLResponse)?.statusCode == 401 { throw ChatFailure.pairingExpired }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatFailure.unavailable }
            guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
                throw ChatFailure.unavailable
            }
            components.scheme = MobileConnectionAddress.webSocketScheme(for: origin)
            components.path = "/api/remote.mux"
            guard let socketURL = components.url else { throw ChatFailure.unavailable }
            var request = URLRequest(url: socketURL)
            let availableCookies = configuration.httpCookieStorage?.cookies(for: origin) ?? []
            request.setValue(availableCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                             forHTTPHeaderField: "Cookie")
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 32 * 1_024 * 1_024
            self.socket = socket
            socket.resume()
            let streamId = UUID().uuidString
            let opening: [String: Any] = [
                "type": "open", "streamId": streamId, "endpoint": "session/follow",
                "payload": ["args": ["request": ["address": ["kind": "session", "sessionId": sessionId],
                                                   "assistantStream": true, "maxMessages": 200,
                                                   "turnWindow": ["minMessages": 1, "minTurns": 1]]]]
            ]
            let serialized = try JSONSerialization.data(withJSONObject: opening)
            guard let text = String(data: serialized, encoding: .utf8) else { throw ChatFailure.unavailable }
            let projectionOpening: [String: Any] = [
                "type": "open", "streamId": streamId + "-composer", "endpoint": "session/observeProjections",
                "payload": ["args": ["request": ["sessionId": sessionId]]]
            ]
            let projectionData = try JSONSerialization.data(withJSONObject: projectionOpening)
            guard let projectionText = String(data: projectionData, encoding: .utf8) else { throw ChatFailure.unavailable }
            composerState = MobileComposerState()
            composerStatusError = nil
            try await socket.send(.string(projectionText))
            try await socket.send(.string(text))
            let stateOpening: [String: Any] = ["type": "open", "streamId": streamId + "-state",
                "endpoint": "session/observeState",
                "payload": ["args": ["request": ["sessionId": sessionId]]]]
            let stateData = try JSONSerialization.data(withJSONObject: stateOpening)
            try await socket.send(.string(String(decoding: stateData, as: UTF8.self)))
            let jobsOpening: [String: Any] = ["type": "open", "streamId": streamId + "-jobs", "endpoint": "job/list",
                "payload": ["args": ["request": ["sessionId": sessionId]]]]
            let jobsData = try JSONSerialization.data(withJSONObject: jobsOpening)
            try await socket.send(.string(String(decoding: jobsData, as: UTF8.self)))
            heartbeat.start(socket: socket) { [weak self, weak socket] in
                guard let self, let socket, self.generation == current,
                      self.socket === socket else { return }
                self.lastFailure = URLError(.networkConnectionLost)
                self.scheduleRetry(computer: computer, generation: current)
            }
            receiveTask = Task { [weak self] in
                guard let self else { return }
                await self.receive(socket: socket, streamId: streamId, computer: computer, generation: current)
            }
        } catch {
            guard current == generation else { return }
            let failure = error as NSError
            connectionLog.error("Connection setup failed: \(failure.domain, privacy: .public) \(failure.code)")
            if let failure = error as? ChatFailure, failure == .pairingExpired {
                loading = false
                reconnecting = false
                self.error = failure.localizedDescription
                return
            }
            lastFailure = error
            scheduleRetry(computer: computer, generation: current)
        }
    }

    private func receive(socket: URLSessionWebSocketTask, streamId: String,
                         computer: SavedComputer, generation current: UUID) async {
        do {
            while !Task.isCancelled {
                let message = try await socket.receive()
                guard current == generation else { return }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                guard let frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let frameStream = frame["streamId"] as? String else { continue }
                lastFrameAt = .now
                if frameStream == streamId + "-jobs" {
                    if frame["type"] as? String == "error" { toolOutputUnavailable = true }
                    if let value = frame["value"] as? [String: Any], value["type"] as? String == "rows",
                       let jobs = value["jobs"] as? [[String: Any]] {
                        visibleJobs = jobs.reduce(into: [:]) { result, job in
                            if job["owner"] as? String == self.sessionId, let id = job["id"] as? String,
                               let status = job["status"] as? String { result[id] = status }
                        }
                        toolOutputUnavailable = false
                        issuedJobStreams.formIntersection(visibleJobs.keys)
                        for id in toolOutputs.keys where toolOutputs[id]?.phase == .disconnected && visibleJobs[id] == nil {
                            toolOutputs[id]?.unavailable()
                        }
                        try await openToolOutputs(socket: socket, generation: current)
                        guard current == generation, self.socket === socket else { return }
                    }
                    continue
                }
                if let jobID = jobStreams[frameStream] {
                    if let value = frame["value"] as? [String: Any] { toolOutputs[jobID]?.receive(value) }
                    if frame["type"] as? String == "error" {
                        toolOutputs[jobID]?.unavailable()
                        jobStreams.removeValue(forKey: frameStream)
                    }
                    if frame["type"] as? String == "end" {
                        if toolOutputs[jobID]?.active == true { toolOutputs[jobID]?.unavailable() }
                        jobStreams.removeValue(forKey: frameStream)
                    }
                    trimToolOutputs()
                    continue
                }
                if frameStream == streamId + "-state" {
                    if frame["type"] as? String == "error" {
                        queueUnavailable = true
                        Task { await self.refreshQueue(computer: computer) }
                        continue
                    }
                    if let value = frame["value"] as? [String: Any],
                       let state = MobileQueueState.decode(value) {
                        applyQueue(state)
                    }
                    continue
                }
                if frameStream == streamId + "-composer" {
                    if frame["type"] as? String == "error" {
                        composerState = MobileComposerState()
                        composerStatusError = "此电脑无法同步方案与目标状态，请更新电脑端"
                        continue
                    }
                    if let value = frame["value"] as? [String: Any] {
                        if value["type"] as? String == "ready", let sessionId {
                            do {
                                let baseline = try await call("session/projections", arguments: ["request": ["sessionId": sessionId]], computer: computer)
                                guard self.generation == current else { return }
                                if let baseline = baseline as? [String: Any] { composerState.restore(baseline) }
                            } catch {
                                guard self.generation == current else { return }
                                composerStatusError = "无法读取方案与目标状态，请重新打开对话"
                            }
                        } else if value["type"] as? String == "projection" {
                            composerState.consume(value)
                            if let changes = value["changes"] as? [[String: Any]] {
                                for change in changes {
                                    if change["key"] as? String == "contextPressure" {
                                        let usage = MobileContextUsage.decode(change["val"] as? [String: Any])
                                        contextUsage = usage
                                        contextBudget = usage?.detailedText
                                    } else if change["key"] as? String == "subagent",
                                              let info = change["val"] as? [String: Any],
                                              let mode = info["mode"] as? String {
                                        liveSubagentMode = mode
                                    }
                                }
                            }
                        }
                    }
                    continue
                }
                guard frameStream == streamId else { continue }
                if frame["type"] as? String == "error" { throw ChatFailure.unavailable }
                guard frame["type"] as? String == "item",
                      let value = frame["value"] as? [String: Any] else { continue }
                if value["type"] as? String == "snapshot" {
                    isFork = (value["header"] as? [String: Any])?["isSeeded"] as? Bool == true
                    let records = value["records"] as? [[String: Any]] ?? []
                    var projected: [ChatLine] = []
                    seenAssistantSettlements = []
                    nextPrompts = MobileNextPrompts()
                    for record in records {
                        if let event = record["event"] as? [String: Any] {
                            if let seq = event["seq"] as? Int,
                               ["assistant/message", "assistant/attempt"].contains(event["type"] as? String ?? "") {
                                seenAssistantSettlements.insert(seq)
                            }
                            Self.consume(event, into: &projected, owner: sessionId)
                            nextPrompts.consume(event)
                        }
                    }
                    lines = projected
                    oldestSequence = records.compactMap {
                        ($0["event"] as? [String: Any])?["seq"] as? Int
                    }.min()
                    hasOlderHistory = value["hasMore"] as? Bool == true
                    try await openToolOutputs(socket: socket, generation: current)
                    guard current == generation, self.socket === socket else { return }
                    pendingAssistantEvents = [:]
                    guard assistantStream.restore(value["assistantStream"] as? [String: Any]) else {
                        scheduleRetry(computer: computer, generation: current)
                        error = "回复流不完整，正在重新同步"
                        return
                    }
                    publishStream(immediate: true)
                    loading = false
                    connected = true
                    reconnecting = false
                    lastFrameAt = .now
                    Task { await self.retryLiveActivityRegistration() }
                    error = nil
                    retryCount = 0
                    Task { await self.loadFeedback(computer: computer) }
                    if let values = (value["projections"] as? [String: Any])?["values"] as? [String: Any] {
                        nextPrompts.restore(values["nextPrompts"] as? [String: Any], running: running)
                        if let baseline = value["projections"] as? [String: Any] { composerState.restore(baseline) }
                        subagents = MobileSubagentCatalog.parse(values["subagentCatalog"])
                        if let subInfo = values["subagent"] as? [String: Any],
                           let mode = subInfo["mode"] as? String {
                            liveSubagentMode = mode
                        }
                        if let selection = values["modelSelection"] as? [String: Any],
                           let next = selection["next"] as? [String: Any],
                           let provider = next["provider"] as? String,
                           let model = next["model"] as? String {
                            let route = "\(provider)/\(model)"
                            let effort = next["reasoningEffort"] as? String
                            modelSelectionError = nil
                            if selectedModel != route || selectedEffort != effort {
                                selectedModel = route
                                selectedEffort = effort
                                funds.providers.removeAll()
                                Task { await self.refreshBalances(computer: computer) }
                            }
                        }
                        if let selection = values["permissions"] as? [String: Any] {
                            selectedPermission = selection["currentValue"] as? String
                        }
                        if let usage = values["tokenUsage"] as? [String: Any] {
                            let total = ["uncachedInputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens"]
                                .compactMap { usage[$0] as? Int }.reduce(0, +)
                            tokenUsage = "本会话已使用 \(total.formatted()) tokens"
                        }
                        if let usage = MobileContextUsage.decode(values["contextPressure"] as? [String: Any]) {
                            contextUsage = usage
                            contextBudget = usage.detailedText
                        }
                    }
                } else if value["type"] as? String == "assistant-stream",
                          let stream = value["frame"] as? [String: Any] {
                    receiveStream(stream)
                    if streamNeedsResync {
                        scheduleRetry(computer: computer, generation: current)
                        error = "回复流不完整，正在重新同步"
                        return
                    }
                } else if let event = value["event"] as? [String: Any] {
                    if assistantStream.matches(event), let seq = event["seq"] as? Int {
                        pendingAssistantEvents[seq] = event
                        continue
                    }
                    if event["type"] as? String == "subagent/catalog",
                       let data = event["data"] as? [String: Any] {
                        subagents = MobileSubagentCatalog.upsert(subagents, data: data)
                    }
                    consumeFeedback(event)
                    if let seq = event["seq"] as? Int,
                       ["assistant/message", "assistant/attempt"].contains(event["type"] as? String ?? "") {
                        seenAssistantSettlements.insert(seq)
                    }
                    var projected = lines
                    Self.consume(event, into: &projected, owner: sessionId)
                    nextPrompts.consume(event)
                    lines = projected
                    try await openToolOutputs(socket: socket, generation: current)
                    guard current == generation, self.socket === socket else { return }
                    if event["type"] as? String == "model/selection",
                       let data = event["data"] as? [String: Any],
                       let provider = data["provider"] as? String, let model = data["model"] as? String {
                        selectedModel = "\(provider)/\(model)"
                        selectedEffort = data["reasoningEffort"] as? String
                        funds.providers.removeAll()
                        Task { await self.refreshBalances(computer: computer) }
                    }
                    if event["type"] as? String == "turn/end" {
                        if !pendingAssistantEvents.isEmpty {
                            scheduleRetry(computer: computer, generation: current)
                            error = "回复流正在确认最终内容"
                            return
                        }
                        assistantStream.retire()
                        publishStream(immediate: true)
                        cancelling = false
                        notifyTurnEnd(event)
                        Task { await self.refreshBalances(computer: computer) }
                    }
                }
            }
        } catch {
            if !Task.isCancelled && current == generation && self.socket === socket {
                let failure = error as NSError
                connectionLog.error("WebSocket receive failed: \(failure.domain, privacy: .public) \(failure.code); close code: \(socket.closeCode.rawValue)")
                lastFailure = error
                scheduleRetry(computer: computer, generation: current)
            }
        }
    }

    private func disconnectToolOutputs() {
        for id in toolOutputs.keys { toolOutputs[id]?.disconnect() }
        jobStreams = [:]
        issuedJobStreams = []
        visibleJobs = [:]
    }

    private func openToolOutputs(socket: URLSessionWebSocketTask, generation current: UUID) async throws {
        guard generation == current, self.socket === socket, let sessionId else { return }
        let bindings = Set(lines.flatMap { $0.activities.flatMap(\.jobIDs) })
        for id in bindings.sorted() {
            guard let status = visibleJobs[id], !issuedJobStreams.contains(id),
                  status == "running" || status == "stopping" || toolOutputs[id]?.active == true else { continue }
            if toolOutputs[id] == nil { toolOutputOrder.append(id) }
            var output = toolOutputs[id] ?? MobileToolOutput(id: id, owner: sessionId)
            output.begin()
            toolOutputs[id] = output
            issuedJobStreams.insert(id)
            let streamID = "tool-output-" + UUID().uuidString
            jobStreams[streamID] = id
            let opening: [String: Any] = ["type": "open", "streamId": streamID, "endpoint": "job/follow",
                "payload": ["args": ["request": ["sessionId": sessionId, "jobId": id, "from": output.nextOffset]]]]
            let data = try JSONSerialization.data(withJSONObject: opening)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
            guard generation == current, self.socket === socket else { return }
        }
        trimToolOutputs()
    }

    private func trimToolOutputs() {
        let inactive = toolOutputOrder.filter { toolOutputs[$0]?.active == false }
        if inactive.count > 32 {
            for id in inactive.prefix(inactive.count - 32) { toolOutputs.removeValue(forKey: id) }
            toolOutputOrder.removeAll { toolOutputs[$0] == nil }
        }
    }

    /// Applies one complete queue state reported by the Host.
    /// - Parameter state: queue items and the current run state.
    private func applyQueue(_ state: MobileQueueState) {
        queuedItems = state.items
        queueRunning = state.running
        queueCursor = state.cursor
        queueUnavailable = false
    }

    /// Reports how long the socket has been silent during a running turn.
    /// - Parameter now: current clock used by the view timeline.
    /// - Returns: whole seconds since the last frame, or nil when connected traffic is recent.
    func silentSeconds(now: Date = Date()) -> Int? {
        guard connected, !reconnecting, running, let lastFrameAt else { return nil }
        let seconds = Int(now.timeIntervalSince(lastFrameAt))
        return seconds >= 90 ? seconds : nil
    }

    /// Loads one older page before the current transcript, keeping the newest lines untouched.
    /// - Parameters:
    ///   - computer: pairing used for the authenticated request.
    ///   - sessionId: conversation whose earlier events are requested.
    func loadOlderHistory(computer: SavedComputer, sessionId: String) async {
        guard hasOlderHistory, !loadingOlderHistory, let before = oldestSequence, before > 0 else { return }
        loadingOlderHistory = true
        defer { loadingOlderHistory = false }
        do {
            let value = try await call("session/events", arguments: ["request": [
                "address": ["kind": "session", "sessionId": sessionId],
                "beforeSeq": before,
                "maxMessages": 80,
                "turnWindow": ["minMessages": 30, "minTurns": 2],
            ]], computer: computer)
            guard let page = value as? [String: Any],
                  let records = page["records"] as? [[String: Any]] else { return }
            var older: [ChatLine] = []
            for record in records {
                guard let event = record["event"] as? [String: Any] else { continue }
                Self.consume(event, into: &older, owner: sessionId)
            }
            let existing = Set(lines.map(\.id))
            older.removeAll { existing.contains($0.id) }
            guard !older.isEmpty else {
                hasOlderHistory = false
                return
            }
            lines = older + lines
            oldestSequence = records.compactMap {
                ($0["event"] as? [String: Any])?["seq"] as? Int
            }.min() ?? before
            hasOlderHistory = page["hasMore"] as? Bool == true
        } catch {
            self.error = "加载更早消息失败：\(error.localizedDescription)"
        }
    }

    /// Reads the queue once when the state stream is unavailable on this Host.
    /// - Parameter computer: pairing used for the authenticated request.
    func refreshQueue(computer: SavedComputer) async {
        guard let sessionId else { return }
        do {
            let value = try await call("session/state", arguments: ["request": ["sessionId": sessionId]],
                                       computer: computer)
            guard let value = value as? [String: Any], let state = MobileQueueState.decode(value) else { return }
            applyQueue(state)
        } catch {
            queueUnavailable = true
        }
    }

    /// Sends one Live Activity push token so the Host keeps updating the activity in the background.
    /// - Parameters:
    ///   - token: hex per-activity push token reported by ActivityKit.
    ///   - activityId: activity the token belongs to.
    ///   - project: project label shown on the Lock Screen.
    func registerLiveActivity(token: String, activityId: String, project: String) async {
        pendingLiveActivity = (token, activityId, project)
        await sendLiveActivityRegistration(token: token, activityId: activityId, project: project)
    }

    /// Drops one Live Activity registration after the activity ends.
    /// - Parameter activityId: activity that is no longer visible.
    func unregisterLiveActivity(activityId: String) async {
        pendingLiveActivity = nil
        guard let computer, let session, let origin = URL(string: computer.origin),
              let url = URL(string: "/live-activity/unregister", relativeTo: origin) else { return }
        await postLiveActivity(url, body: ["activityId": activityId], session: session)
    }

    /// Resends a registration that failed while the connection was down.
    private func retryLiveActivityRegistration() async {
        guard let pending = pendingLiveActivity else { return }
        await sendLiveActivityRegistration(token: pending.token, activityId: pending.activityId,
                                           project: pending.project)
    }

    private func sendLiveActivityRegistration(token: String, activityId: String, project: String) async {
        guard let sessionId, let computer, let session, let origin = URL(string: computer.origin),
              let url = URL(string: "/live-activity/register", relativeTo: origin) else { return }
        await postLiveActivity(url, body: [
            "sessionId": sessionId, "activityId": activityId, "token": token,
            "title": sessionTitle ?? "点点够", "project": project,
        ], session: session)
    }

    private func postLiveActivity(_ url: URL, body: [String: Any], session: URLSession) async {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: request)
    }

    /// Applies one edit, removal, or steering promotion to a queued prompt.
    /// - Parameters:
    ///   - item: queued prompt the user acted on.
    ///   - action: mutation the Host applies.
    ///   - computer: pairing used for the authenticated request.
    ///   - sessionId: Session owning the queue.
    func updateQueue(_ item: MobileQueuedItem, action: MobileQueueAction,
                     computer: SavedComputer, sessionId: String) async {
        guard queueBusyItemID == nil else { return }
        queueBusyItemID = item.id
        queueError = nil
        defer { queueBusyItemID = nil }
        do {
            _ = try await call("session/updateQueue", arguments: ["request": ["sessionId": sessionId,
                "itemId": item.id, "action": action.wire]], computer: computer)
            await refreshQueue(computer: computer)
        } catch ChatFailure.rejected(let code, _) {
            queueError = MobileQueueFailure.message(for: code)
            await refreshQueue(computer: computer)
        } catch {
            queueError = MobileQueueFailure.message(for: "")
        }
    }

    /// A decoded transcript thumbnail for one durable image, when it has already loaded.
    /// - Parameter reference: image block reference from the transcript.
    /// - Returns: the cached thumbnail, or nil while loading or after a failure.
    func attachmentImage(_ reference: MobileImageRef) -> UIImage? {
        attachmentImages[reference.attachmentID]
    }

    /// Whether the last thumbnail fetch for one image failed.
    /// - Parameter reference: image block reference from the transcript.
    /// - Returns: `true` when the tile must offer a retry.
    func attachmentFailed(_ reference: MobileImageRef) -> Bool {
        failedAttachments.contains(reference.attachmentID)
    }

    /// Clears one failed fetch so its tile can try again.
    /// - Parameter reference: image block reference from the transcript.
    func retryAttachment(_ reference: MobileImageRef) {
        failedAttachments.remove(reference.attachmentID)
        attachmentErrors.removeValue(forKey: reference.attachmentID)
        attachmentRetries.removeValue(forKey: reference.attachmentID)
    }

    /// The last thumbnail error for one image, when a retry is offered.
    /// - Parameter reference: image block reference from the transcript.
    /// - Returns: a short failure reason for the tile.
    func attachmentError(_ reference: MobileImageRef) -> String? {
        attachmentErrors[reference.attachmentID]
    }

    /// Reads one durable image through the Host and keeps only a small transcript thumbnail.
    /// - Parameter reference: image block reference from the transcript.
    func loadAttachmentImage(_ reference: MobileImageRef) async {
        let id = reference.attachmentID
        let current = generation
        guard attachmentImages[id] == nil, !loadingAttachments.contains(id) else { return }
        loadingAttachments.insert(id)
        defer { loadingAttachments.remove(id) }
        do {
            let data = try await fetchAttachmentData(reference)
            guard current == generation else { return }
            guard let thumbnail = MobileImageThumbnail.make(from: data) else { throw ChatFailure.unavailable }
            attachmentImages[id] = UIImage(cgImage: thumbnail)
            failedAttachments.remove(id)
            attachmentErrors.removeValue(forKey: id)
            attachmentRetries.removeValue(forKey: id)
            rememberAttachment(id)
        } catch is CancellationError {
            // Scrolling cancels the tile's task; it is not a failed fetch.
        } catch let error as URLError where error.code == .cancelled {
            // The URL session reports task cancellation as a cancelled URL error.
        } catch {
            guard current == generation else { return }
            let attempts = attachmentRetries[id, default: 0]
            if attempts < 2 {
                attachmentRetries[id] = attempts + 1
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard let self, self.generation == current,
                          self.attachmentImages[id] == nil,
                          !self.failedAttachments.contains(id) else { return }
                    await self.loadAttachmentImage(reference)
                }
                return
            }
            failedAttachments.insert(id)
            attachmentErrors[id] = error.localizedDescription
        }
    }

    /// Reads the original bytes of one durable image for the full-screen viewer.
    /// - Parameter reference: image block reference from the transcript.
    /// - Returns: the encoded image bytes, or nil when the Host refused or the connection is gone.
    func attachmentData(_ reference: MobileImageRef) async -> Data? {
        try? await fetchAttachmentData(reference)
    }

    /// Performs the `session/attachment` read shared by thumbnails and the viewer.
    /// - Parameter reference: image block reference from the transcript.
    /// - Returns: the encoded image bytes reported by the Host.
    private func fetchAttachmentData(_ reference: MobileImageRef) async throws -> Data {
        guard let computer, let sessionId else { throw ChatFailure.unavailable }
        let value = try await call("session/attachment", arguments: ["request": [
            "sessionId": sessionId, "attachment": reference.wire]], computer: computer)
        guard let value = value as? [String: Any], let encoded = value["data"] as? String,
              let data = Data(base64Encoded: encoded) else { throw ChatFailure.unavailable }
        return data
    }

    /// Tracks insertion order so the in-memory thumbnail cache stays bounded.
    /// - Parameter id: attachment identity that just loaded.
    private func rememberAttachment(_ id: String) {
        attachmentOrder.removeAll { $0 == id }
        attachmentOrder.append(id)
        while attachmentOrder.count > Self.attachmentImageLimit {
            attachmentImages.removeValue(forKey: attachmentOrder.removeFirst())
        }
    }

    private func scheduleRetry(computer: SavedComputer, generation current: UUID) {
        guard current == generation else { return }
        // A route that stopped answering switches to the paired fallback before backing off.
        let routeFailure = lastFailure.map(MobileFailover.isRouteFailure) ?? false
        lastFailure = nil
        if routeFailure, let connection, let alternate = connection.switchToFallback(computer) {
            heartbeat.stop()
            disconnectToolOutputs()
            socket?.cancel(with: .goingAway, reason: nil)
            socket = nil
            session?.invalidateAndCancel()
            session = nil
            loading = false
            connected = false
            reconnecting = true
            retryCount = 0
            retryTask?.cancel()
            retryTask = nil
            error = "局域网不可用，已切换到互联网中继"
            Task { [weak self] in
                guard let self, self.generation == current, let sessionId = self.sessionId else { return }
                await self.connect(computer: alternate, sessionId: sessionId, reconnect: true)
            }
            return
        }
        heartbeat.stop()
        disconnectToolOutputs()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        loading = false
        connected = false
        reconnecting = true
        retryCount = min(retryCount + 1, 6)
        error = "对话连接中断，正在重连"
        let seconds = min(30, 1 << min(retryCount - 1, 5))
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.generation == current,
                  let sessionId = self.sessionId else { return }
            self.retryTask = nil
            await self.connect(computer: computer, sessionId: sessionId, reconnect: true)
        }
    }

    func retry(computer: SavedComputer, sessionId: String) async {
        retryCount = 0
        reconnecting = true
        error = "正在重连"
        await connect(computer: computer, sessionId: sessionId, reconnect: true)
    }

    /// Replaces the socket after the app returns to the foreground, keeping the transcript without a reconnect banner.
    /// - Parameters:
    ///   - computer: pairing whose active route is dialed.
    ///   - sessionId: conversation to follow again.
    func resume(computer: SavedComputer, sessionId: String) async {
        retryCount = 0
        await connect(computer: computer, sessionId: sessionId, reconnect: true)
    }

    private func publishStream(immediate: Bool) {
        if !immediate {
            guard streamPublication == nil else { return }
            let current = generation
            streamPublication = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.streamPublication = nil
                self.publishStream(immediate: true)
            }
            return
        }
        streamPublication?.cancel()
        streamPublication = nil
        liveText = assistantStream.text
        liveReasoning = assistantStream.reasoning
        liveActive = assistantStream.active
    }

    private func receiveStream(_ incoming: [String: Any]) {
        var frame = incoming
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-url") {
            if frame["type"] as? String == "start" {
                testStreamStep += 1
                if frame["attemptId"] == nil { frame["attemptId"] = UUID().uuidString }
                if frame["turn"] == nil { frame["turn"] = lines.last(where: { $0.role == "turn" })?.turn ?? 1 }
                if frame["step"] == nil { frame["step"] = testStreamStep }
                if frame["startedAfterSeq"] == nil { frame["startedAfterSeq"] = lines.map(\.id).max() ?? -1 }
            } else {
                if frame["attemptId"] == nil { frame["attemptId"] = assistantStream.attemptID }
                if frame["index"] == nil { frame["index"] = assistantStream.nextIndex }
            }
            if frame["revision"] == nil { frame["revision"] = assistantStream.revision + 1 }
            if var chunk = frame["chunk"] as? [String: Any], chunk["index"] == nil {
                chunk["index"] = 0
                frame["chunk"] = chunk
            }
        }
        #endif
        switch assistantStream.receive(frame) {
        case .ignored: break
        case .updated:
            publishStream(immediate: frame["type"] as? String == "start")
        case .abandoned:
            if !pendingAssistantEvents.isEmpty {
                streamPublication?.cancel()
                streamPublication = nil
                streamNeedsResync = true
                return
            }
            publishStream(immediate: true)
        case .resync:
            streamPublication?.cancel()
            streamPublication = nil
            streamNeedsResync = true
        case .committed(let sequence, let eventType):
            if let event = pendingAssistantEvents.removeValue(forKey: sequence), event["type"] as? String == eventType {
                let startedAfter = assistantStream.startedAfterSequence
                var projected = lines
                Self.consume(event, into: &projected, owner: sessionId, insertAfter: startedAfter)
                lines = projected
                seenAssistantSettlements.insert(sequence)
            } else if !seenAssistantSettlements.contains(sequence) {
                streamPublication?.cancel()
                streamPublication = nil
                streamNeedsResync = true
                return
            }
            assistantStream.retire()
            publishStream(immediate: true)
        }
    }

    private static func consume(_ event: [String: Any], into lines: inout [ChatLine], owner: String?,
                                insertAfter: Int? = nil) {
        guard let type = event["type"] as? String,
              let seq = event["seq"] as? Int,
              let data = event["data"] as? [String: Any] else { return }
        if lines.contains(where: { $0.id == seq }) { return }
        if let turn = data["turn"] as? Int, let time = event["time"] as? TimeInterval,
           let index = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn }) {
            lines[index].lastActivityAt = time
        }
        if type == "turn/start", let turn = data["turn"] as? Int {
            if let index = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn && $0.id < 0 }) {
                lines[index].startedAt = event["time"] as? TimeInterval
                lines[index].lastActivityAt = event["time"] as? TimeInterval
                return
            }
            var line = ChatLine(id: seq, role: "turn", text: "", reasoning: nil)
            line.turn = turn
            line.startedAt = event["time"] as? TimeInterval
            line.lastActivityAt = event["time"] as? TimeInterval
            lines.append(line)
            return
        }
        if type == "turn/end", let turn = data["turn"] as? Int {
            if let index = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn }) {
                lines[index].endSequence = seq
                lines[index].endedAt = event["time"] as? TimeInterval ?? 0
                lines[index].endReason = (data["reason"] as? [String: Any])?["kind"] as? String
            }
            return
        }
        if type == "workspace/changes", let turn = data["turn"] as? Int {
            if let index = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn }) {
                lines[index].changesSequence = seq
            }
            return
        }
        if type == "assistant/attempt" {
            if let index = lines.lastIndex(where: { $0.role == "turn" }),
               lines[index].mergedEventIds.insert(seq).inserted {
                let reasoning = streamText(data["stream"] as? [[String: Any]] ?? [], kind: "reasoning")
                if !reasoning.isEmpty {
                    let previous = lines[index].reasoning ?? ""
                    lines[index].reasoning = previous.isEmpty ? reasoning : previous + "\n\n" + reasoning
                }
            }
            return
        }
        if type == "job/registered", data["owner"] as? String == owner,
           let jobID = data["jobId"] as? String,
           let call = data["toolCall"] as? [String: Any], let callID = call["rootCallId"] as? String {
            for index in lines.indices.reversed() {
                if let activity = lines[index].activities.firstIndex(where: { $0.id == callID }) {
                    if !lines[index].activities[activity].jobIDs.contains(jobID) {
                        lines[index].activities[activity].jobIDs.append(jobID)
                    }
                    break
                }
            }
            return
        }
        if type == "tool/call", let name = data["name"] as? String,
           let callId = data["callId"] as? String {
            if let turn = data["turn"] as? Int {
                Self.ensureTurn(turn: turn, seq: seq, time: event["time"] as? TimeInterval, into: &lines)
            }
            let arguments = (data["arguments"] as? String).flatMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            } ?? [:]
            let detail = ["title", "description", "command", "cmd", "file_path", "path", "query", "pattern"]
                .compactMap { arguments[$0] as? String }.first ?? name
            let activity = MobileChatActivity(id: callId, name: name, detail: String(detail.prefix(120)),
                                        category: activityCategory(name), arguments: data["arguments"] as? String ?? "")
            if let turn = data["turn"] as? Int, let step = data["step"] as? Int {
                let index = Self.ensureProcess(turn: turn, step: step, seq: seq, into: &lines)
                if !lines[index].activities.contains(where: { $0.id == callId }) {
                    lines[index].activities.append(activity)
                    lines[index].lastActivityAt = event["time"] as? TimeInterval
                }
                if let turnIndex = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn }),
                   !lines[turnIndex].activities.contains(where: { $0.id == callId }) {
                    lines[turnIndex].activities.append(activity)
                    lines[turnIndex].lastActivityAt = event["time"] as? TimeInterval
                }
                return
            }
            if let index = lines.lastIndex(where: { $0.role == "turn" }),
               !lines[index].activities.contains(where: { $0.id == callId }) {
                lines[index].activities.append(activity)
            }
            return
        }
        if type == "tool/result" {
            let message = data["message"] as? [String: Any] ?? [:]
            let callId = (message["source"] as? [String: Any])?["callId"] as? String
                ?? message["toolCallId"] as? String
            guard let callId else { return }
            for index in lines.indices.reversed() {
                guard let activity = lines[index].activities.firstIndex(where: { $0.id == callId }) else { continue }
                lines[index].activities[activity].receive(data)
            }
            return
        }
        if type == "deliverables/presented",
           let turn = data["turn"] as? Int,
           let files = data["files"] as? [[String: Any]] {
            Self.ensureTurn(turn: turn, seq: seq, time: event["time"] as? TimeInterval, into: &lines)
            guard let index = lines.lastIndex(where: { $0.role == "turn" && $0.turn == turn }) else { return }
            var merged = Set(lines[index].deliverables)
            merged.formUnion(files.compactMap { $0["path"] as? String })
            lines[index].deliverables = merged.sorted()
            return
        }
        guard type == "user/message" || type == "assistant/message" else { return }
        if type == "user/message",
           let source = data["source"] as? [String: Any], source["kind"] as? String != "user" {
            return
        }
        if let turn = data["turn"] as? Int {
            Self.ensureTurn(turn: turn, seq: seq, time: event["time"] as? TimeInterval, into: &lines)
        }
        let message: [String: Any] = type == "user/message" ? data : (data["message"] as? [String: Any] ?? [:])
        let blocks = message["content"] as? [[String: Any]] ?? []
        let content = MobileMessageContent.parse(blocks: blocks)
        let text = content.text
        let streamReasoning = Self.streamText(data["stream"] as? [[String: Any]] ?? [], kind: "reasoning")
        let reasoning = streamReasoning.isEmpty ? content.reasoning : streamReasoning
        guard !text.isEmpty || !reasoning.isEmpty || !content.attachments.isEmpty else { return }
        var assistantProcessIndex: Int?
        if type == "assistant/message", let turn = data["turn"] as? Int, let step = data["step"] as? Int {
            if !reasoning.isEmpty {
                let index = Self.ensureProcess(turn: turn, step: step, seq: seq, into: &lines)
                let previous = lines[index].reasoning ?? ""
                lines[index].reasoning = previous.isEmpty ? reasoning : previous + "\n\n" + reasoning
                assistantProcessIndex = index
            } else {
                assistantProcessIndex = Self.existingProcess(turn: turn, step: step, into: lines)
            }
        }
        if type == "assistant/message", text.isEmpty, content.attachments.isEmpty { return }
        var line = ChatLine(id: seq, role: type == "user/message" ? "user" : "assistant",
                            text: text, reasoning: nil)
        line.attachments = content.attachments
        line.messageID = message["id"] as? String
        line.timestamp = event["time"] as? Double
        line.turn = data["turn"] as? Int ?? lines.last(where: { $0.role == "turn" })?.turn
        line.step = data["step"] as? Int
        line.interrupted = data["interrupted"] as? Bool == true
        if type == "assistant/message" { line.mergedEventIds.insert(seq) }
        if type == "user/message", lines.last?.role == "turn" {
            lines.insert(line, at: lines.count - 1)
        } else if type == "assistant/message", let processIndex = assistantProcessIndex {
            lines.insert(line, at: min(processIndex + 1, lines.count))
        } else if let insertAfter {
            let index = MobileTranscriptOrder.insertionIndex(ids: lines.map(\.id), after: insertAfter)
            lines.insert(line, at: min(index, lines.count))
        } else {
            lines.append(line)
        }
    }

    /// Finds the process row a step's reply should follow, including a merged adjacent row.
    /// - Parameters:
    ///   - turn: durable turn number.
    ///   - step: step number inside the turn.
    ///   - lines: projected transcript.
    /// - Returns: the row index, or nil when no process row belongs to this step.
    private static func existingProcess(turn: Int, step: Int, into lines: [ChatLine]) -> Int? {
        if let index = lines.lastIndex(where: {
            $0.role == "process" && $0.turn == turn && $0.step == step
        }) { return index }
        if let last = lines.indices.last,
           MobileTranscriptOrder.canMergeProcess(lastRole: lines[last].role,
                                                lastTurn: lines[last].turn, turn: turn) {
            return last
        }
        return nil
    }

    /// Finds or appends the process row for one step.
    /// - Parameters:
    ///   - turn: durable turn number.
    ///   - step: step number inside the turn.
    ///   - seq: event sequence used as a stable identity when the row is created.
    ///   - lines: projected transcript to update.
    /// - Returns: the process row's index.
    @discardableResult
    private static func ensureProcess(turn: Int, step: Int, seq: Int, into lines: inout [ChatLine]) -> Int {
        if let index = lines.lastIndex(where: {
            $0.role == "process" && $0.turn == turn && $0.step == step
        }) { return index }
        // Consecutive tool steps with no reply text between them share one process row.
        if let last = lines.indices.last,
           MobileTranscriptOrder.canMergeProcess(lastRole: lines[last].role,
                                                lastTurn: lines[last].turn, turn: turn) {
            return last
        }
        var line = ChatLine(id: seq, role: "process", text: "", reasoning: nil)
        line.turn = turn
        line.step = step
        lines.append(line)
        return lines.count - 1
    }

    /// Creates a turn header when a bounded snapshot starts inside a long turn.
    /// - Parameters:
    ///   - turn: durable turn number from the event.
    ///   - seq: event sequence used for a stable negative identity.
    ///   - time: event time in milliseconds.
    ///   - lines: projected transcript to update.
    private static func ensureTurn(turn: Int, seq: Int, time: TimeInterval?, into lines: inout [ChatLine]) {
        guard !lines.contains(where: { $0.role == "turn" && $0.turn == turn }) else { return }
        var line = ChatLine(id: -1_000_000 - seq, role: "turn", text: "", reasoning: nil)
        line.turn = turn
        line.startedAt = time
        line.lastActivityAt = time
        lines.append(line)
    }

    private static func streamText(_ stream: [[String: Any]], kind: String) -> String {
        stream.map { record in
            if record["type"] as? String == "\(kind)-chunks" {
                return (record["texts"] as? [String] ?? []).joined()
            }
            if record["type"] as? String == "chunk",
               let chunk = record["chunk"] as? [String: Any],
               chunk["type"] as? String == "\(kind)-delta" {
                return chunk["text"] as? String ?? ""
            }
            return ""
        }.joined()
    }

    private static func activityCategory(_ name: String) -> String {
        if name == "read" || name == "read_image" { return "读取文件" }
        if name == "grep" || name == "glob" || name.hasSuffix("_inspect") { return "搜索代码" }
        if name == "write" || name == "edit" || name == "apply_patch" { return "修改文件" }
        if ["bash", "pwsh", "exec_command", "write_stdin"].contains(name) || name.hasPrefix("terminal_") {
            return "运行命令"
        }
        if name == "run_code" { return "运行代码" }
        if name == "web_search" || name == "web_fetch" { return "访问网页" }
        return "调用工具"
    }

    /// Sends the saved payload and reports whether the Host accepted it, refused it, or may have accepted it.
    func send(_ submission: MobilePendingSubmission, computer: SavedComputer, sessionId: String,
              subagent: MobileSubagentContext?, beforeDelivery: () throws -> Void) async -> MobileSendOutcome {
        guard !sending, connected else { return .notSent }
        sending = true
        defer { sending = false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-send") {
            let timeout = ProcessInfo.processInfo.arguments.contains("controlled-timeout")
            if timeout {
                do { try beforeDelivery() }
                catch { return .notSent }
            }
            let delivered = await withCheckedContinuation { continuation in
                testSendCompletion = continuation
                testSendPending = true
            }
            if timeout && !submission.awaitingReceipt { return .unconfirmed }
            error = delivered ? nil : "发送失败，草稿已保留，请再次发送"
            return delivered ? .accepted : .notSent
        }
        #endif
        guard let session, let origin = URL(string: computer.origin) else { return .notSent }
        var attempt = submission
        attempt.awaitingReceipt = false
        do {
            try await MobileComposerTransport(session: session, origin: origin)
                .submit(text: submission.trimmedText, attachments: submission.attachments,
                        mode: submission.mode, sessionId: sessionId, requestId: submission.requestId,
                        delivery: submission.delivery, imageLimits: imageLimits, subagent: subagent) {
                    try beforeDelivery()
                    attempt.awaitingReceipt = true
                }
            error = nil
            MobileHaptics.impact(.light)
            if queueUnavailable { Task { await self.refreshQueue(computer: computer) } }
            return .accepted
        } catch {
            if attempt.isUnconfirmed(after: error) { return .unconfirmed }
            if case MobileComposerFailure.hostRejected(let code, let message, _) = error {
                self.error = "发送失败，草稿与附件已保留：\(MobileComposerFailure.localizedHostMessage(code: code, fallback: message))"
            } else {
                self.error = "发送失败，草稿与附件已保留：\(error.localizedDescription)"
            }
            return attempt.awaitingReceipt ? .rejected : .notSent
        }
    }

    /// Requests an empty-prompt continuation after a continuable generation failure.
    /// - Parameters:
    ///   - computer: pairing used for the authenticated request.
    ///   - sessionId: Session eligible for continuation.
    func continueGeneration(computer: SavedComputer, sessionId: String) async {
        guard !continuing, !sending, connected, let ending = continuationEnding,
              let session, let origin = URL(string: computer.origin) else { return }
        continuing = true
        defer { continuing = false }
        let requestId: String
        if let pending = pendingContinuation, pending.ending == ending {
            requestId = pending.requestId
        } else {
            requestId = UUID().uuidString
            pendingContinuation = (ending, requestId)
        }
        do {
            try await MobileComposerTransport(session: session, origin: origin)
                .continueGeneration(sessionId: sessionId, requestId: requestId)
            pendingContinuation = nil
            error = nil
            MobileHaptics.impact(.light)
        } catch MobileComposerFailure.hostRejected(let code, let message, _) {
            pendingContinuation = nil
            if code == "session/agent-busy" {
                self.error = "当前回合已不再支持继续"
                if let baseline = try? await call("session/projections",
                                                  arguments: ["request": ["sessionId": sessionId]],
                                                  computer: computer) as? [String: Any] {
                    composerState.restore(baseline)
                }
            } else {
                self.error = MobileComposerFailure.localizedHostMessage(code: code, fallback: message)
            }
        } catch {
            if (error as? URLError)?.code == .timedOut {
                self.error = "请求超时，未确认是否继续生成；再次点击不会重复"
            } else {
                self.error = "继续生成失败：\(error.localizedDescription)"
            }
        }
    }

    /// Renames the currently open conversation from inside the chat menu.
    /// - Parameters:
    ///   - title: proposed title.
    ///   - computer: pairing used for the authenticated request.
    ///   - sessionId: Session to rename.
    /// - Returns: an error message, or nil on success.
    func renameSession(to title: String, computer: SavedComputer, sessionId: String) async -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { return "对话名称需为 1–120 个字符" }
        do {
            _ = try await call("session/rename", arguments: ["request": [
                "sessionId": sessionId, "title": trimmed,
            ]], computer: computer)
            MobileHaptics.impact(.light)
            return nil
        } catch {
            return "重命名失败，请重试"
        }
    }

    /// Posts a completion or failure alert when the app is not in front, plus subtle foreground haptics.
    /// - Parameter event: the committed `turn/end` event.
    private func notifyTurnEnd(_ event: [String: Any]) {
        guard let data = event["data"] as? [String: Any],
              let computer, let sessionId,
              let kind = (data["reason"] as? [String: Any])?["kind"] as? String else { return }
        if kind == "completed" {
            MobileHaptics.notify(.success)
        } else if kind == "error" {
            MobileHaptics.notify(.error)
        }
        let sessionTitle = self.sessionTitle ?? "点点够"
        let reply = lines.last(where: { $0.role == "assistant" })?.text ?? ""
        Task {
            guard kind == "completed" || kind == "error" || kind == "aborted" else { return }
            let isFailure = kind != "completed"
            await MobileNotifications.shared.post(
                title: isFailure ? "运行出错" : "回合完成",
                body: isFailure
                    ? MobileNotificationText.failed(sessionTitle: sessionTitle, reason: kind)
                    : MobileNotificationText.completed(sessionTitle: sessionTitle, reply: reply),
                destination: MobileNotificationDestination(computerID: computer.id, sessionID: sessionId),
                timeSensitive: isFailure)
        }
    }

    func composerCommand(_ line: String, computer: SavedComputer, sessionId: String) async {
        guard !sending else { return }
        guard connected, let session, let origin = URL(string: computer.origin) else {
            error = "当前未连接到电脑，请重连后再操作"
            return
        }
        sending = true
        defer { sending = false }
        do {
            try await MobileComposerTransport(session: session, origin: origin)
                .execute(line: line, sessionId: sessionId, timeout: 15)
            error = nil
        } catch { self.error = "操作失败：\(error.localizedDescription)" }
    }

    func cancel(computer: SavedComputer, sessionId: String, subagent: MobileSubagentContext? = nil) async {
        guard !cancelling else { return }
        cancelling = true
        MobileHaptics.impact(.medium)
        do {
            if let subagent, let session, let origin = URL(string: computer.origin) {
                try await MobileComposerTransport(session: session, origin: origin)
                    .interruptSubagent(childSessionId: subagent.childSessionId)
            } else {
                _ = try await call("session/cancel", arguments: ["request": ["sessionId": sessionId]], computer: computer)
            }
            error = nil
            if queueUnavailable { await refreshQueue(computer: computer) }
        } catch {
            cancelling = false
            self.error = "停止失败，请重试"
        }
    }

    /// Reads the Host's `speech/catalog` snapshot quietly so cloud STT availability is cached ahead of mic taps.
    /// - Parameter computer: paired computer to query.
    func loadSpeechCatalog(computer: SavedComputer) async {
        do {
            let value = try await call("speech/catalog", arguments: [:], computer: computer)
            speechCatalog = MobileSpeechCatalog.parse(value)
        } catch {
            speechCatalog = nil
        }
    }

    private func call(_ method: String, arguments: [String: Any], computer: SavedComputer) async throws -> Any {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-reply-actions"),
           method.hasPrefix("messageFeedback/") || method == "session/fork" {
            return try replyActionFixture(method, arguments: arguments)
        }
        #endif
        guard let session, let origin = URL(string: computer.origin) else { throw ChatFailure.unavailable }
        var request = URLRequest(url: origin.appendingPathComponent("api/\(method)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "type": "client-request", "rpcId": UUID().uuidString,
            "method": method, "payload": ["args": arguments]
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = body["result"] as? [String: Any] else { throw ChatFailure.unavailable }
        guard result["ok"] as? Bool == true else {
            let error = result["error"] as? [String: Any]
            throw ChatFailure.rejected(code: error?["code"] as? String ?? "gateway/internal",
                                       message: error?["message"] as? String)
        }
        return result["value"] ?? NSNull()
    }

    private func loadModelCatalog(computer: SavedComputer) async throws -> Any {
        do {
            return try await call("models/catalog", arguments: [:], computer: computer)
        } catch {
            return try await call("session/modelCatalog", arguments: [:], computer: computer)
        }
    }

    private func decodeReplyValue<Value: Decodable>(_ value: Any, as type: Value.Type) throws -> Value {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }

    private func consumeFeedback(_ event: [String: Any]) {
        guard let type = event["type"] as? String, let data = event["data"] as? [String: Any],
              data["sessionId"] as? String == sessionId else { return }
        if type == "feedback/message-put", let value = data["item"],
           let item = try? decodeReplyValue(value, as: MobileMessageFeedback.self),
           !item.messageId.isEmpty, !item.version.isEmpty {
            feedbackItems[item.messageId] = item
            feedbackTouched.insert(item.messageId)
        } else if type == "feedback/message-delete", let id = data["messageId"] as? String {
            feedbackItems.removeValue(forKey: id)
            feedbackTouched.insert(id)
        }
    }

    func loadFeedback(computer: SavedComputer) async {
        guard !feedbackLoading, let owner = sessionId else { return }
        let current = generation
        feedbackLoading = true
        feedbackTouched = []
        defer { if current == generation { feedbackLoading = false } }
        do {
            guard let result = try await call("messageFeedback/list", arguments: ["request": ["sessionId": owner]],
                                             computer: computer) as? [String: Any],
                  result["ok"] as? Bool == true, let value = result["value"] as? [String: Any],
                  let raw = value["items"] else { throw MobileReplyFailure.unavailable }
            let items = try decodeReplyValue(raw, as: [MobileMessageFeedback].self)
            guard items.allSatisfy({ !$0.messageId.isEmpty && !$0.version.isEmpty }) else { throw MobileReplyFailure.invalidData }
            guard current == generation, sessionId == owner else { return }
            var loaded: [String: MobileMessageFeedback] = [:]
            for item in items { loaded[item.messageId] = item }
            for id in feedbackTouched {
                if let item = feedbackItems[id] { loaded[id] = item }
                else { loaded.removeValue(forKey: id) }
            }
            feedbackItems = loaded
            feedbackLoaded = true
            feedbackError = nil
            feedbackIssueMessageID = nil
        } catch {
            if current == generation, sessionId == owner {
                feedbackLoaded = false
                feedbackError = "暂时无法读取回复反馈"
                feedbackIssueMessageID = lines.last(where: { $0.role == "assistant" })?.messageID
            }
        }
    }

    func rateReply(_ id: String, rating: MobileMessageFeedback.Rating, computer: SavedComputer) async {
        guard feedbackLoaded, feedbackPending == nil, let owner = sessionId else { return }
        let current = generation
        let observed = feedbackItems[id]
        let retract = observed?.rating == rating
        feedbackPending = id
        feedbackPendingRating = rating
        feedbackError = nil
        defer {
            if current == generation {
                feedbackPending = nil
                feedbackPendingRating = nil
            }
        }
        var request: [String: Any] = ["sessionId": owner, "messageId": id]
        if let observed { request["ifVersion"] = observed.version }
        else { request["ifVersion"] = NSNull() }
        if !retract {
            request["rating"] = rating.rawValue
            if let note = observed?.note { request["note"] = note }
            if let category = observed?.category { request["category"] = category }
        }
        do {
            guard let result = try await call(retract ? "messageFeedback/delete" : "messageFeedback/put",
                                             arguments: ["request": request], computer: computer) as? [String: Any] else {
                throw MobileReplyFailure.invalidData
            }
            guard current == generation, sessionId == owner else { return }
            if result["ok"] as? Bool == true {
                if retract {
                    guard (result["value"] as? [String: Any])?["absent"] as? Bool == true else {
                        throw MobileReplyFailure.invalidData
                    }
                    feedbackItems.removeValue(forKey: id)
                }
                else {
                    guard let raw = result["value"] else { throw MobileReplyFailure.invalidData }
                    let item = try decodeReplyValue(raw, as: MobileMessageFeedback.self)
                    guard item.messageId == id, !item.version.isEmpty else { throw MobileReplyFailure.invalidData }
                    feedbackItems[id] = item
                }
                feedbackTouched.insert(id)
            } else {
                if let failure = result["error"] as? [String: Any], failure["code"] as? String == "version-conflict" {
                    if let raw = failure["current"], !(raw is NSNull),
                       let item = try? decodeReplyValue(raw, as: MobileMessageFeedback.self), item.messageId == id {
                        feedbackItems[id] = item
                    } else { feedbackItems.removeValue(forKey: id) }
                    feedbackError = "反馈已在其他设备更新，请确认后重试"
                    feedbackTouched.insert(id)
                } else { feedbackError = "反馈未保存，请稍后重试" }
                feedbackIssueMessageID = id
            }
        } catch {
            guard current == generation, sessionId == owner else { return }
            await loadFeedback(computer: computer)
            guard current == generation, sessionId == owner else { return }
            feedbackError = "提交结果未确认，已尝试刷新当前反馈"
            feedbackIssueMessageID = id
        }
    }

    func forkReply(at sequence: Int, computer: SavedComputer) async -> String? {
        guard forkPending == nil, !forkUnknown.contains(sequence), let owner = sessionId else { return nil }
        let current = generation
        forkPending = sequence
        defer { if current == generation { forkPending = nil } }
        do {
            guard let result = try await call("session/fork", arguments: ["request": ["sessionId": owner, "atSeq": sequence]],
                                             computer: computer) as? [String: Any],
                  let id = result["sessionId"] as? String, !id.isEmpty else { throw MobileReplyFailure.invalidData }
            guard current == generation, sessionId == owner else { return nil }
            return id
        } catch {
            if current == generation, sessionId == owner {
                forkUnknown.insert(sequence)
                self.error = "分支创建结果未确认，请回到会话列表查看；此处不会重复创建"
            }
            return nil
        }
    }

    private func replyDocument(_ path: String, sequence: Int, index: Int? = nil, computer: SavedComputer) async throws -> Data {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let flag = index == nil ? "--dsh-mobile-test-change-summary" : "--dsh-mobile-test-change-diff"
        if let position = arguments.firstIndex(of: flag), arguments.indices.contains(position + 1),
           let data = arguments[position + 1].data(using: .utf8) {
            if arguments[position + 1] == "__expired__" { throw MobileReplyFailure.expired }
            return data
        }
        #endif
        guard let session, let owner = sessionId,
              var parts = URLComponents(string: computer.origin) else { throw MobileReplyFailure.unavailable }
        let current = generation
        parts.path = path
        parts.queryItems = [URLQueryItem(name: "sessionId", value: owner), URLQueryItem(name: "seq", value: String(sequence))]
        if let index { parts.queryItems?.append(URLQueryItem(name: "index", value: String(index))) }
        guard let url = parts.url else { throw MobileReplyFailure.unavailable }
        let (data, response) = try await session.data(from: url)
        guard current == generation, sessionId == owner else { throw MobileReplyFailure.unavailable }
        if (response as? HTTPURLResponse)?.statusCode == 404 { throw MobileReplyFailure.expired }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MobileReplyFailure.unavailable }
        return data
    }

    func changesSummary(_ sequence: Int, computer: SavedComputer) async throws -> MobileChangesSummary {
        let data = try await replyDocument("/api/changes.summary", sequence: sequence, computer: computer)
        guard let value = try? JSONDecoder().decode(MobileChangesSummary.self, from: data) else {
            throw MobileReplyFailure.invalidData
        }
        guard value.valid else { throw MobileReplyFailure.invalidData }
        return value
    }

    func fileDiff(_ sequence: Int, index: Int, computer: SavedComputer) async throws -> MobileFileDiff {
        let data = try await replyDocument("/api/changes.diff", sequence: sequence, index: index, computer: computer)
        guard let value = try? JSONDecoder().decode(MobileFileDiff.self, from: data) else {
            throw MobileReplyFailure.invalidData
        }
        guard !value.path.isEmpty, !value.display.isEmpty,
              value.kind != .text || value.before != nil && value.after != nil && value.coarse != nil
                && value.hunks?.allSatisfy({ hunk in
                  hunk.oldStart >= 1 && hunk.newStart >= 1 && hunk.oldLines >= 0 && hunk.newLines >= 0
                    && hunk.lines.allSatisfy {
                        $0.hasPrefix("+") || $0.hasPrefix("-") || $0.hasPrefix(" ") || $0.hasPrefix("\\")
                    }
              }) == true else { throw MobileReplyFailure.invalidData }
        return value
    }

    /// Loads one workspace directory's direct children.
    /// - Parameters:
    ///   - path: workspace-relative directory path; empty for the workspace root.
    ///   - computer: paired computer that owns the workspace.
    /// - Returns: the listing the Host served.
    func loadWorkspaceDirectory(path: String, computer: SavedComputer) async throws -> MobileDirectoryListing {
        guard let sessionId else { throw ChatFailure.unavailable }
        do {
            let value = try await call("workspaceFiles/list",
                                       arguments: ["workspaceFileScopeId": sessionId, "path": path],
                                       computer: computer)
            guard let data = try? JSONSerialization.data(withJSONObject: value),
                  let listing = try? JSONDecoder().decode(MobileDirectoryListing.self, from: data),
                  listing.entries.allSatisfy({ !$0.name.isEmpty }) else {
                throw ChatFailure.unavailable
            }
            return listing
        } catch ChatFailure.rejected(let code, let message) {
            throw MobileWorkspaceError.refused(MobileWorkspaceError.message(code: code, fallback: message))
        }
    }

    /// Loads one workspace file's bytes for native preview.
    /// - Parameter path: workspace-relative or absolute path from the turn's change summary.
    /// - Returns: the file's name, bytes, and size.
    func loadWorkspaceFile(path: String) async throws -> MobileWorkspaceFile {
        guard let session, let sessionId, let computer,
              let origin = URL(string: computer.origin) else { throw MobileFilePreviewError.unavailable }
        var request = URLRequest(url: origin.appendingPathComponent("api/workspaceFiles/readBytes"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "type": "client-request", "rpcId": UUID().uuidString, "method": "workspaceFiles/readBytes",
            "payload": ["args": [
                "workspaceFileScopeId": sessionId, "path": path, "options": [String: Any](),
            ]],
        ])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MobileFilePreviewError.unavailable }
        let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        if contentType.hasPrefix("multipart/form-data") {
            let parts = try MobileMultipart.parse(data: data, contentType: contentType)
            guard let metadata = parts["metadata"],
                  let body = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
                  let result = body["result"] as? [String: Any] else {
                throw MobileFilePreviewError.unavailable
            }
            if result["ok"] as? Bool != true {
                let error = result["error"] as? [String: Any]
                throw MobileFilePreviewError.refused(MobileWorkspaceError.message(
                    code: error?["code"] as? String, fallback: error?["message"] as? String))
            }
            guard let attachments = body["attachments"] as? [[String: Any]],
                  let part = attachments.first?["part"] as? String,
                  let bytes = parts[part] else { throw MobileFilePreviewError.unavailable }
            if bytes.count > 25 * 1024 * 1024 { throw MobileFilePreviewError.tooLarge(bytes.count) }
            return MobileWorkspaceFile(path: path, name: MobileFilePreviewName.name(forPath: path), data: bytes)
        }
        if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = body["result"] as? [String: Any],
           result["ok"] as? Bool != true {
            let error = result["error"] as? [String: Any]
            throw MobileFilePreviewError.refused(MobileWorkspaceError.message(
                code: error?["code"] as? String, fallback: error?["message"] as? String))
        }
        throw MobileFilePreviewError.unavailable
    }

    #if DEBUG
    private func replyActionFixture(_ method: String, arguments: [String: Any]) throws -> Any {
        if method == "session/fork" {
            guard (arguments["request"] as? [String: Any])?["atSeq"] as? Int == 3 else { throw ChatFailure.unavailable }
            if ProcessInfo.processInfo.arguments.contains("fork-response-lost") { throw ChatFailure.unavailable }
            return ["sessionId": "fixture-fork"]
        }
        if method == "messageFeedback/list" { return ["ok": true, "value": ["items": Array(testFeedbackRecords.values)]] }
        let request = arguments["request"] as? [String: Any] ?? [:]
        guard let id = request["messageId"] as? String else { throw ChatFailure.unavailable }
        let mode = ProcessInfo.processInfo.arguments
        if mode.contains("feedback-rejected") { return ["ok": false, "error": ["code": "message-not-found"]] }
        if let observed = testFeedbackRecords[id] {
            if request["ifVersion"] as? String != observed["version"] as? String {
                return ["ok": false, "error": ["code": "version-conflict", "current": observed]]
            }
        } else if !(request["ifVersion"] is NSNull) {
            return ["ok": false, "error": ["code": "version-conflict", "current": NSNull()]]
        }
        if method == "messageFeedback/delete" {
            testFeedbackRecords.removeValue(forKey: id)
            return ["ok": true, "value": ["absent": true]]
        }
        let item: [String: Any] = ["messageId": id, "rating": request["rating"] ?? "positive", "version": UUID().uuidString]
        testFeedbackRecords[id] = item
        if mode.contains("feedback-response-lost") { throw ChatFailure.unavailable }
        return ["ok": true, "value": item]
    }
    #endif

    func loadSettings(computer: SavedComputer) async {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-balance"),
           arguments.indices.contains(index + 1) {
            let recharge = arguments[index + 1]
            let bonus = arguments.firstIndex(of: "--dsh-mobile-test-bonus")
                .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            let wallets: [[String: Any]] = [["balance": recharge, "currency": "CNY"]]
            let bonusWallets: [[String: Any]] = bonus.map { [["balance": $0, "currency": "CNY"]] } ?? []
            funds.account = Self.availableBalance(wallets + bonusWallets)
            funds.accountDetails = Self.balanceRows(wallets, label: "充值余额")
                + Self.balanceRows(bonusWallets, label: "赠金余额")
            models = [MobileModel(provider: "deepseek-account", model: "deepseek-v41-flash",
                                  name: "DeepSeek V41 Flash")]
            selectedModel = "deepseek-account/deepseek-v41-flash"
            if let index = arguments.firstIndex(of: "--dsh-mobile-test-api-balance"), arguments.indices.contains(index + 1) {
                funds.providers["deepseek-official"] = "¥" + arguments[index + 1]
                models.append(MobileModel(provider: "deepseek-official", model: "deepseek-chat",
                                          name: "DeepSeek V41 Flash"))
            }
            permissions = [
                RemotePermission(id: "read-only", name: "仅可查看", description: "只能读取，不允许修改文件"),
                RemotePermission(id: "workspace-write", name: "工作区内修改", description: "可修改工作区文件"),
                RemotePermission(id: "danger-full-access", name: "完全权限", description: "可访问整台电脑")
            ]
            selectedPermission = "danger-full-access"
            return
        }
        #endif
        settingsLoading = true
        defer { settingsLoading = false }
        do {
            async let modelValue = loadModelCatalog(computer: computer)
            async let permissionValue = call("permissionPresets/catalog", arguments: [:], computer: computer)
            if let catalog = try await modelValue as? [String: Any] {
                models = MobileModelCatalog.models(from: catalog)
                if selectedModel == nil, let fallback = MobileModelCatalog.defaultRoute(from: catalog) {
                    selectedModel = fallback
                }
            }
            if let catalog = try await permissionValue as? [String: Any] {
                permissions = (catalog["options"] as? [[String: Any]] ?? []).compactMap { item in
                    guard let id = item["value"] as? String else { return nil }
                    let labels: [String: (String, String)] = [
                        "read-only": ("仅可查看", "只能读取，不允许修改文件"),
                        "workspace-write": ("工作区内修改", "可修改工作区文件，超出范围需确认"),
                        "danger-full-access": ("完全权限", "可访问整台电脑，不再逐项请求批准"),
                        "auto": ("自动审核", "由模型审核工具操作，部分操作仍需你确认")
                    ]
                    let display = labels[id]
                    return RemotePermission(id: id, name: display?.0 ?? (item["name"] as? String ?? id),
                                            description: display?.1 ?? (item["description"] as? String ?? ""))
                }
            }
            await refreshBalances(computer: computer)
            error = nil
        } catch {
            self.error = "无法读取模型或权限设置，请重试"
        }
    }

    func refreshBalances(computer: SavedComputer) async {
        let revision = UUID()
        balanceRevision = revision
        balancesLoading = true
        defer { if revision == balanceRevision { balancesLoading = false } }
        let provider = selectedModel?.split(separator: "/").first.map(String.init)
        let value = await MobileBalanceSnapshot.load(provider: provider) { method, args in
            try await self.call(method, arguments: args, computer: computer)
        }
        guard revision == balanceRevision else { return }
        funds = value
    }

    private static func availableBalance(_ wallets: [[String: Any]]) -> String? {
        var amounts: [String: Decimal] = [:]
        for wallet in wallets {
            guard let amount = wallet["balance"] as? String,
                  let currency = wallet["currency"] as? String,
                  let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")) else { continue }
            amounts[currency, default: 0] += value
        }
        guard let currency = amounts["CNY"] == nil ? amounts.keys.sorted().first : "CNY",
              let amount = amounts[currency] else { return nil }
        return formatBalance(NSDecimalNumber(decimal: amount).stringValue, currency: currency)
    }

    private static func balanceRows(_ wallets: [[String: Any]], label: String) -> [String] {
        wallets.compactMap { wallet in
            guard let amount = wallet["balance"] as? String,
                  let currency = wallet["currency"] as? String else { return nil }
            return "\(label) \(formatBalance(amount, currency: currency))"
        }
    }

    private static func formatBalance(_ amount: String, currency: String) -> String {
        let symbol = currency == "CNY" ? "¥" : currency == "USD" ? "$" : "\(currency) "
        guard let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")) else {
            return "\(symbol)\(amount)"
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return "\(symbol)\(formatter.string(from: NSDecimalNumber(decimal: value)) ?? amount)"
    }

    /// Applies one model route and reasoning level to the current Session or continuable child subagent.
    /// - Parameters:
    ///   - model: route the user chose.
    ///   - effort: reasoning level id; `nil` keeps the model's default level.
    ///   - computer: pairing used for the authenticated request.
    ///   - sessionId: Session receiving the selection.
    ///   - subagent: optional child subagent context; when present, routes through `subagents/selectModelByUser`.
    /// - Returns: `true` when the Host confirmed the selection.
    func selectModel(_ model: MobileModel, effort: String?, computer: SavedComputer,
                     sessionId: String, subagent: MobileSubagentContext? = nil) async -> Bool {
        guard selectingModelID == nil else { return false }
        if let subagent, !subagent.isContinuable {
            modelSelectionError = subagent.readOnlyNotice
            return false
        }
        guard MobileModelCatalog.requiresSelection(currentModel: selectedModel, currentEffort: selectedEffort,
                                                   model: model, effort: effort) else { return true }
        selectingModelID = model.id
        modelSelectionError = nil
        defer { selectingModelID = nil }
        do {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-model-selection") {
                let success = await withCheckedContinuation { continuation in
                    testModelCompletion = continuation
                    testModelPending = true
                }
                guard success else {
                    modelSelectionError = "模型切换被拒绝，请重试"
                    return false
                }
                selectedModel = model.id
                selectedEffort = effort ?? model.defaultEffort
                return true
            }
            if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-api-balance") {
                selectedModel = model.id
                selectedEffort = effort ?? model.defaultEffort
                return true
            }
            #endif
            if let subagent, let session, let origin = URL(string: computer.origin) {
                try await MobileComposerTransport(session: session, origin: origin)
                    .selectSubagentModel(childSessionId: subagent.childSessionId,
                                         provider: model.provider,
                                         model: model.model,
                                         effort: effort)
                selectedModel = model.id
                selectedEffort = effort ?? model.defaultEffort
                funds.providers.removeAll()
                Task { await refreshBalances(computer: computer) }
                return true
            }
            var request: [String: Any] = ["sessionId": sessionId, "provider": model.provider, "model": model.model]
            if let effort { request["reasoningEffort"] = effort }
            _ = try await call("session/selectModel", arguments: ["request": request], computer: computer)
            selectedModel = model.id
            selectedEffort = effort ?? model.defaultEffort
            funds.providers.removeAll()
            Task { await refreshBalances(computer: computer) }
            MobileModelPreference.save(model.id, effort: selectedEffort, computerID: computer.id)
            return true
        } catch MobileComposerFailure.hostRejected(let code, let message, _) {
            modelSelectionError = MobileComposerFailure.localizedHostMessage(code: code, fallback: message)
            return false
        } catch {
            modelSelectionError = "未确认模型切换结果，正在重新读取当前模型"
            await retry(computer: computer, sessionId: sessionId)
            return false
        }
    }

    func selectPermission(_ permission: RemotePermission, computer: SavedComputer, sessionId: String) async {
        do {
            let value = try await call("commands/execute", arguments: ["agentId": sessionId,
                "line": "/permission \(permission.id)", "submittedAttachments": []], computer: computer)
            guard let response = value as? [String: Any],
                  let result = response["result"] as? [String: Any],
                  result["kind"] as? String == "success" else { throw ChatFailure.unavailable }
            selectedPermission = permission.id
            error = nil
        } catch { self.error = "访问权限切换失败，请重试" }
    }

    func disconnect() {
        #if DEBUG
        testSendCompletion?.resume(returning: false)
        testSendCompletion = nil
        testSendPending = false
        testModelCompletion?.resume(returning: false)
        testModelCompletion = nil
        testModelPending = false
        #endif
        generation = UUID()
        streamPublication?.cancel()
        streamPublication = nil
        disconnectToolOutputs()
        heartbeat.stop()
        retryTask?.cancel()
        retryTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        origin = nil
        cancelling = false
        connected = false
        reconnecting = false
    }

    private enum ChatFailure: LocalizedError, Equatable {
        case unavailable
        case pairingExpired
        /// One typed Host refusal carrying its machine code.
        case rejected(code: String, message: String?)
        var errorDescription: String? {
            switch self {
            case .unavailable: "连接已失效或服务器不可用"
            case .pairingExpired: "配对已过期，请从电脑重新扫码连接"
            case .rejected(_, let message): message ?? "此电脑拒绝了这次操作"
            }
        }
    }
}

private struct MobileForkTarget: Identifiable { let id: String }

/// One or more images the full-screen viewer was opened for.
private struct MobileImageViewerTarget: Identifiable {
    let id = UUID()
    let references: [MobileImageRef]
    let initialIndex: Int
}

/// Non-publishing scroll and lifecycle bookkeeping so high-frequency scroll geometry updates never re-render the chat tree.
@MainActor
private final class ChatScrollState: ObservableObject {
    var topVisibleID: String?
    var bottomPosition: CGFloat = .infinity
    var draggingTranscript = false
    var lastAutoScrollAt = Date.distantPast
    var suppressAutoScroll = false
    var connectedSessionID: String?
}

struct RemoteChatView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var userBubbleSize: CGFloat = 15.5
    @ObservedObject var connection: MobileConnection
    @EnvironmentObject private var interactions: MobileInteractionCenter
    @State private var computer: SavedComputer
    /// When the scene last entered the background, so the foreground return can tell whether the socket went stale.
    @State private var backgroundedAt: Date?
    let sessionId: String
    let title: String
    let project: String
    let onUnauthorized: () -> Void
    /// Requests a fresh draft after this conversation closes.
    let onNewConversation: () -> Void
    /// Present when this conversation view displays a direct child subagent Session.
    let subagent: MobileSubagentContext?

    /// Creates one conversation bound to its paired computer.
    /// - Parameters:
    ///   - connection: owner of the paired routes, used when the LAN route stops answering.
    ///   - computer: paired computer the conversation started on.
    ///   - sessionId: Session shown in this conversation.
    ///   - title: initial title before the Host reports one.
    ///   - project: project label shown under the title.
    ///   - onUnauthorized: called when the pairing no longer authenticates.
    ///   - onNewConversation: requests a fresh draft after closing.
    ///   - subagent: optional child subagent context when opened from a parent Session.
    init(connection: MobileConnection, computer: SavedComputer, sessionId: String, title: String,
         project: String, onUnauthorized: @escaping () -> Void, onNewConversation: @escaping () -> Void = {},
         subagent: MobileSubagentContext? = nil) {
        _connection = ObservedObject(wrappedValue: connection)
        _computer = State(initialValue: computer)
        self.sessionId = sessionId
        self.title = title
        self.project = project
        self.onUnauthorized = onUnauthorized
        self.onNewConversation = onNewConversation
        self.subagent = subagent
    }
    @StateObject private var chat = RemoteChat()
    @StateObject private var voice = MobileVoiceInput()
    @StateObject private var readAloud = MobileReadAloudPlayer()
    @StateObject private var scrollState = ChatScrollState()
    @State private var voiceBaseDraft = ""
    @State private var draft = ""
    @State private var showingWorkspace = false
    @State private var showingSettings = false
    @State private var showingSubagents = false
    @State private var showingModels = false
    @State private var modelPickerDetent: PresentationDetent = .medium
    @State private var viewerTarget: MobileImageViewerTarget?
    @State private var editingQueueItem: MobileQueuedItem?
    @State private var removingQueueItem: MobileQueuedItem?
    @State private var queueDraft = ""
    @State private var queueSaving = false
    @FocusState private var queueEditFocused: Bool
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var sendTask: Task<Void, Never>?
    @State private var pendingSubmission: MobilePendingSubmission?
    @State private var draftStorageError: String?
    @State private var draftLoaded = false
    /// Whether a message sent while a turn runs waits in the queue or steers that turn.
    @AppStorage(MobilePreferences.followUpDeliveryKey) private var followUpDelivery = MobilePromptDelivery.queue.rawValue
    /// Whether the optional compact context-window usage pill is shown inside the chat.
    @AppStorage(MobilePreferences.showContextUsageKey) private var showContextUsage = false
    /// Preferred speech-to-text engine (`auto`, `host`, or `onDevice`).
    @AppStorage(MobilePreferences.voiceEngineKey) private var voiceEngineRaw = MobileVoiceEngine.auto.rawValue
    @State private var effortTarget: MobileModel?
    @State private var effortDismissPicker = false
    @StateObject private var additions = MobileComposerAdditions()
    @State private var pendingPermission: RemotePermission?
    @State private var pendingComposerPermission: RemotePermission?
    @State private var confirmingGoalClear = false
    @State private var editingGoal = false
    @State private var goalDraft = ""
    @State private var showingRename = false
    @State private var renameDraft = ""
    @State private var renameSaving = false
    @State private var renameError: String?
    @FocusState private var renameFocused: Bool
    @State private var toastMessage: String?
    @State private var showingSearch = false
    @State private var searchQuery = ""
    @State private var searchMatchIndex = 0
    @State private var cachedSearchMatches: [String] = []
    @FocusState private var searchFocused: Bool
    @FocusState private var composerFocused: Bool
    @State private var followingLatest = true
    /// Row to restore the next time this conversation finishes loading.
    @State private var savedAnchorID: String?
    @State private var restoredReadingPosition = false
    @State private var bottomVisible = true
    @State private var readingComposer = false
    @State private var forkTarget: MobileForkTarget?
    @State private var subagentTarget: MobileSubagentContext?
    @State private var showingFiles = false
    @State private var scrollRequestCount = 0
    private let bottomAnchor = "chat-bottom"

    private var effectiveSubagent: MobileSubagentContext? {
        guard let subagent else { return nil }
        let resolvedMode = chat.liveSubagentMode ?? subagent.mode
        return MobileSubagentContext(
            parentSessionId: subagent.parentSessionId,
            childSessionId: subagent.childSessionId,
            mode: resolvedMode,
            displayName: subagent.displayName)
    }

    var body: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if chat.loading { chatLoadingSkeleton }
                            if chat.lines.isEmpty && !chat.loading {
                                chatEmptyState
                            }
                            if chat.hasOlderHistory {
                                Button {
                                    let anchor = scrollState.topVisibleID
                                    scrollState.suppressAutoScroll = true
                                    followingLatest = false
                                    Task {
                                        await chat.loadOlderHistory(computer: computer, sessionId: sessionId)
                                        try? await Task.sleep(for: .milliseconds(60))
                                        if let anchor { reader.scrollTo(anchor, anchor: .top) }
                                        scrollState.suppressAutoScroll = false
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        if chat.loadingOlderHistory {
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(chat.loadingOlderHistory ? "正在加载更早消息…" : "加载更早消息")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(chat.loadingOlderHistory)
                                .accessibilityIdentifier("loadOlderHistory")
                            }
                            ForEach(chat.displayLines, id: \.presentationID) { line in
                                chatRow(line)
                                    .id(line.presentationID)
                                    .background {
                                        GeometryReader { row in
                                            Color.clear.preference(key: TranscriptRowOffsets.self,
                                                value: [line.presentationID: row.frame(in: .named("chatTranscript")).minY])
                                        }
                                    }
                            }
                        }
                        if chat.liveActive && chat.liveText.isEmpty
                            && !chat.displayLines.contains(where: { $0.role == "process" })
                            && !chat.displayLines.contains(where: { $0.role == "turn" }) {
                            Label("正在思考", systemImage: "sparkle")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if interactions.isAwaitingDecision(sessionId: sessionId)
                            && !chat.lines.contains(where: { $0.role == "turn" && $0.endedAt == nil }) {
                            Label("等待你的确认", systemImage: "hand.raised")
                                .font(.caption).foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("awaitingDecisionBanner")
                        }
                        Color.clear.frame(height: 1)
                            .id(bottomAnchor)
                            .background {
                                GeometryReader { anchor in
                                    Color.clear.preference(key: ChatBottomPreference.self,
                                                           value: anchor.frame(in: .named("chatTranscript")))
                                }
                            }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                }
                .coordinateSpace(name: "chatTranscript")
                .accessibilityIdentifier("chatTranscript")
                .refreshable { await chat.resume(computer: computer, sessionId: sessionId) }
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(TranscriptRowOffsets.self) { offsets in
                    guard !offsets.isEmpty else { return }
                    let ordered = offsets.sorted { $0.value < $1.value }
                    // The first row whose top edge is still at or below the viewport's top edge.
                    scrollState.topVisibleID = (ordered.first { $0.value >= 0 } ?? ordered.last)?.key
                }
                .onPreferenceChange(ChatBottomPreference.self) { frame in
                    guard !frame.isNull, !frame.isEmpty else { return }
                    let movedTowardBottom = frame.minY < scrollState.bottomPosition
                    scrollState.bottomPosition = frame.minY
                    let isVisible = frame.minY <= viewport.size.height + 12 && frame.maxY >= 0
                    if isVisible != bottomVisible {
                        bottomVisible = isVisible
                    }
                    if isVisible && movedTowardBottom && !scrollState.draggingTranscript {
                        if !followingLatest { followingLatest = true }
                        if readingComposer {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                readingComposer = false
                            }
                        }
                        savedAnchorID = nil
                        MobileReadingPosition.clear(computerID: computer.id, sessionID: sessionId)
                    }
                    if followingLatest && !isVisible && !scrollState.suppressAutoScroll {
                        scrollToNewest(reader: reader)
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { gesture in
                    let vertical = abs(gesture.translation.height) > abs(gesture.translation.width) * 1.2
                    guard vertical else { return }
                    scrollState.draggingTranscript = true
                    if gesture.translation.height > 28 && !readingComposer {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            readingComposer = true
                        }
                    }
                    if gesture.translation.height > 12 && followingLatest {
                        followingLatest = false
                    }
                }.onEnded { gesture in
                    let wasDragging = scrollState.draggingTranscript
                    scrollState.draggingTranscript = false
                    guard wasDragging else { return }
                    if readingComposer && gesture.translation.height > 28 {
                        composerFocused = false
                    }
                    if gesture.translation.height < 0 && bottomVisible {
                        followingLatest = true
                        if readingComposer {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                readingComposer = false
                            }
                        }
                        savedAnchorID = nil
                        MobileReadingPosition.clear(computerID: computer.id, sessionID: sessionId)
                    } else if !followingLatest, let topID = scrollState.topVisibleID {
                        savedAnchorID = topID
                        MobileReadingPosition.save(topID, computerID: computer.id, sessionID: sessionId)
                    }
                })
                .onChange(of: chat.lines) { _ in
                    if showingSearch { recomputeSearchMatches() }
                    restoreReadingPositionIfNeeded(reader: reader)
                    if !scrollState.suppressAutoScroll {
                        scrollToNewest(reader: reader)
                    }
                }
                .onChange(of: chat.liveText) { _ in
                    scrollToNewest(reader: reader)
                }
                .onChange(of: chat.loading) { loading in
                    guard !loading else { return }
                    if showingSearch { recomputeSearchMatches() }
                    restoreReadingPositionIfNeeded(reader: reader)
                    if followingLatest { reader.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                .onChange(of: viewport.size.height) { _ in
                    if followingLatest {
                        withAnimation(.easeOut(duration: 0.18)) {
                            reader.scrollTo(bottomAnchor, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: scrollRequestCount) { _ in
                    followingLatest = true
                    if readingComposer {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            readingComposer = false
                        }
                    }
                    savedAnchorID = nil
                    MobileReadingPosition.clear(computerID: computer.id, sessionID: sessionId)
                    withAnimation { reader.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !bottomVisible && !followingLatest && !chat.loading {
                        Button {
                            followingLatest = true
                            savedAnchorID = nil
                            MobileReadingPosition.clear(computerID: computer.id, sessionID: sessionId)
                            MobileHaptics.selection()
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                                readingComposer = false
                                reader.scrollTo(bottomAnchor, anchor: .bottom)
                            }
                        } label: {
                            if chat.running || chat.liveActive {
                                HStack(spacing: 6) {
                                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                                    Text("新回复").font(.caption.weight(.semibold))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                                .mobileGlass(in: Capsule(), interactive: true)
                            } else {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                                    .mobileGlass(in: Circle(), interactive: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("回到最新")
                        .accessibilityIdentifier("chatJumpToLatest")
                        .padding(16)
                        .transition(.scale(scale: 0.84).combined(with: .opacity))
                    }
                }
                .animation(.snappy(duration: 0.22), value: !bottomVisible && !followingLatest && !chat.loading)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    chatHeader
                    if showingSearch {
                        chatSearchBar(reader: reader)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                chatBottomArea
            }
        }
        .mobileToast($toastMessage, topPadding: 64)
        .background(Color(uiColor: .systemBackground))
        .toolbar(.hidden, for: .navigationBar)
        .mobileSwipeBackEnabled()
        .task(id: sessionId) {
            restoreDraft()
            savedAnchorID = MobileReadingPosition.load(computerID: computer.id, sessionID: sessionId)
            chat.connection = connection
            if #available(iOS 16.1, *) {
                MobileLiveActivity.registrar = { token, activityId in
                    await chat.registerLiveActivity(token: token, activityId: activityId, project: project)
                }
                MobileLiveActivity.unregisterer = { activityId in
                    await chat.unregisterLiveActivity(activityId: activityId)
                }
            }
            voice.onAutoFinalized = { transcript in
                draft = mergedVoiceDraft(transcript)
            }
            if scrollState.connectedSessionID != sessionId || (!chat.connected && !chat.reconnecting) {
                scrollState.connectedSessionID = sessionId
                readAloud.observeStatus(computer: computer)
                await chat.connect(computer: computer, sessionId: sessionId)
                await chat.loadSettings(computer: computer)
                await chat.loadSpeechCatalog(computer: computer)
                await chat.loadFeedback(computer: computer)
            }
        }
        .fullScreenCover(item: $forkTarget) { target in
            RemoteChatView(connection: connection, computer: computer, sessionId: target.id,
                           title: "分支对话", project: project, onUnauthorized: onUnauthorized,
                           onNewConversation: {
                               forkTarget = nil
                               dismiss()
                               onNewConversation()
                           })
        }
        .fullScreenCover(item: $subagentTarget) { target in
            RemoteChatView(connection: connection, computer: computer, sessionId: target.childSessionId,
                           title: target.displayName, project: project, onUnauthorized: onUnauthorized,
                           onNewConversation: {
                               subagentTarget = nil
                               dismiss()
                               onNewConversation()
                           },
                           subagent: target)
        }
        .fullScreenCover(item: $viewerTarget) { target in
            MobileImageViewer(references: target.references,
                              initialIndex: target.initialIndex,
                              thumbnail: { chat.attachmentImage($0) },
                              loader: { await chat.attachmentData($0) })
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { saveDraftNow() }
            if phase == .background { backgroundedAt = .now }
            if phase == .active {
                // Sequence reconnect before settings refresh so disconnect does not invalidate the settings request.
                let stale = MobileResumePolicy.mustReconnect(backgroundedAt: backgroundedAt)
                backgroundedAt = nil
                Task {
                    if !chat.loading && (stale || !chat.connected) {
                        await chat.resume(computer: computer, sessionId: sessionId)
                    }
                    await chat.loadSettings(computer: computer)
                    await chat.loadSpeechCatalog(computer: computer)
                    readAloud.refreshStatus(computer: computer)
                }
            }
        }
        .onChange(of: connection.computers) { items in
            guard let updated = items.first(where: { $0.id == computer.id }),
                  updated.connectionURL != computer.connectionURL else { return }
            computer = updated
            readAloud.refreshStatus(computer: updated)
        }
        .onChange(of: draft) { _ in
            scheduleDraftSave()
        }
        .onChange(of: additions.mode) { _ in scheduleDraftSave() }
        .onChange(of: additions.attachments) { _ in saveDraftNow() }
        .onChange(of: chat.running) { _ in
            updateLiveActivity()
        }
        .onChange(of: chat.liveActivityDetail) { _ in updateLiveActivity() }
        .onChange(of: chat.sessionTitle) { _ in
            if chat.running { updateLiveActivity() }
        }
        .onDisappear {
            saveDraftNow()
            MobileReadingPosition.save(followingLatest ? nil : scrollState.topVisibleID,
                                       computerID: computer.id, sessionID: sessionId)
            // Keep the chat socket and image loader alive while presenting an in-chat full-screen image viewer, fork, or child subagent.
            guard viewerTarget == nil && forkTarget == nil && subagentTarget == nil else { return }
            sendTask?.cancel()
            voice.cancel()
            readAloud.leave(sessionId: sessionId)
            readAloud.disconnect()
            scrollState.connectedSessionID = nil
            chat.disconnect()
            if #available(iOS 16.1, *) {
                MobileLiveActivity.leaveChat(sessionId: sessionId, stillRunning: chat.running)
            }
        }
        .alert("清除当前目标？", isPresented: $confirmingGoalClear) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                Task { await chat.composerCommand("/goal clear", computer: computer, sessionId: sessionId) }
            }
        } message: { Text("清除后将停止自动追求此目标，已有对话会保留") }
        .confirmationDialog("切换为完全权限？", isPresented: Binding(
            get: { pendingComposerPermission != nil },
            set: { if !$0 { pendingComposerPermission = nil } }
        ), titleVisibility: .visible) {
            if let permission = pendingComposerPermission {
                Button("确认切换为 \(permission.name)", role: .destructive) {
                    pendingComposerPermission = nil
                    MobileHaptics.notify(.warning)
                    Task { await chat.selectPermission(permission, computer: computer, sessionId: sessionId) }
                }
            }
            Button("取消", role: .cancel) { pendingComposerPermission = nil }
        } message: {
            Text(pendingComposerPermission?.description ?? "开启完全权限后，工具操作将不再逐项请求批准。")
        }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            HStack {
                if chat.testSendPending {
                    Button("完成测试发送") { chat.completeTestSend() }
                }
                if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-tool-output") {
                    Button("追加测试输出") { chat.appendTestToolOutput() }.accessibilityIdentifier("advanceInlineOutput")
                }
                if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-append") {
                    Button("追加测试回复") { chat.appendTestReply() }
                }
                if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-assistant-batches") {
                    Button("追加回复事件") { chat.appendTestAssistantBatch() }
                }
            }
            .font(.caption).padding(.top, 66)
        }
        .environment(\.advanceToolOutputFixture, toolOutputFixtureAction)
        #endif
        .sheet(isPresented: $showingWorkspace) {
            if let url = URL(string: computer.connectionURL) {
                DshWebView(url: url, sessionId: sessionId, onUnauthorized: onUnauthorized)
            }
        }
        .mobileComposerActions(additions, computer: computer, planActive: chat.planActive,
                               imageLimits: chat.imageLimits,
                               allowPlanAndGoal: effectiveSubagent == nil,
                               onPluginsChanged: {
                                   readAloud.refreshStatus(computer: computer)
                                   Task { await chat.loadSpeechCatalog(computer: computer) }
                               }) {
            Task { await chat.composerCommand("/plan off", computer: computer, sessionId: sessionId) }
        }
        .sheet(isPresented: $showingRename) {
            let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            NavigationStack {
                Form {
                    Section {
                        TextField("对话名称", text: $renameDraft)
                            .focused($renameFocused)
                            .submitLabel(.done)
                            .onSubmit { submitChatRename() }
                            .disabled(renameSaving)
                        if let renameError {
                            Label(renameError, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    } footer: {
                        HStack {
                            Text("名称最多 120 个字符")
                            Spacer()
                            Text("\(trimmed.count)/120")
                                .monospacedDigit()
                                .foregroundStyle(trimmed.count > 120 ? .red : .secondary)
                        }
                    }
                }
                .navigationTitle("重命名对话")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showingRename = false }
                            .disabled(renameSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if renameSaving {
                            ProgressView()
                        } else {
                            Button("保存") { submitChatRename() }
                                .disabled(trimmed.isEmpty || trimmed.count > 120)
                        }
                    }
                }
                .onAppear {
                    renameError = nil
                    renameFocused = true
                }
            }
            .interactiveDismissDisabled(renameSaving)
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $editingQueueItem) { item in
            let trimmed = queueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            NavigationStack {
                Form {
                    Section("排队消息") {
                        TextField("消息内容", text: $queueDraft, axis: .vertical)
                            .lineLimit(2...8)
                            .focused($queueEditFocused)
                            .disabled(queueSaving)
                        if let error = chat.queueError {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .navigationTitle("编辑排队消息")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { editingQueueItem = nil }
                            .disabled(queueSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if queueSaving {
                            ProgressView()
                        } else {
                            Button("保存") {
                                guard !trimmed.isEmpty else { return }
                                queueSaving = true
                                Task {
                                    await chat.updateQueue(item, action: .edit(trimmed), computer: computer,
                                                           sessionId: sessionId)
                                    queueSaving = false
                                    if chat.queueError == nil {
                                        MobileHaptics.notify(.success)
                                        editingQueueItem = nil
                                    } else {
                                        MobileHaptics.notify(.error)
                                    }
                                }
                            }
                            .disabled(trimmed.isEmpty)
                        }
                    }
                }
                .onAppear {
                    chat.queueError = nil
                    queueEditFocused = true
                }
            }
            .interactiveDismissDisabled(queueSaving)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("编辑目标", isPresented: $editingGoal) {
            TextField("目标", text: $goalDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let objective = goalDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !objective.isEmpty else { return }
                runGoalCommand("/goal edit \(objective)")
            }
        } message: {
            Text("新描述会用于下一次目标轮次。")
        }
        .confirmationDialog("删除这条排队消息？", isPresented: Binding(
            get: { removingQueueItem != nil },
            set: { if !$0 { removingQueueItem = nil } }
        ), titleVisibility: .visible) {
            if let item = removingQueueItem {
                Button("删除", role: .destructive) {
                    removingQueueItem = nil
                    Task {
                        await chat.updateQueue(item, action: .remove, computer: computer,
                                               sessionId: sessionId)
                    }
                }
            }
            Button("取消", role: .cancel) { removingQueueItem = nil }
        }
        .sheet(isPresented: $showingModels) {
            modelPicker
                .task {
                    if chat.models.isEmpty {
                        await chat.loadSettings(computer: computer)
                    } else {
                        await chat.refreshBalances(computer: computer)
                    }
                }
        }
        .sheet(isPresented: $showingFiles) {
            MobileFileBrowserView(
                loadDirectory: { try await chat.loadWorkspaceDirectory(path: $0, computer: computer) },
                loadFile: { try await chat.loadWorkspaceFile(path: $0) })
        }
        .sheet(isPresented: $showingSubagents) {
            MobileSubagentSheet(entries: chat.subagents,
                                activities: chat.lines.flatMap(\.activities),
                                onOpen: { entry in
                                    if let target = MobileSubagentContext.from(entry: entry, parentSessionId: sessionId) {
                                        readAloud.stop()
                                        subagentTarget = target
                                    }
                                })
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                Form {
                    Section {
                        if chat.models.isEmpty { Text("暂无可选模型").foregroundStyle(.secondary) }
                        ForEach(chat.models) { model in
                            Button {
                                chooseModel(model, dismissPicker: false)
                            } label: {
                                modelSelectionRow(model)
                            }
                            .disabled(chat.selectingModelID != nil || !chat.connected || effectiveSubagent?.isReadOnly == true)
                            .accessibilityLabel(mobileModelDisplayName(model.name, modelID: model.model, provider: model.provider))
                            .accessibilityValue(chat.selectingModelID == model.id ? "正在切换" : chat.selectedModel == model.id ? "当前模型" : "")
                            .accessibilityHint("\(model.provider)/\(model.model)")
                        }
                    } header: {
                        Text("模型")
                    } footer: {
                        if let activeSubagent = effectiveSubagent {
                            Text(activeSubagent.isReadOnly ? activeSubagent.readOnlyNotice : "切换模型仅影响当前子智能体，不会改变主会话默认模型。")
                        }
                    }
                    if let error = chat.modelSelectionError { Text(error).foregroundStyle(.orange) }
                    Section("运行中发送") {
                        Picker("运行中发送", selection: $followUpDelivery) {
                            Text("排队发送").tag(MobilePromptDelivery.queue.rawValue)
                            Text("插话发送").tag(MobilePromptDelivery.steer.rawValue)
                        }
                    }
                    Section {
                        Picker("语音输入引擎", selection: $voiceEngineRaw) {
                            ForEach(MobileVoiceEngine.allCases, id: \.rawValue) { engine in
                                Text(engine.title).tag(engine.rawValue)
                            }
                        }
                        if let provider = chat.speechCatalog?.selectedProvider, chat.speechCatalog?.canRecordOnHost == true {
                            HStack {
                                Text("电脑端语音服务")
                                Spacer()
                                Text("已就绪 · \(provider.shortBadge)")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        } else {
                            HStack {
                                Text("电脑端语音服务")
                                Spacer()
                                Text("未就绪（自动用本机听写）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !readAloud.status.voices.isEmpty {
                            ForEach(readAloud.status.voices, id: \.self) { voiceId in
                                let selected = readAloud.status.voice == voiceId
                                let sampleState = readAloud.samplePhase(for: voiceId)
                                HStack(spacing: 10) {
                                    Button {
                                        Task {
                                            if await readAloud.selectVoice(voiceId, computer: computer) {
                                                MobileHaptics.selection()
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text("朗读音色 · \(MobileReadAloudStatus.localizedVoiceName(voiceId))")
                                                .foregroundStyle(.primary)
                                            Spacer()
                                            if selected {
                                                Image(systemName: "checkmark")
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        readAloud.toggleSample(voice: voiceId, language: "zh", computer: computer)
                                    } label: {
                                        if sampleState == .loading {
                                            ProgressView().controlSize(.mini).frame(width: 44, height: 28)
                                        } else {
                                            Text(sampleState == .playing ? "停止" : "试听")
                                                .font(.caption.weight(.medium))
                                                .frame(minWidth: 44, minHeight: 28)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        } else if readAloud.status.state == .signInRequired {
                            Text("朗读功能需在电脑端登录 DeepSeek 账号或配置 API Key")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("语音与朗读")
                    } footer: {
                        Text(MobilePreferences.voiceEngine(from: voiceEngineRaw).subtitle)
                    }
                    if effectiveSubagent == nil {
                        Section {
                            if chat.permissions.isEmpty { Text("暂无权限选项").foregroundStyle(.secondary) }
                            ForEach(chat.permissions) { permission in
                                Button {
                                    pendingPermission = permission
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text(permission.name).foregroundStyle(.primary)
                                            if !permission.description.isEmpty {
                                                Text(permission.description).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if chat.selectedPermission == permission.id {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("访问权限")
                        } footer: {
                            Text("选项来自电脑端权限目录；切换只影响当前会话。")
                        }
                    }
                    Section("模型额度") {
                        HStack {
                            Text("账号余额")
                            Spacer()
                            Text(chat.funds.account ?? "暂不可用")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(chat.balanceDetails.enumerated()), id: \.offset) { _, detail in
                            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        let apiProviders = Array(Set(chat.models.map(\.provider).filter { $0 != "deepseek-account" }
                            + Array(chat.funds.providers.keys))).sorted()
                        if apiProviders.isEmpty {
                            HStack {
                                Text("API 余额")
                                Spacer()
                                Text("暂不可用").foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(apiProviders, id: \.self) { provider in
                                HStack {
                                    Text(apiProviders.count == 1 ? "API 余额" : "API · \(provider)")
                                    Spacer()
                                    Text(chat.funds.providers[provider] ?? "暂不可用")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        if let budget = chat.contextBudget { Text(budget).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                        if let usage = chat.tokenUsage { Text(usage).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                    if chat.settingsLoading { ProgressView() }
                }
                .navigationTitle("会话设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingSettings = false }
                    }
                }
                .confirmationDialog("切换访问权限", isPresented: Binding(
                    get: { pendingPermission != nil },
                    set: { if !$0 { pendingPermission = nil } }
                ), titleVisibility: .visible) {
                    if let permission = pendingPermission {
                        Button("切换为 \(permission.name)",
                               role: permission.id == "danger-full-access" ? .destructive : nil) {
                            Task { await chat.selectPermission(permission, computer: computer, sessionId: sessionId) }
                            pendingPermission = nil
                        }
                    }
                    Button("取消", role: .cancel) { pendingPermission = nil }
                } message: {
                    Text(pendingPermission?.description ?? "此设置会影响当前会话的工具访问范围")
                }
            }
            .task { await chat.loadSettings(computer: computer) }
            .confirmationDialog("选择思考深度", isPresented: effortDialog, titleVisibility: .visible) {
                effortOptions()
                Button("取消", role: .cancel) { effortTarget = nil }
            } message: { Text(effortDialogMessage) }
        }
    }

    private func submitChatRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120, !renameSaving else { return }
        renameSaving = true
        renameError = nil
        Task {
            let message = await chat.renameSession(to: trimmed, computer: computer, sessionId: sessionId)
            renameSaving = false
            if let message {
                renameError = message
                MobileHaptics.notify(.error)
            } else {
                MobileHaptics.notify(.success)
                showingRename = false
                toastMessage = "已更新对话名称"
            }
        }
    }

    private var chatHeader: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            .mobileGlass(in: Circle(), interactive: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(chatTitle)
                        .font(.headline)
                        .lineLimit(1)
                    if let activeSubagent = effectiveSubagent {
                        Text(activeSubagent.headerBadge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(activeSubagent.isContinuable ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((activeSubagent.isContinuable ? Color.accentColor : Color.secondary).opacity(0.12),
                                        in: Capsule())
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                HStack(spacing: 5) {
                    Circle()
                        .fill(chat.connected ? Color.green : (chat.reconnecting || chat.loading ? Color.orange : Color.red))
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(chat.connected ? "已连接" : (chat.reconnecting ? "重连中" : "未连接"))
                    Text("\(project) · \(computer.name)\(computer.usingFallback ? " · 中继" : "")")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if showContextUsage, let usage = chat.contextUsage {
                    Text(usage.compactText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(usage.isLow ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("chatContextUsagePill")
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                if effectiveSubagent == nil {
                    Button {
                        MobileHaptics.selection()
                        dismiss()
                        onNewConversation()
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 17, weight: .medium))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建对话")
                    .mobileGlass(in: Circle(), interactive: true)
                }
                Menu {
                    Button {
                        showingSettings = true
                    } label: { Label("模型、语音与设置", systemImage: "slider.horizontal.3") }
                    Button {
                        showingFiles = true
                    } label: { Label("浏览文件", systemImage: "folder") }
                    Button {
                        showingWorkspace = true
                    } label: { Label("完整工作区", systemImage: "safari") }
                    Divider()
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { showingSearch = true }
                        composerFocused = false
                        recomputeSearchMatches()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(120))
                            searchFocused = true
                        }
                    } label: { Label("搜索对话内容", systemImage: "magnifyingglass") }
                    if effectiveSubagent == nil {
                        Button {
                            renameDraft = chat.sessionTitle ?? title
                            showingRename = true
                        } label: { Label("重命名对话", systemImage: "pencil") }
                    }
                    Button {
                        UIPasteboard.general.string = sessionId
                        MobileHaptics.impact(.light)
                        toastMessage = "已复制会话 ID"
                    } label: { Label("复制会话 ID", systemImage: "doc.on.doc") }
                    Button {
                        Task { await chat.resume(computer: computer, sessionId: sessionId) }
                    } label: { Label("重新同步对话", systemImage: "arrow.clockwise") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("更多")
                .mobileGlass(in: Circle(), interactive: true)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private var chatBottomArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            draftDeliveryFeedback
            if let error = chat.error, !chat.lines.isEmpty || chat.loading {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(error).font(.caption).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if !chat.reconnecting && !chat.connected {
                        Button("重试") {
                            Task { await chat.retry(computer: computer, sessionId: sessionId) }
                        }
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 44)
                    } else if !chat.reconnecting {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { chat.error = nil }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭错误提示")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if let statusError = chat.composerStatusError {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill").font(.caption).foregroundStyle(.orange)
                    Text(statusError).font(.caption).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { chat.composerStatusError = nil }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭状态提示")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if let voiceError = voice.error {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill").font(.caption).foregroundStyle(.orange)
                    Text(voiceError).font(.caption).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Button {
                        voice.clearError()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭语音提示")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if let readAloudNotice = readAloud.notice {
                HStack(spacing: 6) {
                    Image(systemName: "speaker.slash.fill").font(.caption).foregroundStyle(.orange)
                    Text(readAloudNotice).font(.caption).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Button {
                        readAloud.clearNotice()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭朗读提示")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if chat.planActive && additions.mode != .plan && effectiveSubagent == nil {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: "list.bullet")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.indigo)
                        Text("方案模式")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("退出方案模式") {
                            Task { await chat.composerCommand("/plan off", computer: computer, sessionId: sessionId) }
                        }
                        .font(.caption.weight(.medium))
                        .frame(minHeight: 40)
                        .disabled(chat.sending)
                    }
                    if chat.planPending {
                        Text("方案模式切换将在下一条消息生效")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            if chat.running {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if let seconds = chat.silentSeconds(now: context.date) {
                        HStack(spacing: 8) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(MobileSilenceLabel.text(seconds: seconds))
                                .font(.caption).foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Button("停止") {
                                Task { await chat.cancel(computer: computer, sessionId: sessionId, subagent: effectiveSubagent) }
                            }
                            .font(.caption).foregroundStyle(.secondary).frame(minHeight: 44)
                            Button("重新同步") {
                                Task { await chat.retry(computer: computer, sessionId: sessionId) }
                            }
                            .font(.caption.weight(.semibold)).frame(minHeight: 44)
                            .accessibilityIdentifier("resyncSilentChat")
                        }
                        .padding(.horizontal, 12)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
            if chat.toolOutputUnavailable && chat.running {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("实时输出服务暂不可用，工具最终结果仍会显示")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("重新连接") { Task { await chat.retry(computer: computer, sessionId: sessionId) } }
                        .font(.caption.weight(.medium)).frame(minHeight: 44)
                }
                .padding(.horizontal, 12)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 6) {
                subagentStrip
                if effectiveSubagent == nil, !chat.running, chat.continuationEnding != nil, chat.queuedItems.isEmpty {
                    continuationBanner
                }
                if effectiveSubagent == nil, let objective = chat.goalObjective {
                    GoalCardView(objective: objective, phase: chat.goalPhase,
                                 roundsStarted: chat.goalRoundsStarted, maxRounds: chat.goalMaxRounds,
                                 sending: chat.sending,
                                 onPrimary: { runPrimaryGoalAction(objective) },
                                 onEdit: {
                                     goalDraft = objective
                                     editingGoal = true
                                 },
                                 onEnd: { confirmingGoalClear = true })
                }
                queueStrip
                if let activeSubagent = effectiveSubagent, activeSubagent.isReadOnly {
                    HStack(spacing: 8) {
                        Image(systemName: "eye")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(activeSubagent.readOnlyNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if chat.running {
                            Button("停止") {
                                Task { await chat.cancel(computer: computer, sessionId: sessionId, subagent: activeSubagent) }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .disabled(chat.cancelling || !chat.connected)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .mobileGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .accessibilityIdentifier("subagentReadOnlyBanner")
                } else {
                    MobileComposerAttachmentStrip(additions: additions)
                    Group {
                        if voice.recording || voice.starting || voice.finalizing {
                            recordingBar
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            composerCard
                                .transition(.opacity)
                        }
                    }
                    .animation(.snappy(duration: 0.22), value: voice.recording || voice.starting || voice.finalizing)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var modelPicker: some View {
            NavigationStack {
                List {
                    #if DEBUG
                    if chat.testModelPending {
                        Button("完成测试模型切换") { chat.completeTestModelSelection() }
                    }
                    #endif
                    if chat.settingsLoading && chat.models.isEmpty {
                        ProgressView().accessibilityLabel("正在读取模型")
                    } else if chat.models.isEmpty {
                        Text("暂无可选模型").foregroundStyle(.secondary)
                        Button("重试读取模型") { Task { await chat.loadSettings(computer: computer) } }
                    }
                    if let error = chat.modelSelectionError { Text(error).foregroundStyle(.orange) }
                    if chat.running { Text("选择将用于后续请求，当前请求继续使用原模型").font(.caption).foregroundStyle(.secondary) }
                    ForEach(Array(Set(chat.models.map(\.provider))).sorted(), id: \.self) { provider in
                        Section {
                            ForEach(chat.models.filter { $0.provider == provider }) { model in
                                Button {
                                    chooseModel(model, dismissPicker: true)
                                } label: { modelSelectionRow(model) }
                                .disabled(chat.selectingModelID != nil || !chat.connected)
                                .accessibilityLabel(mobileModelDisplayName(model.name, modelID: model.model, provider: model.provider))
                                .accessibilityValue(chat.selectingModelID == model.id ? "正在切换" : chat.selectedModel == model.id ? "当前模型" : "")
                                .accessibilityHint("\(model.provider)/\(model.model)")
                            }
                        } header: {
                            HStack {
                                Text(provider == "deepseek-account" ? "账号模型" : "API 模型 · \(provider)")
                                Spacer(minLength: 8)
                                Text(chat.balance(for: provider)
                                     ?? (chat.balancesLoading || chat.settingsLoading
                                         ? "余额加载中…" : "余额暂不可用"))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .textCase(nil)
                            }
                        }
                    }
                }
                .navigationTitle("选择模型")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingModels = false }
                    }
                }
            }
            .presentationDetents([.medium, .large], selection: $modelPickerDetent)
            .presentationDragIndicator(.visible)
            .confirmationDialog("选择思考深度", isPresented: effortDialog, titleVisibility: .visible) {
                effortOptions()
                Button("取消", role: .cancel) { effortTarget = nil }
            } message: { Text(effortDialogMessage) }
    }

    #if DEBUG
    private var toolOutputFixtureAction: (() -> Void)? {
        guard ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-tool-output") else { return nil }
        return { chat.appendTestToolOutput() }
    }
    #endif

    private func modelSelectionRow(_ model: MobileModel) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(mobileModelDisplayName(model.name, modelID: model.model, provider: model.provider))
                    .foregroundStyle(.primary)
                Text(model.model).font(.caption).foregroundStyle(.secondary)
                if let detail = model.detail, !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let effort = effortLabel(for: model) {
                Text(effort).font(.caption).foregroundStyle(.secondary)
            }
            if chat.selectingModelID == model.id {
                ProgressView().accessibilityLabel("正在切换模型")
            } else if chat.selectedModel == model.id {
                Image(systemName: "checkmark").accessibilityLabel("当前模型")
            }
        }
        .frame(minHeight: 44)
    }

    /// The reasoning level shown beside one model row.
    /// - Parameter model: route listed in the picker.
    /// - Returns: the Host's label for the level this row would apply, or nil without levels.
    private func effortLabel(for model: MobileModel) -> String? {
        guard !model.efforts.isEmpty else { return nil }
        let effort = chat.selectedModel == model.id
            ? (chat.selectedEffort ?? model.defaultEffort) : model.defaultEffort
        return MobileModelCatalog.effortName(effort, in: model)
    }

    /// Applies a model choice, asking for a reasoning level when the route offers several.
    /// - Parameters:
    ///   - model: route the user tapped.
    ///   - dismissPicker: whether a confirmed choice closes the model sheet.
    private func chooseModel(_ model: MobileModel, dismissPicker: Bool) {
        guard !model.efforts.isEmpty else {
            Task {
                if await chat.selectModel(model, effort: nil, computer: computer, sessionId: sessionId,
                                          subagent: effectiveSubagent),
                   dismissPicker { showingModels = false }
            }
            return
        }
        effortDismissPicker = dismissPicker
        effortTarget = model
    }

    /// Applies the reasoning level the user chose for the pending model route.
    /// - Parameter effort: level the Host declared for that route.
    private func chooseEffort(_ effort: MobileModelReasoning) {
        guard let model = effortTarget else { return }
        let dismissPicker = effortDismissPicker
        effortTarget = nil
        Task {
            if await chat.selectModel(model, effort: effort.id, computer: computer, sessionId: sessionId,
                                      subagent: effectiveSubagent),
               dismissPicker { showingModels = false }
        }
    }

    /// Lists the reasoning levels of the pending route.
    private func effortOptions() -> some View {
        ForEach(effortTarget?.efforts ?? []) { effort in
            Button(effort.name) { chooseEffort(effort) }
        }
    }

    /// Drives the reasoning-level dialog from the row the user tapped.
    private var effortDialog: Binding<Bool> {
        Binding(get: { effortTarget != nil }, set: { if !$0 { effortTarget = nil } })
    }

    /// Explains what the pending route's reasoning levels change.
    private var effortDialogMessage: String {
        guard let model = effortTarget else { return "" }
        return "\(mobileModelDisplayName(model.name, modelID: model.model, provider: model.provider))：档位越高，思考越深、用时越长"
    }

    private func recomputeSearchMatches() {
        let entries = chat.displayLines.map { line -> MobileTranscriptSearch.Entry in
            var parts: [String] = []
            if !line.text.isEmpty { parts.append(line.text) }
            if let reasoning = line.reasoning, !reasoning.isEmpty { parts.append(reasoning) }
            for activity in line.activities {
                parts.append(activity.detail)
                if let output = activity.output, !output.isEmpty { parts.append(output) }
            }
            return MobileTranscriptSearch.Entry(id: line.presentationID, text: parts.joined(separator: "\n"))
        }
        cachedSearchMatches = MobileTranscriptSearch.matchIDs(in: entries, query: searchQuery)
        if cachedSearchMatches.isEmpty {
            searchMatchIndex = 0
        } else if searchMatchIndex >= cachedSearchMatches.count {
            searchMatchIndex = cachedSearchMatches.count - 1
        }
    }

    private var activeSearchMatchID: String? {
        guard showingSearch, !cachedSearchMatches.isEmpty else { return nil }
        let safe = min(max(0, searchMatchIndex), cachedSearchMatches.count - 1)
        return cachedSearchMatches[safe]
    }

    private func chatSearchBar(reader: ScrollViewProxy) -> some View {
        let matches = cachedSearchMatches
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("搜索对话内容", text: $searchQuery)
                    .font(.subheadline)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .onSubmit {
                        if let target = activeSearchMatchID {
                            followingLatest = false
                            withAnimation { reader.scrollTo(target, anchor: .center) }
                        }
                    }
                    .onChange(of: searchQuery) { _ in
                        searchMatchIndex = 0
                        recomputeSearchMatches()
                        if let first = cachedSearchMatches.first {
                            followingLatest = false
                            withAnimation { reader.scrollTo(first, anchor: .center) }
                        }
                    }
                if !searchQuery.isEmpty {
                    Text(MobileTranscriptSearch.counterText(index: searchMatchIndex, count: matches.count))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(matches.isEmpty ? .orange : .secondary)
                        .fixedSize()
                    Button {
                        searchQuery = ""
                        searchMatchIndex = 0
                        cachedSearchMatches = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索词")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, searchQuery.isEmpty ? 12 : 2)
            .frame(minHeight: 44)
            .mobileGlass(in: Capsule())
            if !trimmed.isEmpty && matches.count > 1 {
                HStack(spacing: 0) {
                    Button {
                        searchMatchIndex = MobileTranscriptSearch.steppedIndex(
                            current: searchMatchIndex, delta: -1, count: matches.count)
                        followingLatest = false
                        MobileHaptics.selection()
                        withAnimation { reader.scrollTo(matches[searchMatchIndex], anchor: .center) }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.semibold))
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("上一条匹配")
                    Button {
                        searchMatchIndex = MobileTranscriptSearch.steppedIndex(
                            current: searchMatchIndex, delta: 1, count: matches.count)
                        followingLatest = false
                        MobileHaptics.selection()
                        withAnimation { reader.scrollTo(matches[searchMatchIndex], anchor: .center) }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("下一条匹配")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .mobileGlass(in: Capsule(), interactive: true)
            }
            Button("完成") {
                withAnimation(.snappy(duration: 0.2)) {
                    showingSearch = false
                    searchQuery = ""
                    searchMatchIndex = 0
                    cachedSearchMatches = []
                }
                searchFocused = false
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 44)
        }
    }

    private var chatLoadingSkeleton: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Spacer(minLength: 90)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                    .frame(width: 170, height: 42)
                    .mobileSkeletonShimmer(true)
            }
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .secondarySystemFill)).frame(height: 14)
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .secondarySystemFill)).frame(height: 14)
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .secondarySystemFill)).frame(width: 220, height: 14)
            }
            .mobileSkeletonShimmer(true)
            HStack {
                Spacer(minLength: 110)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                    .frame(width: 140, height: 38)
                    .mobileSkeletonShimmer(true)
            }
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .secondarySystemFill)).frame(height: 14)
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .secondarySystemFill)).frame(width: 260, height: 14)
            }
            .mobileSkeletonShimmer(true)
        }
        .padding(.top, 20)
        .accessibilityLabel("正在加载对话记录")
    }

    private var chatEmptyState: some View {
        VStack(spacing: 14) {
            if let error = chat.error {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重新加载") {
                    Task { await chat.retry(computer: computer, sessionId: sessionId) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("reloadEmptyTranscript")
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
                    .frame(width: 56, height: 56)
                    .background(Color.accentColor.opacity(0.10), in: Circle())
                VStack(spacing: 4) {
                    Text("开始这段对话")
                        .font(.headline)
                    Text("\(project) · \(computer.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    ForEach(["梳理当前项目的目录结构", "检查最近的代码改动", "运行测试并排查问题"], id: \.self) { prompt in
                        Button {
                            draft = prompt
                            readingComposer = false
                            composerFocused = true
                            MobileHaptics.selection()
                        } label: {
                            HStack(spacing: 8) {
                                Text(prompt)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Image(systemName: "arrow.up.left")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 42)
                            .background(Color(uiColor: .secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 6)
                Button("刷新记录") {
                    Task { await chat.retry(computer: computer, sessionId: sessionId) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minHeight: 36)
                .accessibilityIdentifier("reloadEmptyTranscript")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 280)
        .padding(.horizontal, 12)
        .padding(.top, 20)
    }

    private var compactComposer: Bool {
        readingComposer && !composerFocused && !additions.hasAttachments && additions.mode == .message
    }

    private var chatTitle: String {
        let value = chat.sessionTitle ?? title
        return chat.isFork && !value.hasPrefix("分支") ? "分支 · \(value)" : value
    }

    @ViewBuilder
    private var composerCard: some View {
        if compactComposer {
            HStack(spacing: 0) {
                addMenu
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        readingComposer = false
                    }
                    composerFocused = true
                } label: {
                    let compactPlaceholder = inlineNextPrompt ?? (effectiveSubagent != nil ? "给子智能体发消息…" : "在 \(computer.name) 上工作")
                    Text(draft.isEmpty ? compactPlaceholder : draft)
                        .font(.subheadline)
                        .foregroundStyle(draft.isEmpty ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(draft.isEmpty && inlineNextPrompt != nil ? 1.0 : 0.6)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
                .layoutPriority(1)
                .accessibilityLabel("展开输入框")
                .accessibilityIdentifier("expandChatComposer")
                compactModelBadge
                voiceButton
                primaryButton
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .mobileGlass(in: Capsule())
        } else {
            VStack(alignment: .leading, spacing: 12) {
                composerInput.padding(.horizontal, 7)
                HStack(spacing: 0) {
                    addMenu
                    if effectiveSubagent == nil {
                        permissionButton
                    }
                    HStack(spacing: 4) {
                        modelBadge
                        balanceBadge.layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    voiceButton
                    primaryButton
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 9)
            .mobileGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }

    /// All tool activities currently projected in this conversation.
    private var allActivities: [MobileChatActivity] {
        chat.lines.flatMap(\.activities)
    }

    /// Compact card above the composer while any listed child agent still runs.
    @ViewBuilder
    private var subagentStrip: some View {
        let running = chat.subagents.filter { MobileSubagentCatalog.isRunning($0, activities: allActivities) }
        if !running.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("进行中").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button { showingSubagents = true } label: {
                        Text("\(chat.subagents.count) 个智能体").font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(running.prefix(3)) { entry in
                    Button {
                        MobileHaptics.selection()
                        if let target = MobileSubagentContext.from(entry: entry, parentSessionId: sessionId) {
                            readAloud.stop()
                            subagentTarget = target
                        } else {
                            showingSubagents = true
                        }
                    } label: {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text(entry.displayName).font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(entry.mode == "continuable" ? "可续接" : "运行中").font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .mobileGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    /// Action bar for recovering an eligible failed generation without adding a noisy user message.
    private var continuationBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 1) {
                Text("上轮生成中断").font(.caption.weight(.medium))
                Text("可从中断处直接继续生成").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                Task { await chat.continueGeneration(computer: computer, sessionId: sessionId) }
            } label: {
                if chat.continuing {
                    ProgressView().controlSize(.mini).frame(minWidth: 64, minHeight: 34)
                } else {
                    Text("继续生成")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(chat.continuing || chat.sending || !chat.connected)
            .accessibilityIdentifier("continueGenerationButton")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Contextual grey suggestion shown inside the empty composer until accepted or typed over.
    private var inlineNextPrompt: String? {
        guard effectiveSubagent == nil,
              !chat.running,
              !voice.recording,
              !voice.finalizing,
              pendingSubmission == nil,
              !additions.hasAttachments,
              additions.mode == .message else { return nil }
        let lastUser = chat.lines.last(where: { $0.role == "user" })?.text
        return chat.nextPrompts.inlineSuggestion(excluding: lastUser)
    }

    /// Accepts the grey inline suggestion into the editable draft without auto-sending.
    private func acceptInlineSuggestion(_ suggestion: String) {
        draft = suggestion
        readingComposer = false
        composerFocused = true
        MobileHaptics.selection()
    }

    private var composerInput: some View {
        let suggestion = draft.isEmpty ? inlineNextPrompt : nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 4) {
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        if let suggestion {
                            Text(suggestion)
                                .font(.subheadline)
                                .foregroundStyle(Color(uiColor: .placeholderText))
                                .lineLimit(4)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture { composerFocused = true }
                                .accessibilityHidden(true)
                        } else {
                            Text(effectiveSubagent != nil ? "给子智能体发消息…" : "在 \(computer.name) 上工作")
                                .font(.subheadline)
                                .foregroundStyle(Color(uiColor: .placeholderText))
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .allowsHitTesting(false)
                        }
                    }
                    TextField("", text: $draft, axis: .vertical)
                        .font(.subheadline)
                        .lineLimit(1...8)
                        .fixedSize(horizontal: false, vertical: true)
                        .focused($composerFocused)
                        .onTabAcceptSuggestion(suggestion != nil) {
                            if let suggestion { acceptInlineSuggestion(suggestion) }
                        }
                        .accessibilityIdentifier("chatComposerInput")
                }
                if !draft.isEmpty {
                    Button {
                        draft = ""
                        saveDraftNow()
                        MobileHaptics.selection()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空输入")
                }
            }
            if let suggestion {
                Button {
                    acceptInlineSuggestion(suggestion)
                } label: {
                    Text("点按采用")
                        .font(.caption)
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .frame(minHeight: 32, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("采用建议：\(suggestion)")
                .accessibilityHint("填入输入框以编辑或发送")
                .accessibilityIdentifier("nextPromptSuggestion")
            }
        }
    }

    private var modelBadge: some View {
        Button {
            composerFocused = false
            modelPickerDetent = .medium
            showingModels = true
        } label: {
            HStack(spacing: 4) {
                Text(selectedModelName)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("选择模型，当前 \(selectedModelName)")
    }

    /// Keeps the model and balance visible and tappable when the composer collapses to one row.
    private var compactModelBadge: some View {
        Button {
            composerFocused = false
            modelPickerDetent = .medium
            showingModels = true
        } label: {
            VStack(alignment: .trailing, spacing: 1) {
                Text(selectedModelName)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(chat.balance ?? "暂不可用")
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: 104, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("模型 \(selectedModelName)，余额 \(chat.balance ?? "暂不可用")")
        .accessibilityHint("点按切换模型")
        .accessibilityIdentifier("compactModelBadge")
    }

    private var selectedModelName: String {
        guard let selectedModel = chat.selectedModel else { return "选择模型" }
        let model = chat.models.first { $0.id == selectedModel }
        let modelID = model?.model ?? selectedModel.split(separator: "/").last.map(String.init) ?? selectedModel
        let provider = model?.provider ?? selectedModel.split(separator: "/").first.map(String.init) ?? ""
        let name = mobileModelDisplayName(model?.name ?? modelID, modelID: modelID, provider: provider)
        guard let effort = MobileModelCatalog.effortName(chat.selectedEffort, in: model) else { return name }
        return "\(name) · \(effort)"
    }

    @ViewBuilder private var balanceBadge: some View {
        if chat.selectedModel != nil {
            Text(chat.balance ?? "暂不可用")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier("availableBalance")
        }
    }

    /// Runs the goal phase's primary action.
    /// - Parameter objective: current goal objective, reused when restarting a completed goal.
    private func runPrimaryGoalAction(_ objective: String) {
        switch chat.goalPhase {
        case "active": runGoalCommand("/goal pause")
        case "complete": runGoalCommand("/goal \(objective)")
        default: runGoalCommand("/goal resume")
        }
    }

    /// Runs one goal command, refusing to queue it on top of another composer action.
    /// - Parameter line: slash command sent to the Host.
    private func runGoalCommand(_ line: String) {
        guard !chat.sending else {
            chat.error = "正在执行其他操作，请稍候再试"
            return
        }
        Task { await chat.composerCommand(line, computer: computer, sessionId: sessionId) }
    }

    private var permissionButton: some View {
        Menu {
            Picker("访问权限", selection: Binding(
                get: { chat.selectedPermission ?? "" },
                set: { id in
                    if let permission = chat.permissions.first(where: { $0.id == id }),
                       chat.selectedPermission != id {
                        if permission.id == "danger-full-access" {
                            pendingComposerPermission = permission
                        } else {
                            MobileHaptics.selection()
                            Task { await chat.selectPermission(permission, computer: computer, sessionId: sessionId) }
                        }
                    }
                }
            )) {
                if chat.permissions.isEmpty {
                    Text("暂无权限选项")
                } else {
                    ForEach(chat.permissions) { permission in
                        Label(permission.name, systemImage: permissionSymbol(permission.id))
                            .tag(permission.id)
                    }
                }
            }
            Divider()
            Text("作用范围：当前会话；选项来自电脑端权限目录")
        } label: {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 17))
                .foregroundStyle(permissionTint(chat.selectedPermission))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .tint(Color(uiColor: .secondaryLabel))
        .accessibilityLabel("访问权限，当前 \(chat.permissions.first { $0.id == chat.selectedPermission }?.name ?? "未知")")
    }

    private func permissionTint(_ id: String?) -> Color {
        switch id {
        case "danger-full-access": return .orange
        case "read-only": return .green
        case "auto": return .indigo
        case "workspace-write": return .accentColor
        default: return .secondary
        }
    }

    private func permissionSymbol(_ id: String) -> String {
        switch id {
        case "read-only": "eye"
        case "workspace-write": "pencil.line"
        case "danger-full-access": "exclamationmark.shield"
        default: "lock.shield"
        }
    }

    private var addMenu: some View {
        MobileComposerAddButton(additions: additions) { composerFocused = false }
            .disabled(chat.sending || additions.importing)
    }

    /// Toggles dictation, keeping any typed text ahead of the transcript.
    private func toggleVoice() {
        if voice.starting {
            voice.cancel()
            return
        }
        if voice.recording {
            Task { draft = mergedVoiceDraft(await voice.stop()) }
            return
        }
        readAloud.stop()
        voiceBaseDraft = draft
        composerFocused = false
        let preference = MobilePreferences.voiceEngine(from: voiceEngineRaw)
        Task {
            await voice.start(computer: computer, enginePreference: preference, cachedCatalog: chat.speechCatalog)
        }
    }

    private var voiceButton: some View {
        MobileVoiceButton(voice: voice, action: toggleVoice)
            .disabled(chat.sending || voice.recording || voice.finalizing)
    }

    private var recordingBar: some View {
        MobileRecordingBar(
            voice: voice,
            canSend: chat.connected && !chat.sending,
            onCancel: {
                voice.cancel()
                draft = voiceBaseDraft
            },
            onStop: {
                Task { draft = mergedVoiceDraft(await voice.stop()) }
            },
            onSend: {
                Task {
                    draft = mergedVoiceDraft(await voice.stop())
                    primaryButtonSend()
                }
            })
    }

    /// Keeps typed text ahead of the final dictation transcript.
    private func mergedVoiceDraft(_ transcript: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return voiceBaseDraft }
        return voiceBaseDraft.isEmpty ? trimmed : voiceBaseDraft + "\n" + trimmed
    }

    private var primaryButton: some View {
        let hasContent = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || additions.hasAttachments
        let stopping = chat.running && !hasContent
        let busy = chat.sending || chat.cancelling
        let enabled = hasContent
            && pendingSubmission == nil && sendTask == nil && !chat.sending && !chat.loading && chat.connected && !additions.importing
            && (additions.mode != .goal || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let stopActive = stopping && chat.connected
        let delivery = MobilePreferences.delivery(from: followUpDelivery)
        let runningFollowUp = (chat.queueRunning || chat.running) && hasContent && !stopping
        let backgroundColor: Color = {
            if busy { return Color.accentColor }
            if stopping { return stopActive ? Color.red.opacity(0.90) : Color(uiColor: .tertiaryLabel) }
            return enabled ? Color.accentColor : Color(uiColor: .tertiaryLabel)
        }()
        return HStack(spacing: 4) {
            if runningFollowUp && !compactComposer {
                Text(delivery == .steer ? "插话" : "排队")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(delivery == .steer ? Color.orange : Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background((delivery == .steer ? Color.orange : Color.accentColor).opacity(0.12), in: Capsule())
            }
            Button {
                if stopping {
                    MobileHaptics.impact(.medium)
                    Task { await chat.cancel(computer: computer, sessionId: sessionId, subagent: effectiveSubagent) }
                    return
                }
                primaryButtonSend()
            } label: {
                Group {
                    if busy {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: stopping ? "stop.fill" : "arrow.up")
                            .font(.system(size: stopping ? 13 : 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 34, height: 34)
                .background(backgroundColor, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .disabled(busy || (stopping ? !chat.connected : !enabled))
            .accessibilityLabel(chat.cancelling ? "正在停止" : chat.sending ? "正在发送" : stopping ? "停止运行" : "发送")
            .contextMenu {
                if chat.running && !stopping {
                    Button("停止当前任务", role: .destructive) {
                        MobileHaptics.impact(.medium)
                        Task { await chat.cancel(computer: computer, sessionId: sessionId, subagent: effectiveSubagent) }
                    }
                    .disabled(busy || !chat.connected)
                }
            }
        }
    }

    /// Submits the current composer contents when no earlier delivery needs confirmation.
    private func primaryButtonSend() {
        guard pendingSubmission == nil else { return }
        let delivery = MobilePreferences.delivery(from: followUpDelivery)
        let steer = MobilePreferences.shouldSteer(running: chat.queueRunning || chat.running, delivery: delivery)
        let submission = MobilePendingSubmission(text: draft, mode: additions.mode,
                                                 attachments: additions.attachments, delivery: steer ? .steer : .queue)
        guard !submission.trimmedText.isEmpty || !submission.attachments.isEmpty else { return }
        send(submission)
    }

    private func send(_ submission: MobilePendingSubmission) {
        guard sendTask == nil, chat.connected,
              submission.canReplay(isSubagent: effectiveSubagent != nil) else { return }
        scrollRequestCount += 1
        sendTask = Task {
            defer { sendTask = nil }
            var dispatched = submission
            dispatched.awaitingReceipt = true
            let outcome = await chat.send(submission, computer: computer, sessionId: sessionId,
                                          subagent: effectiveSubagent) {
                try Task.checkCancellation()
                guard updatePending(dispatched) else { throw MobileComposerFailure.draftStorage }
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .accepted:
                var remaining = currentDraft
                remaining.acknowledge(submission)
                guard writeDraft(remaining) else { return }
                draft = remaining.text
                additions.removeDelivered(Set(submission.attachments.map(\.id)))
                additions.mode = remaining.mode
                pendingSubmission = nil
            case .rejected:
                updatePending(nil)
            case .notSent, .unconfirmed:
                break
            }
        }
    }

    @ViewBuilder
    private var draftDeliveryFeedback: some View {
        if let draftStorageError {
            Text(draftStorageError).font(.caption).foregroundStyle(.orange)
        }
        if let pendingSubmission, sendTask == nil {
            MobilePendingSubmissionNotice(
                submission: pendingSubmission,
                canReplay: pendingSubmission.canReplay(isSubagent: effectiveSubagent != nil),
                connected: chat.connected,
                onRetry: { send(pendingSubmission) },
                onForget: { updatePending(nil) })
        }
    }

    private var draftKey: String {
        MobileDraftStore.sessionKey(computerID: computer.id, sessionID: sessionId)
    }

    private var currentDraft: MobileDraft {
        MobileDraft(text: draft, mode: additions.mode, attachments: additions.attachments, pending: pendingSubmission)
    }

    private func restoreDraft() {
        guard !draftLoaded else { return }
        do {
            let stored = try MobileDraftStore.load(key: draftKey)
            draftLoaded = true
            guard let stored else { return }
            pendingSubmission = stored.pending
            guard draft.isEmpty, additions.mode == .message else { return }
            draft = stored.text
            additions.restoreAttachments(stored.attachments ?? [])
            additions.mode = stored.mode
        } catch {
            draftStorageError = "无法读取本机草稿，请重新打开对话后重试"
        }
    }

    private func scheduleDraftSave() {
        draftSaveTask?.cancel()
        draftSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            saveDraftNow()
        }
    }

    private func saveDraftNow() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        writeDraft(currentDraft)
    }

    @discardableResult
    private func updatePending(_ submission: MobilePendingSubmission?) -> Bool {
        var value = currentDraft
        value.pending = submission
        guard writeDraft(value) else { return false }
        pendingSubmission = submission
        return true
    }

    @discardableResult
    private func writeDraft(_ value: MobileDraft) -> Bool {
        guard draftLoaded else { return false }
        do {
            try MobileDraftStore.save(value, key: draftKey)
            draftStorageError = nil
            return true
        } catch {
            draftStorageError = "无法保存本机草稿，请保留输入并重试"
            return false
        }
    }

    /// Mirrors the running turn into the Dynamic Island and the Lock Screen.
    private func updateLiveActivity() {
        guard #available(iOS 16.1, *) else { return }
        guard chat.running else {
            MobileLiveActivity.leaveChat(sessionId: sessionId, stillRunning: false)
            return
        }
        let detail = chat.liveActivityDetail
        MobileLiveActivity.show(computerName: computer.name,
                                sessionId: sessionId,
                                sessionTitle: chat.sessionTitle ?? title,
                                project: project,
                                startedAt: chat.runningStartedAt ?? Date(),
                                detail: detail.isEmpty ? "正在思考…" : detail)
    }

    private func inspectProcess() {
        followingLatest = false
        composerFocused = false
    }

    /// The waiting prompts and their per-row actions.
    private var queueStrip: some View {
        MobileQueueStrip(items: chat.queuedItems, running: chat.queueRunning || chat.running,
                         busyItemID: chat.queueBusyItemID, error: chat.queueError,
                         onEdit: { item in
                             queueDraft = item.text
                             editingQueueItem = item
                         },
                         onRemove: { item in removingQueueItem = item },
                         onSteer: { item in
                             Task {
                                 await chat.updateQueue(item, action: .steer, computer: computer,
                                                        sessionId: sessionId)
                             }
                         })
    }

    /// Bridges the chat's thumbnail cache into the attachment summary view.
    private var attachmentPreview: MobileAttachmentPreviewSource {
        MobileAttachmentPreviewSource(
            image: { chat.attachmentImage($0) },
            failed: { chat.attachmentFailed($0) },
            load: { await chat.loadAttachmentImage($0) },
            retry: { chat.retryAttachment($0) },
            error: { chat.attachmentError($0) },
            open: { reference in
                viewerTarget = MobileImageViewerTarget(references: [reference], initialIndex: 0)
            },
            openGallery: { references, index in
                viewerTarget = MobileImageViewerTarget(references: references, initialIndex: index)
            })
    }

    /// Keeps the growing live reply in view instead of scrolling past it to the tool row below.
    /// - Parameter reader: transcript scroll proxy.
    private func scrollToNewest(reader: ScrollViewProxy) {
        guard followingLatest else { return }
        let now = Date()
        guard now.timeIntervalSince(scrollState.lastAutoScrollAt) > 0.2 else { return }
        scrollState.lastAutoScrollAt = now
        reader.scrollTo(bottomAnchor, anchor: .bottom)
    }

    private func chatRow(_ line: ChatLine) -> some View {
        let isSearchHighlight = activeSearchMatchID == line.presentationID
        return HStack(alignment: .top) {
            if line.role == "user" { Spacer(minLength: 48) }
            if line.role == "process" {
                ProcessDisclosureView(
                    summary: MobileProcessLabel.countedTitle(activities: line.activities,
                                                             hasReasoning: !(line.reasoning ?? "").isEmpty,
                                                             running: line.live),
                    symbol: line.live && line.activities.isEmpty
                        ? "sparkle"
                        : MobileProcessLabel.symbol(activities: line.activities),
                    running: line.live
                        || line.activities.contains(where: { !$0.finished })
                        || (chat.running && chat.displayLines.last(where: { $0.role == "process" })?.presentationID == line.presentationID),
                    reasoning: line.reasoning ?? "",
                    activities: line.activities,
                    toolOutputs: chat.toolOutputs,
                    attachmentPreview: attachmentPreview,
                    onInspect: inspectProcess,
                    initialExpanded: line.turn.flatMap { turn in
                        line.step.map { chat.processExpanded(turn: turn, step: $0) }
                    } ?? false,
                    onExpandedChange: { value in
                        guard let turn = line.turn, let step = line.step else { return }
                        chat.setProcessExpanded(turn: turn, step: step, expanded: value)
                    })
            } else if line.role == "activity" {
                ActivityGroupView(activities: line.activities, toolOutputs: chat.toolOutputs,
                                  attachmentPreview: attachmentPreview, onInspect: inspectProcess)
            } else if line.role == "turn" {
                TurnProcessView(startedAt: line.startedAt, endedAt: line.endedAt, endReason: line.endReason,
                                lastActivityAt: line.lastActivityAt,
                                awaitingDecision: interactions.isAwaitingDecision(sessionId: sessionId),
                                turn: line.turn,
                                processExpanded: false,
                                onProcessExpandedChange: { _ in },
                                activities: line.activities, reasoning: nil,
                                liveReasoning: chat.lines.last(where: { $0.role == "turn" })?.id == line.id
                                    ? chat.liveReasoning : "", toolOutputs: chat.toolOutputs,
                                attachmentPreview: attachmentPreview, onInspect: inspectProcess,
                                showsDisclosure: false)
            } else if line.role == "assistant" {
                VStack(alignment: .leading, spacing: 4) {
                    if !line.attachments.isEmpty {
                        MobileMessageAttachmentSummary(attachments: line.attachments, preview: attachmentPreview)
                    }
                    if !line.text.isEmpty {
                        AssistantMessageView(text: line.text, reasoning: line.reasoning, showCopy: false,
                            expandedCodeBlocks: { block in
                                guard !line.live else { return false }
                                return chat.codeBlockExpanded(lineID: line.presentationID, block: block)
                            },
                            onCodeExpansionChange: { block, expanded in
                                guard !line.live else { return }
                                chat.setCodeBlockExpanded(lineID: line.presentationID, block: block, expanded: expanded)
                            })
                    }
                    if line.live {
                        if MobileStreamPreview.isTruncated(chat.liveText) {
                            Text("预览仅显示最新 \(MobileStreamPreview.maxCharacters) 个字符，完成后显示完整回复")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(chat.reconnecting ? "正在恢复回复" : "正在回复").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("assistantReplyStreaming")
                    } else {
                        if line.interrupted { Text("已停止 · 保留已收到的回复").font(.caption).foregroundStyle(.secondary) }
                        if isLastAssistantInTurn(line.id), replyTurn(line)?.endedAt != nil || replyTurn(line) == nil {
                            replyFooter(line)
                        }
                    }
                }
            } else {
                VStack(alignment: .trailing, spacing: 8) {
                    if !line.attachments.isEmpty {
                        MobileMessageAttachmentSummary(attachments: line.attachments, preview: attachmentPreview)
                    }
                    if !line.text.isEmpty {
                        Text(line.text)
                            .font(.system(size: userBubbleSize, weight: .regular))
                            .lineSpacing(4)
                            .foregroundStyle(colorScheme == .dark ? .white : Color(red: 0.05, green: 0.34, blue: 0.66))
                            .textSelection(.enabled)
                            .padding(.horizontal, 15).padding(.vertical, 11)
                            .background(colorScheme == .dark ? Color(red: 0.04, green: 0.30, blue: 0.58)
                                        : Color(red: 0.89, green: 0.95, blue: 1.0),
                                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
                .contextMenu {
                    if !line.text.isEmpty {
                        Button {
                            UIPasteboard.general.string = line.text
                            MobileHaptics.impact(.light)
                            toastMessage = "已复制消息"
                        } label: {
                            Label("复制这条消息", systemImage: "doc.on.doc")
                        }
                        Button {
                            draft = draft.isEmpty ? line.text : draft + "\n" + line.text
                            readingComposer = false
                            composerFocused = true
                            MobileHaptics.selection()
                        } label: {
                            Label("填入输入框", systemImage: "arrow.uturn.left")
                        }
                    }
                }
                .accessibilityAction(named: "复制这条消息") {
                    if !line.text.isEmpty {
                        UIPasteboard.general.string = line.text
                        MobileHaptics.impact(.light)
                    }
                }
                .accessibilityAction(named: "填入输入框") {
                    if !line.text.isEmpty {
                        draft = draft.isEmpty ? line.text : draft + "\n" + line.text
                        readingComposer = false
                        composerFocused = true
                    }
                }
            }
        }
        .padding(.top, line.role == "user" ? 8 : 0)
        .background {
            if isSearchHighlight {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(0.09))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.45), lineWidth: 1.5)
                    )
                    .padding(-5)
            }
        }
    }

    /// Scrolls to the stored reading row once its transcript has loaded.
    /// - Parameter reader: transcript proxy that owns the row identities.
    private func restoreReadingPositionIfNeeded(reader: ScrollViewProxy) {
        guard !restoredReadingPosition, !chat.loading else { return }
        restoredReadingPosition = true
        guard let anchor = savedAnchorID else { return }
        guard chat.displayLines.contains(where: { $0.presentationID == anchor }) else {
            // The row disappeared with a branch or a rewritten transcript; follow the latest reply.
            savedAnchorID = nil
            MobileReadingPosition.clear(computerID: computer.id, sessionID: sessionId)
            return
        }
        followingLatest = false
        // Let the lazy stack lay the restored rows out before targeting one of them.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            reader.scrollTo(anchor, anchor: .top)
        }
    }

    private func replyTurn(_ line: ChatLine) -> ChatLine? {
        if let turn = line.turn { return chat.lines.last(where: { $0.role == "turn" && $0.turn == turn }) }
        guard let index = chat.lines.firstIndex(where: { $0.id == line.id }) else { return nil }
        return chat.lines.prefix(index).last(where: { $0.role == "turn" })
    }

    private func replyFooter(_ line: ChatLine) -> some View {
        let cut = replyTurn(line)?.endSequence ?? line.mergedEventIds.max() ?? line.id
        let issueID = chat.feedbackIssueMessageID ?? chat.lines.last(where: { $0.role == "assistant" })?.messageID
        let delivered = MobileDeliverables.merged(deliverables: replyTurn(line)?.deliverables ?? [], text: line.text)
        return VStack(alignment: .leading, spacing: 8) {
            MobileReplyActionsView(text: line.text, timestamp: line.timestamp,
                rating: line.messageID.flatMap { chat.feedbackItems[$0]?.rating },
                feedbackEnabled: chat.feedbackLoaded && chat.feedbackPending == nil && line.messageID != nil,
                feedbackBusy: chat.feedbackPending == line.messageID && line.messageID != nil,
                pendingRating: chat.feedbackPendingRating,
                feedbackError: line.messageID != nil && issueID == line.messageID ? chat.feedbackError : nil,
                forkEnabled: effectiveSubagent == nil && line.messageID != nil && chat.forkPending == nil && !chat.forkUnknown.contains(cut),
                forkBusy: chat.forkPending == cut,
                rate: { rating in
                    if let id = line.messageID { Task { await chat.rateReply(id, rating: rating, computer: computer) } }
                }, fork: {
                    Task {
                        if let id = await chat.forkReply(at: cut, computer: computer) {
                            readAloud.stop()
                            forkTarget = MobileForkTarget(id: id)
                        }
                    }
                }, retryFeedback: { Task { await chat.loadFeedback(computer: computer) } },
                readAloudAvailable: readAloud.status.isReady && line.messageID != nil && !line.text.isEmpty,
                readAloudPhase: line.messageID.map { readAloud.phase(forMessageId: $0, sessionId: sessionId) } ?? .idle,
                toggleReadAloud: {
                    if let id = line.messageID {
                        readAloud.toggle(sessionId: sessionId, messageId: id, computer: computer)
                    }
                })
            if !delivered.isEmpty {
                MobileDeliverablesView(files: delivered,
                                       loadFile: { try await chat.loadWorkspaceFile(path: $0) })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            let showSubagentsHere = !chat.subagents.isEmpty && isLatestCompletedAssistant(line.id)
            if let sequence = replyTurn(line)?.changesSequence {
                HStack(spacing: 8) {
                    MobileChangesView(sequence: sequence,
                        deliverables: replyTurn(line)?.deliverables ?? [],
                        loadSummary: { try await chat.changesSummary($0, computer: computer) },
                        loadDiff: { try await chat.fileDiff($0, index: $1, computer: computer) },
                        loadFile: { try await chat.loadWorkspaceFile(path: $0) },
                        fillWidth: true)
                        .frame(maxWidth: showSubagentsHere ? .infinity : 220, minHeight: 38)
                    if showSubagentsHere {
                        subagentChip.frame(maxWidth: .infinity, minHeight: 38)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if showSubagentsHere {
                subagentChip
                    .frame(maxWidth: 180, minHeight: 38)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let turn = replyTurn(line), let endedAt = turn.endedAt, let startedAt = turn.startedAt {
                let seconds = max(0, Int((endedAt - startedAt) / 1000))
                let outcome = mobileTurnStatus(turn.endReason)
                let symbol: String = {
                    switch turn.endReason {
                    case "aborted": return "stop.circle"
                    case "error", "interrupted", "max-tokens": return "exclamationmark.circle"
                    case "blocked": return "pause.circle"
                    default: return "checkmark.circle"
                    }
                }()
                let tint: Color = (turn.endReason == "error" || turn.endReason == "max-tokens") ? .orange : .secondary
                HStack(spacing: 6) {
                    Image(systemName: symbol).font(.caption2)
                    Text("\(outcome ?? "回合结束") · 用时 \(MobileDuration.text(seconds))").font(.caption2.monospacedDigit())
                }
                .foregroundStyle(outcome == nil ? AnyShapeStyle(HierarchicalShapeStyle.tertiary) : AnyShapeStyle(tint))
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("turnTail")
            }
        }
    }

    private func isLatestCompletedAssistant(_ id: Int) -> Bool {
        chat.lines.last(where: { $0.role == "assistant" && !$0.live })?.id == id
    }

    /// Glass capsule beside the file-change chip.
    private var subagentChip: some View {
        Button {
            MobileHaptics.selection()
            showingSubagents = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "person.2")
                Text("\(chat.subagents.count) 个智能体")
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 9))
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(MobilePressedButtonStyle())
        .mobileGlass(in: Capsule(), interactive: true)
        .accessibilityIdentifier("subagentChip")
    }

    private func isLastAssistantInTurn(_ id: Int) -> Bool {
        guard let index = chat.lines.firstIndex(where: { $0.id == id }) else { return true }
        for later in chat.lines.dropFirst(index + 1) {
            if later.role == "user" || later.role == "turn" { break }
            if later.role == "assistant" { return false }
        }
        return true
    }
}

/// DSH-compatible summary for a range of tool activity.
private func mobileActivitySummary(_ activities: [MobileChatActivity]) -> String {
    MobileProcessLabel.countedTitle(activities: activities, hasReasoning: false)
}

private struct ActivityGroupView: View {
    let activities: [MobileChatActivity]
    let toolOutputs: [String: MobileToolOutput]
    var attachmentPreview = MobileAttachmentPreviewSource()

    private var title: String {
        mobileActivitySummary(activities)
    }

    let onInspect: () -> Void

    var body: some View {
        ProcessDisclosureView(summary: title, symbol: MobileProcessLabel.symbol(activities: activities),
                              running: activities.contains(where: { !$0.finished }),
                              reasoning: "", activities: activities,
                              toolOutputs: toolOutputs, attachmentPreview: attachmentPreview,
                              onInspect: onInspect)
    }
}

private struct TurnProcessView: View {
    let startedAt: TimeInterval?
    let endedAt: TimeInterval?
    let endReason: String?
    let lastActivityAt: TimeInterval?
    /// Whether the Host is waiting on an approval or answer from this person.
    let awaitingDecision: Bool
    let turn: Int?
    let processExpanded: Bool
    let onProcessExpandedChange: (Bool) -> Void
    let activities: [MobileChatActivity]
    let reasoning: String?
    let liveReasoning: String
    let toolOutputs: [String: MobileToolOutput]
    var attachmentPreview = MobileAttachmentPreviewSource()
    let onInspect: () -> Void
    /// Whether the row also owns the step process disclosure.
    var showsDisclosure = true

    private var processSummary: String {
        let count = activities.count
        let failed = activities.filter(\.failed).count
        let summary = MobileProcessLabel.countedTitle(
            activities: activities,
            hasReasoning: !(reasoning ?? "").isEmpty || !liveReasoning.isEmpty)
        if count == 0 { return summary }
        return failed == 0 ? summary : "\(summary)，\(failed) 项失败"
    }

    /// The newest tool work; internal reasoning never leaks into the status line.
    private var liveLine: String? {
        guard endedAt == nil else { return nil }
        guard let activity = activities.last(where: { !$0.finished }) ?? activities.last else { return nil }
        return activity.liveLine
    }

    private func title(now: Date) -> String {
        let outcome = endedAt == nil ? nil : mobileTurnStatus(endReason)
        guard let startedAt, startedAt > 0 else {
            if endedAt == nil {
                return awaitingDecision ? "等待你的确认" : "运行中"
            }
            return outcome ?? "已结束"
        }
        let end = endedAt ?? now.timeIntervalSince1970 * 1000
        let duration = MobileDuration.text(max(0, Int((end - startedAt) / 1000)))
        if endedAt == nil {
            return awaitingDecision ? "等待你的确认 · 运行 \(duration)" : "运行 \(duration)"
        }
        if let outcome {
            return "\(outcome) · 用时 \(duration)"
        }
        return "用时 \(duration)"
    }

    private var outcomeColor: Color {
        if endedAt == nil { return awaitingDecision ? .orange : .primary }
        switch endReason {
        case "error", "max-tokens", "interrupted": return .orange
        default: return .primary
        }
    }

    @ViewBuilder
    private func turnHeaderRow(now: Date) -> some View {
        HStack(spacing: 6) {
            if endedAt == nil {
                if awaitingDecision {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    ProgressView().controlSize(.mini)
                }
            } else if endReason == "error" || endReason == "max-tokens" || endReason == "interrupted" {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if endReason == "aborted" {
                Image(systemName: "stop.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(title(now: now))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(outcomeColor)
                .lineLimit(1)
                .accessibilityIdentifier("turnElapsed")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if endedAt == nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    turnHeaderRow(now: context.date)
                }
            } else {
                turnHeaderRow(now: .now)
            }
            if showsDisclosure {
                Divider()
                ProcessDisclosureView(summary: processSummary,
                    symbol: MobileProcessLabel.symbol(activities: activities),
                    running: endedAt == nil,
                    reasoning: [reasoning, liveReasoning.isEmpty ? nil : liveReasoning]
                        .compactMap { $0 }.joined(separator: "\n\n"),
                    activities: [], toolOutputs: toolOutputs, attachmentPreview: attachmentPreview,
                    onInspect: onInspect, initialExpanded: processExpanded,
                    onExpandedChange: onProcessExpandedChange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keeps the transcript preview bounded while full live details remain independently dismissible.
private struct ProcessDisclosureView: View {
    #if DEBUG
    @Environment(\.advanceToolOutputFixture) private var advanceFixture
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let summary: String
    let symbol: String
    let running: Bool
    let reasoning: String
    let activities: [MobileChatActivity]
    let toolOutputs: [String: MobileToolOutput]
    let attachmentPreview: MobileAttachmentPreviewSource
    let onInspect: () -> Void
    let onExpandedChange: ((Bool) -> Void)?
    @State private var collapseVersion = 0
    @State private var reasoningExpanded = false
    @State private var expanded: Bool

    init(summary: String, symbol: String = "list.bullet.clipboard", running: Bool = false, reasoning: String,
         activities: [MobileChatActivity],
         toolOutputs: [String: MobileToolOutput],
         attachmentPreview: MobileAttachmentPreviewSource = MobileAttachmentPreviewSource(),
         onInspect: @escaping () -> Void,
         initialExpanded: Bool = false, onExpandedChange: ((Bool) -> Void)? = nil) {
        self.summary = summary
        self.symbol = symbol
        self.running = running
        self.reasoning = reasoning
        self.activities = activities
        self.toolOutputs = toolOutputs
        self.attachmentPreview = attachmentPreview
        self.onInspect = onInspect
        self.onExpandedChange = onExpandedChange
        _expanded = State(initialValue: initialExpanded)
    }
    @State private var showingDetails = false
    @State private var detailDetent: PresentationDetent = .large

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                onInspect()
                withAnimation(.snappy(duration: 0.22)) {
                    expanded.toggle()
                }
                MobileHaptics.selection()
                onExpandedChange?(expanded)
            } label: {
                HStack(spacing: 8) {
                    Label(summary, systemImage: symbol)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .monospacedDigit()
                        .mobileShimmering(running)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                }
                .font(.caption.weight(.medium))
                .imageScale(.small)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !reasoning.isEmpty {
                        Text(reasoning)
                            .font(.footnote)
                            .lineLimit(4)
                    }
                    ForEach(Array(activities.suffix(3))) { activity in
                        VStack(alignment: .leading, spacing: 4) {
                            activityRow(activity, preview: true)
                            if let output = previewOutput(activity) {
                                Text(output)
                                    .font(.system(.caption2, design: .monospaced))
                                    .lineLimit(2)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(uiColor: .secondarySystemBackground),
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .accessibilityIdentifier("liveToolPreview")
                            }
                        }
                    }
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) { detailButton; collapseButton }
                    } else {
                        HStack { detailButton; Spacer(); collapseButton }
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 2)
                }
                .transition(.opacity)
            }
        }
        .foregroundStyle(.secondary)
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                VStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(activities) { activity in
                                ProcessActivityDetail(activity: activity, liveJobs: activity.jobIDs.compactMap { toolOutputs[$0] },
                                    attachmentPreview: attachmentPreview,
                                    collapseVersion: collapseVersion, initiallyExpanded: activities.count <= 3 && collapseVersion == 0)
                            }
                            if !reasoning.isEmpty {
                                DisclosureGroup("思考过程", isExpanded: $reasoningExpanded) {
                                    Text(reasoning).font(.body).textSelection(.enabled).padding(.top, 8)
                                        .accessibilityIdentifier("processFullReasoning")
                                }
                                .padding(12)
                                .background(Color(uiColor: .secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    }
                    .accessibilityIdentifier("processDetailScroll")
                    #if DEBUG
                    if let advanceFixture {
                        Button("追加测试输出", action: advanceFixture).accessibilityIdentifier("advanceDetailOutput")
                            .frame(minHeight: 44).padding(.horizontal)
                    }
                    #endif
                }
                .background(Color(uiColor: .systemBackground))
                .navigationTitle("执行过程")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("全部收起") {
                            collapseVersion += 1
                            reasoningExpanded = false
                            MobileHaptics.selection()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingDetails = false }
                            .accessibilityLabel("关闭过程详情")
                    }
                }
            }
            .presentationDetents([.medium, .large], selection: $detailDetent)
            .presentationDragIndicator(.visible)
        }
    }

    private var detailButton: some View {
        Button("查看完整过程") {
            detailDetent = .large
            showingDetails = true
            MobileHaptics.selection()
        }
        .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor).frame(minHeight: 44)
    }

    private var collapseButton: some View {
        Button("收起过程") {
            withAnimation(.snappy(duration: 0.2)) { expanded = false }
            MobileHaptics.selection()
            onExpandedChange?(false)
        }
        .font(.caption.weight(.medium)).foregroundStyle(.secondary).frame(minHeight: 44)
    }

    private func previewOutput(_ activity: MobileChatActivity) -> String? {
        if let output = activity.jobIDs.compactMap({ toolOutputs[$0] }).last, !output.text.isEmpty {
            return output.text.split(separator: "\n").suffix(2).joined(separator: "\n")
        }
        guard let output = activity.output, !output.isEmpty else { return nil }
        return output.split(separator: "\n").suffix(2).joined(separator: "\n")
    }

    private func activityRow(_ activity: MobileChatActivity, preview: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: activity.cancelled ? "stop.circle" : activity.failed ? "exclamationmark.circle" :
                    activity.finished ? "checkmark.circle" : "circle.dotted")
                .foregroundStyle(activity.failed ? Color.orange : (activity.finished ? Color.green.opacity(0.85) : Color.accentColor))
            Text(activity.detail).lineLimit(preview ? 2 : nil).textSelection(.enabled)
                .accessibilityValue(activity.status)
        }
        .font(preview ? .caption : .subheadline)
        .foregroundStyle(activity.failed ? Color.orange : Color(uiColor: .secondaryLabel))
    }
}

/// Full call arguments and returned output stay outside the bounded transcript preview.
private struct ProcessActivityDetail: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let activity: MobileChatActivity
    let liveJobs: [MobileToolOutput]
    let attachmentPreview: MobileAttachmentPreviewSource
    let collapseVersion: Int
    @State private var expanded: Bool
    @State private var outputLimit = 12000
    @State private var copiedOutput = false

    init(activity: MobileChatActivity, liveJobs: [MobileToolOutput],
         attachmentPreview: MobileAttachmentPreviewSource = MobileAttachmentPreviewSource(),
         collapseVersion: Int, initiallyExpanded: Bool) {
        self.activity = activity
        self.liveJobs = liveJobs
        self.attachmentPreview = attachmentPreview
        self.collapseVersion = collapseVersion
        _expanded = State(initialValue: initiallyExpanded)
    }

    private var activityStatus: String {
        if !activity.finished, !liveJobs.isEmpty, liveJobs.allSatisfy({ !$0.active && $0.phase != .unavailable }) {
            return "等待工具返回"
        }
        return activity.status
    }

    private var activitySummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if dynamicTypeSize.isAccessibilitySize {
                Text("\(activity.category) · \(activity.name)").font(.subheadline.weight(.medium))
                statusLabel
            } else {
                HStack {
                    Text("\(activity.category) · \(activity.name)").font(.subheadline.weight(.medium))
                    Spacer()
                    statusLabel
                }
            }
            Text(activity.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                .accessibilityIdentifier("toolDetailTitle-\(activity.id)")
        }
        .frame(minHeight: 44)
    }

    private var statusLabel: some View {
        Text(activityStatus)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(activity.failed ? Color.orange : (activity.finished ? Color.green : Color.accentColor))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background((activity.failed ? Color.orange : (activity.finished ? Color.green : Color.accentColor)).opacity(0.12), in: Capsule())
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(liveJobs) { output in LiveToolOutputView(output: output) }
                if !activity.invocation.isEmpty {
                    Text(activity.invocation == activity.parameters ? "调用参数" : "命令")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Text(activity.invocation)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color(uiColor: .tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    if activity.invocation != activity.parameters {
                        DisclosureGroup("全部调用参数") {
                            Text(activity.parameters)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color(uiColor: .tertiarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .font(.caption)
                    }
                }
                if let output = activity.output {
                    HStack {
                        Text("工具输出").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedOutput ? "已复制" : "复制输出") {
                            UIPasteboard.general.string = output
                            MobileHaptics.impact(.light)
                            copiedOutput = true
                        }
                        .font(.caption).frame(minHeight: 44)
                        .foregroundStyle(copiedOutput ? Color.green : Color.accentColor)
                    }
                    .task(id: copiedOutput) {
                        guard copiedOutput else { return }
                        try? await Task.sleep(for: .milliseconds(1500))
                        if !Task.isCancelled { copiedOutput = false }
                    }
                    Text(String(output.prefix(outputLimit)))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color(uiColor: .tertiarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    if output.count > outputLimit {
                        Button("显示更多输出") { outputLimit += 12000 }.frame(minHeight: 44)
                    }
                } else if activity.images.isEmpty {
                    Text(activity.finished ? "工具未返回文字输出" : liveJobs.isEmpty ? "此工具尚未提供实时输出，等待工具返回" : "最终结果将在工具返回后显示")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !activity.images.isEmpty {
                    Text("工具返回图片").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    MobileMessageAttachmentSummary(attachments: activity.images.map { .image($0) },
                                                   preview: attachmentPreview)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        } label: { activitySummary }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .tint(.accentColor)
        .onChange(of: collapseVersion) { _ in expanded = false }
    }
}

private struct TranscriptRowOffsets: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, next in next }
    }
}

private struct ChatBottomPreference: PreferenceKey {
    static var defaultValue: CGRect = .null

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

/// Phase-styled goal card with round progress and explicit actions.
private struct GoalCardView: View {
    let objective: String
    let phase: String?
    let roundsStarted: Int?
    let maxRounds: Int?
    let sending: Bool
    let onPrimary: () -> Void
    let onEdit: () -> Void
    let onEnd: () -> Void

    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                MobileHaptics.selection()
            } label: {
                header
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "折叠目标卡片" : "展开目标卡片")
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                if let started = roundsStarted, let max = maxRounds, max > 0 {
                    progress(started: started, max: max)
                }
                if sending {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("正在执行操作…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                actions
            }
        }
        .padding(12)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "target")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("目标").font(.caption2).foregroundStyle(.secondary)
                Text(objective).font(.subheadline.weight(.medium)).lineLimit(expanded ? nil : 1)
            }
            Spacer(minLength: 8)
            Text(phaseLabel)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(tint.opacity(0.12), in: Capsule())
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded ? 0 : -90))
                .padding(.top, 8)
        }
    }

    private func progress(started: Int, max: Int) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(Swift.min(Swift.max(0, started), max)), total: Double(max))
                .tint(tint)
            Text("\(started)/\(max) 轮")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(primaryLabel, action: onPrimary)
                .buttonStyle(.borderedProminent)
                .tint(tint)
            Button("编辑", action: onEdit)
                .buttonStyle(.bordered)
            Spacer(minLength: 8)
            Button("结束", role: .destructive, action: onEnd)
                .buttonStyle(.borderless)
        }
        .disabled(sending)
        .controlSize(.small)
        .font(.caption)
        .frame(minHeight: 44)
    }

    private var phaseLabel: String {
        switch phase {
        case "active": return "进行中"
        case "complete": return "已完成"
        case "blocked": return "已阻塞"
        case "paused": return "已暂停"
        default: return "已暂停"
        }
    }

    private var tint: Color {
        switch phase {
        case "active": return .blue
        case "complete": return .green
        case "blocked": return .red
        default: return .orange
        }
    }

    private var primaryLabel: String {
        switch phase {
        case "active": return "暂停"
        case "complete": return "重新开始"
        default: return "继续"
        }
    }
}

private extension View {
    /// Accepts an inline composer suggestion on unmodified Tab when a hardware keyboard is attached (iOS 17+).
    @ViewBuilder
    func onTabAcceptSuggestion(_ enabled: Bool, action: @escaping () -> Void) -> some View {
        if #available(iOS 17.0, *) {
            onKeyPress(keys: [.tab]) { press in
                guard enabled, press.modifiers.isEmpty else { return .ignored }
                action()
                return .handled
            }
        } else {
            self
        }
    }
}
