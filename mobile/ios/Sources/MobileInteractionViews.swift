import SwiftUI
import WebKit

/// Owns pending Host confirmations for the whole mobile connection, including the remote home.
@MainActor
final class MobileInteractionCenter: ObservableObject {
    struct PendingApproval: Identifiable {
        let id: String
        let agentId: String
        let prompt: RemoteApproval
    }
    struct PendingQuestion: Identifiable {
        let id: String
        let agentId: String
        let prompt: RemoteQuestion
    }

    @Published var approvals: [PendingApproval] = []
    @Published var questions: [PendingQuestion] = []
    @Published var submittingID: String?
    @Published var error: String?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var clientId: String?
    private var origin: URL?
    @Published private(set) var connectedComputerID: String?
    private var generation = UUID()
    private let heartbeat = MobileSocketHeartbeat()
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    #if DEBUG
    private var fixture = false
    #endif

    /// Total pending confirmations waiting across all sessions on the connected computer.
    var totalPendingCount: Int { approvals.count + questions.count }

    /// Whether this Session has a pending approval or question the person must answer.
    /// - Parameter sessionId: Session shown in the conversation.
    /// - Returns: true while the Host waits for that decision.
    func isAwaitingDecision(sessionId: String) -> Bool {
        approvals.contains { $0.agentId == sessionId } || questions.contains { $0.agentId == sessionId }
    }

    /// Replaces a potentially suspended confirmation socket after returning from background.
    /// - Parameter computer: currently active paired computer.
    func reconnectIfNeeded(computer: SavedComputer?) async {
        #if DEBUG
        if fixture { return }
        #endif
        guard let computer else { return }
        await connect(computer: computer, reconnect: true)
    }

    func connect(computer: SavedComputer?, reconnect: Bool = false) async {
        disconnect(resetRetry: !reconnect)
        guard let computer, let origin = URL(string: computer.origin),
              let pairing = URL(string: computer.connectionURL) else { return }
        connectedComputerID = computer.id
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-global-approval"),
           arguments.indices.contains(index + 1),
           let data = arguments[index + 1].data(using: .utf8),
           let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let eventId = item["eventId"] as? String,
           let agentId = item["agentId"] as? String,
           let toolName = item["toolName"] as? String {
            fixture = true
            approvals = [PendingApproval(id: eventId, agentId: agentId,
                prompt: RemoteApproval(id: eventId, toolName: toolName,
                                       reason: item["reason"] as? String))]
            return
        }
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-global-question"),
           arguments.indices.contains(index + 1),
           let data = arguments[index + 1].data(using: .utf8),
           let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let eventId = item["eventId"] as? String,
           let agentId = item["agentId"] as? String {
            let items = (item["questions"] as? [[String: Any]] ?? [])
                .compactMap(RemoteQuestionItem.init(wire:))
            fixture = true
            questions = [PendingQuestion(id: eventId, agentId: agentId,
                prompt: RemoteQuestion(id: eventId, items: items))]
            return
        }
        #endif
        let current = generation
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
        self.origin = origin
        do {
            var pairingRequest = URLRequest(url: pairing)
            pairingRequest.timeoutInterval = 8
            let (_, response) = try await session.data(for: pairingRequest)
            if (response as? HTTPURLResponse)?.statusCode == 401 {
                error = "配对已过期，请从电脑重新扫码连接"
                session.invalidateAndCancel()
                self.session = nil
                return
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            guard current == generation,
                  var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { return }
            components.scheme = MobileConnectionAddress.webSocketScheme(for: origin)
            components.path = "/api/remote.mux"
            guard let url = components.url else { return }
            var request = URLRequest(url: url)
            let cookieHeader = configuration.httpCookieStorage?.cookies(for: origin)?
                .map { "\($0.name)=\($0.value)" }.joined(separator: "; ") ?? ""
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            let socket = session.webSocketTask(with: request)
            self.socket = socket
            socket.resume()
            let streamId = UUID().uuidString
            let opening: [String: Any] = ["type": "open", "streamId": streamId,
                "endpoint": "$events", "payload": ["args": [:]]]
            let data = try JSONSerialization.data(withJSONObject: opening)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
            heartbeat.start(socket: socket) { [weak self, weak socket] in
                guard let self, let socket, self.generation == current,
                      self.socket === socket else { return }
                socket.cancel(with: .goingAway, reason: nil)
            }
            while current == generation {
                let message = try await socket.receive()
                guard current == generation else { return }
                let bytes: Data
                switch message {
                case .string(let text): bytes = Data(text.utf8)
                case .data(let data): bytes = data
                @unknown default: continue
                }
                guard let frame = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      frame["streamId"] as? String == streamId else { continue }
                if frame["type"] as? String == "error" { throw URLError(.networkConnectionLost) }
                if frame["type"] as? String == "item",
                   let value = frame["value"] as? [String: Any] { receive(value, computer: computer) }
            }
        } catch {
            if current == generation {
                scheduleRetry(computer: computer, generation: current)
            }
        }
    }

    private func receive(_ value: [String: Any], computer: SavedComputer) {
        switch value["type"] as? String {
        case "ready":
            clientId = value["clientId"] as? String
            retryCount = 0
            error = nil
        case "cancel":
            guard let id = value["eventId"] as? String else { return }
            approvals.removeAll { $0.id == id }
            questions.removeAll { $0.id == id }
        case "waterfall":
            guard let id = value["eventId"] as? String,
                  let agentId = value["agentId"] as? String,
                  let event = value["event"] as? String,
                  let request = value["request"] as? [String: Any] else { return }
            if event == "approval/request", let toolName = request["toolName"] as? String {
                guard !approvals.contains(where: { $0.id == id }) else { return }
                let localized = (request["displayReason"] as? [String: String])?["zh"]
                approvals.append(PendingApproval(id: id, agentId: agentId,
                    prompt: RemoteApproval(id: id, toolName: toolName,
                                           reason: localized ?? request["reason"] as? String)))
                MobileHaptics.notify(.warning)
                let label = computer.name
                Task {
                    await MobileNotifications.shared.post(
                        title: "等待你的批准",
                        body: MobileNotificationText.approval(sessionTitle: label, toolName: toolName),
                        destination: MobileNotificationDestination(
                            computerID: computer.id, sessionID: agentId, requestID: id),
                        timeSensitive: true)
                }
            } else if event == "user-questions/request" {
                let items = (request["questions"] as? [[String: Any]] ?? [])
                    .compactMap(RemoteQuestionItem.init(wire:))
                guard !items.isEmpty, !questions.contains(where: { $0.id == id }) else { return }
                questions.append(PendingQuestion(id: id, agentId: agentId,
                    prompt: RemoteQuestion(id: id, items: items)))
                MobileHaptics.notify(.warning)
                let label = computer.name
                Task {
                    await MobileNotifications.shared.post(
                        title: "等待你的回答",
                        body: "\(label) · 智能体提出了一个问题",
                        destination: MobileNotificationDestination(
                            computerID: computer.id, sessionID: agentId, requestID: id),
                        timeSensitive: true)
                }
            }
        default: break
        }
    }

    func answer(_ pending: PendingApproval, allowed: Bool) async {
        guard submittingID == nil else { return }
        submittingID = pending.id
        defer { if submittingID == pending.id { submittingID = nil } }
        let outcome: [String: Any] = ["kind": "result", "value": allowed ? "allowed-once" : "rejected"]
        if await send(id: pending.id, outcome: outcome) {
            MobileHaptics.impact(.light)
            approvals.removeAll { $0.id == pending.id }
        }
    }

    func answer(_ pending: PendingQuestion, answers: [RemoteQuestionAnswer]) async {
        guard submittingID == nil else { return }
        submittingID = pending.id
        defer { if submittingID == pending.id { submittingID = nil } }
        let encoded: [[String: Any]] = answers.map { answer in
            var item: [String: Any] = ["id": answer.id, "selected": answer.selected]
            if let custom = answer.custom { item["custom"] = custom }
            return item
        }
        if await send(id: pending.id, outcome: ["kind": "result", "value": ["answers": encoded]]) {
            MobileHaptics.impact(.light)
            questions.removeAll { $0.id == pending.id }
        }
    }

    func delegate(_ id: String) async {
        guard submittingID == nil else { return }
        submittingID = id
        defer { if submittingID == id { submittingID = nil } }
        if await send(id: id, outcome: ["kind": "next"]) {
            MobileHaptics.selection()
            approvals.removeAll { $0.id == id }
            questions.removeAll { $0.id == id }
        }
    }

    private func send(id: String, outcome: [String: Any]) async -> Bool {
        #if DEBUG
        if fixture { return true }
        #endif
        guard let session, let origin, let clientId else {
            error = "确认尚未连接，请重试"
            return false
        }
        var request = URLRequest(url: origin.appendingPathComponent("api/$events/result"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "type": "client-request", "rpcId": UUID().uuidString, "method": "$events/result",
                "payload": ["args": ["clientId": clientId, "eventId": id, "outcome": outcome]]
            ])
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = body["result"] as? [String: Any],
                  result["ok"] as? Bool == true else {
                error = "确认未能送达电脑，请重试"
                return false
            }
            error = nil
            return true
        } catch {
            self.error = "确认未能送达电脑，请重试"
            return false
        }
    }

    private func scheduleRetry(computer: SavedComputer, generation current: UUID) {
        guard current == generation else { return }
        heartbeat.stop()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        clientId = nil
        error = "确认连接中断，正在重连"
        retryCount = min(retryCount + 1, 6)
        let seconds = min(30, 1 << min(retryCount - 1, 5))
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.retryTask = nil
            await self.connect(computer: computer, reconnect: true)
        }
    }

    private func disconnect(resetRetry: Bool = true) {
        generation = UUID()
        heartbeat.stop()
        retryTask?.cancel()
        retryTask = nil
        if resetRetry { retryCount = 0 }
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        clientId = nil
        connectedComputerID = nil
        origin = nil
        approvals = []
        questions = []
        submittingID = nil
        error = nil
        #if DEBUG
        fixture = false
        #endif
    }
}

/// Displays pending confirmations above every native mobile route, with drag-to-minimize so the user can inspect the chat behind it.
struct MobileInteractionOverlay: View {
    @ObservedObject var center: MobileInteractionCenter
    let computer: SavedComputer?
    var notificationDestination: MobileNotificationDestination? = nil
    @State private var minimized = false
    @State private var dragOffset: CGFloat = 0
    @State private var activeAction: String?

    private var preferredRequest: MobileNotificationDestination? {
        guard notificationDestination?.computerID == computer?.id else { return nil }
        return notificationDestination
    }

    private var preferredQuestion: MobileInteractionCenter.PendingQuestion? {
        guard let route = preferredRequest, let requestID = route.requestID else { return nil }
        return center.questions.first { $0.id == requestID && $0.agentId == route.sessionID }
    }

    private var visibleApproval: MobileInteractionCenter.PendingApproval? {
        guard let computer, center.connectedComputerID == computer.id else { return nil }
        if let route = preferredRequest, let requestID = route.requestID,
           let approval = center.approvals.first(where: { $0.id == requestID && $0.agentId == route.sessionID }) {
            return approval
        }
        return preferredQuestion == nil ? center.approvals.first : nil
    }

    private var visibleQuestion: MobileInteractionCenter.PendingQuestion? {
        guard let computer, center.connectedComputerID == computer.id else { return nil }
        return preferredQuestion ?? center.questions.first
    }

    private var activeRequestID: String? {
        visibleApproval?.id ?? visibleQuestion?.id
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let approval = visibleApproval {
                if minimized {
                    minimizedPill(
                        title: "需要你的确认",
                        subtitle: approval.prompt.toolName,
                        symbol: "hand.raised.fill"
                    )
                } else {
                    prompt(header: "来自 \(computer?.name ?? "电脑") 的开发确认") {
                        ApprovalPromptCard(
                            approval: approval.prompt,
                            submitting: center.submittingID == approval.id,
                            activeAction: center.submittingID == approval.id ? activeAction : nil,
                            onAllow: {
                                activeAction = "allow"
                                Task { await center.answer(approval, allowed: true) }
                            },
                            onReject: {
                                activeAction = "reject"
                                Task { await center.answer(approval, allowed: false) }
                            },
                            onDelegate: {
                                activeAction = "delegate"
                                Task { await center.delegate(approval.id) }
                            }
                        )
                        .id(approval.id)
                    }
                }
            } else if let question = visibleQuestion {
                if minimized {
                    minimizedPill(
                        title: question.prompt.items.contains(where: { $0.approveLabel != nil }) ? "计划待审" : "需要你的回答",
                        subtitle: question.prompt.items.first?.question ?? "",
                        symbol: "questionmark.bubble.fill"
                    )
                } else {
                    prompt(header: "来自 \(computer?.name ?? "电脑") 的问题") {
                        QuestionPromptCard(
                            question: question.prompt,
                            submitting: center.submittingID == question.id,
                            activeAction: center.submittingID == question.id ? activeAction : nil,
                            onSubmit: { answers in
                                activeAction = "submit"
                                Task { await center.answer(question, answers: answers) }
                            },
                            onDelegate: {
                                activeAction = "delegate"
                                Task { await center.delegate(question.id) }
                            }
                        )
                        .id(question.id)
                    }
                }
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: activeRequestID)
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: minimized)
        .onChange(of: activeRequestID) { _ in
            minimized = false
            dragOffset = 0
            activeAction = nil
        }
        .onChange(of: notificationDestination) { _ in
            minimized = false
            dragOffset = 0
        }
        .onChange(of: center.error) { error in
            if error != nil { MobileHaptics.notify(.error) }
        }
    }

    private func minimizedPill(title: String, subtitle: String, symbol: String) -> some View {
        Button {
            MobileHaptics.selection()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                minimized = false
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(Color.orange.opacity(0.16), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        if center.totalPendingCount > 1 {
                            Text("1/\(center.totalPendingCount)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Label("展开", systemImage: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 54)
            .mobileGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(MobilePressedButtonStyle())
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityLabel("展开待确认卡片：\(title)")
        .accessibilityIdentifier("mobileInteractionMinimizedPill")
    }

    private func prompt<Content: View>(header: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        GeometryReader { geometry in
            let maxCardHeight = max(260, min(geometry.size.height - 28, 580))
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture {
                        MobileHaptics.selection()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            minimized = true
                        }
                    }
                    .accessibilityLabel("收起确认卡片查看对话")
                    .accessibilityAddTraits(.isButton)
                VStack(spacing: 0) {
                    VStack(spacing: 6) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.4))
                            .frame(width: 38, height: 4)
                            .padding(.top, 10)
                        HStack(spacing: 8) {
                            Text(header)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if center.totalPendingCount > 1 {
                                Text("待确认 1/\(center.totalPendingCount)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                            Button {
                                MobileHaptics.selection()
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    minimized = true
                                }
                            } label: {
                                Label("查看对话", systemImage: "chevron.down")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("收起确认卡片查看对话")
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 6)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                dragOffset = max(0, value.translation.height)
                            }
                            .onEnded { value in
                                if value.translation.height > 72 || value.predictedEndTranslation.height > 140 {
                                    MobileHaptics.selection()
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        minimized = true
                                        dragOffset = 0
                                    }
                                } else {
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        dragOffset = 0
                                    }
                                }
                            }
                    )
                    if let error = center.error {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                            Text(error).font(.caption).foregroundStyle(.orange)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 18)
                        .padding(.bottom, 6)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            content()
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
                .frame(maxWidth: .infinity)
                .frame(maxHeight: maxCardHeight)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.24), radius: 22, y: 8)
                .offset(y: dragOffset)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("mobileInteractionOverlay")
    }
}

/// One pending `approval/request` the Host forwarded to this Remote Client.
struct RemoteApproval: Identifiable {
    /// Host correlation id answered back through `$events/result`.
    let id: String
    /// Tool whose operation needs the decision.
    let toolName: String
    /// The asker's human-readable reason, when it supplied one.
    let reason: String?
}

/// One question of a pending `user-questions/request`.
struct RemoteQuestionItem: Identifiable {
    let id: String
    let question: String
    let detail: String?
    let header: String?
    let options: [String]
    let multiSelect: Bool
    /// Option label a declared `plan-review` intent approves with.
    let approveLabel: String?

    /**
     Parse one question object carried by the forwarded request.
     @param wire - the question as the Host serialized it.
     @returns nil when the object carries no stable id or question text.
     */
    init?(wire: [String: Any]) {
        guard let id = wire["id"] as? String, let question = wire["question"] as? String else { return nil }
        self.id = id
        self.question = question
        detail = wire["detail"] as? String
        header = wire["header"] as? String
        options = (wire["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
        multiSelect = wire["multiSelect"] as? Bool == true
        approveLabel = (wire["intent"] as? [String: Any])?["approve"] as? String
    }
}

/// One pending `user-questions/request` the Host forwarded to this Remote Client.
struct RemoteQuestion: Identifiable {
    /// Host correlation id answered back through `$events/result`.
    let id: String
    let items: [RemoteQuestionItem]
}

/// One question's answer, encoded for `AskUserQuestionAnswerItem`.
struct RemoteQuestionAnswer {
    let id: String
    let selected: [String]
    let custom: String?
}

/// Local answer state of one question while the prompt card is open.
private struct QuestionDraft {
    var selected: [String] = []
    var custom = ""
    var skipped = false

    var answered: Bool {
        !selected.isEmpty || !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var completed: Bool { answered || skipped }
}

/// The decision the active prompt card is asking for.
private struct InteractionCard<Content: View>: View {
    let title: String
    let symbol: String
    let content: Content

    init(title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .background(Color.orange.opacity(0.14), in: Circle())
                Text(title)
                    .font(.headline)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Approval prompt: one tool operation waits for a decision only this phone can give.
struct ApprovalPromptCard: View {
    let approval: RemoteApproval
    var submitting = false
    var activeAction: String? = nil
    let onAllow: () -> Void
    let onReject: () -> Void
    let onDelegate: () -> Void

    var body: some View {
        InteractionCard(title: "需要你的确认", symbol: "hand.raised.fill") {
            VStack(alignment: .leading, spacing: 8) {
                Text(approval.toolName)
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                if let reason = approval.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.subheadline)
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Button {
                    MobileHaptics.impact(.light)
                    onReject()
                } label: {
                    if submitting && activeAction == "reject" {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 36)
                    } else {
                        Text("拒绝").frame(maxWidth: .infinity, minHeight: 36)
                    }
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(submitting)
                Button {
                    MobileHaptics.impact(.medium)
                    onAllow()
                } label: {
                    if submitting && (activeAction == nil || activeAction == "allow") {
                        ProgressView().tint(.white).frame(maxWidth: .infinity, minHeight: 36)
                    } else {
                        Text("允许一次").frame(maxWidth: .infinity, minHeight: 36)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(submitting)
            }
            .font(.subheadline.weight(.semibold))
            Button {
                MobileHaptics.selection()
                onDelegate()
            } label: {
                HStack(spacing: 6) {
                    if submitting && activeAction == "delegate" {
                        ProgressView().controlSize(.mini)
                    }
                    Label("改在电脑上确认", systemImage: "desktopcomputer")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(MobilePressedButtonStyle())
            .disabled(submitting)
        }
    }
}

/// Question prompt: `ask_user_question` and plan review wait for this phone's answer.
struct QuestionPromptCard: View {
    let question: RemoteQuestion
    var submitting = false
    var activeAction: String? = nil
    let onSubmit: ([RemoteQuestionAnswer]) -> Void
    let onDelegate: () -> Void
    @State private var drafts: [String: QuestionDraft] = [:]

    private var completed: Bool {
        question.items.allSatisfy { drafts[$0.id]?.completed == true }
    }

    private var title: String {
        question.items.contains { $0.approveLabel != nil } ? "计划待审" : "需要你的回答"
    }

    var body: some View {
        InteractionCard(title: title, symbol: "questionmark.bubble.fill") {
            ForEach(Array(question.items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider().padding(.vertical, 4) }
                QuestionItemView(
                    item: item,
                    indexLabel: question.items.count > 1 ? "第 \(index + 1)/\(question.items.count) 题" : nil,
                    draft: drafts[item.id] ?? QuestionDraft()
                ) { draft in
                    drafts[item.id] = draft
                }
            }
            if !completed {
                let remaining = question.items.filter { drafts[$0.id]?.completed != true }.count
                Text(question.items.count > 1 ? "还有 \(remaining) 题未回答，请填写或选择跳过" : "请回答此题，或选择跳过")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                MobileHaptics.impact(.medium)
                onSubmit(answers())
            } label: {
                if submitting && (activeAction == nil || activeAction == "submit") {
                    ProgressView().tint(.white).frame(maxWidth: .infinity, minHeight: 36)
                } else {
                    Text("提交回答").frame(maxWidth: .infinity, minHeight: 36)
                }
            }
            .buttonStyle(.borderedProminent)
            .font(.subheadline.weight(.semibold))
            .disabled(!completed || submitting)
            .accessibilityIdentifier("questionSubmit")
            Button {
                MobileHaptics.selection()
                onDelegate()
            } label: {
                HStack(spacing: 6) {
                    if submitting && activeAction == "delegate" {
                        ProgressView().controlSize(.mini)
                    }
                    Label("改在电脑上确认", systemImage: "desktopcomputer")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(MobilePressedButtonStyle())
            .disabled(submitting)
        }
    }

    /// Encode every question's draft the way the Host's answerer reads it.
    private func answers() -> [RemoteQuestionAnswer] {
        question.items.map { item in
            let draft = drafts[item.id] ?? QuestionDraft()
            if draft.skipped { return RemoteQuestionAnswer(id: item.id, selected: [], custom: nil) }
            let custom = draft.custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return RemoteQuestionAnswer(
                id: item.id,
                selected: custom.isEmpty || item.multiSelect ? draft.selected : [],
                custom: custom.isEmpty ? nil : custom)
        }
    }
}

/// One question with its options, "other" answer, and non-destructive skip.
private struct QuestionItemView: View {
    let item: RemoteQuestionItem
    let indexLabel: String?
    let draft: QuestionDraft
    let onChange: (QuestionDraft) -> Void
    @State private var planExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if indexLabel != nil || (item.header?.isEmpty == false) || item.multiSelect {
                HStack(spacing: 6) {
                    if let indexLabel {
                        Text(indexLabel)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    if let header = item.header, !header.isEmpty {
                        Text(header)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if item.multiSelect {
                        Text("可多选")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                }
            }
            Text(item.question)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            if let detail = item.detail, !detail.isEmpty { detailView(detail) }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(item.options.enumerated()), id: \.offset) { _, option in
                    optionRow(option)
                }
                TextField(item.options.isEmpty ? "输入你的回答" : "其他答案", text: customBinding, axis: .vertical)
                    .font(.subheadline)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(draft.custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.primary.opacity(0.14) : Color.accentColor.opacity(0.55), lineWidth: 1)
                    )
                    .accessibilityIdentifier("questionCustomAnswer")
            }
            .opacity(draft.skipped ? 0.45 : 1)
            Button {
                MobileHaptics.selection()
                var next = draft
                next.skipped.toggle()
                onChange(next)
            } label: {
                Label(draft.skipped ? "已跳过此题（点按恢复）" : "跳过此题",
                      systemImage: draft.skipped ? "checkmark.circle.fill" : "circle")
                    .font(.footnote.weight(draft.skipped ? .medium : .regular))
                    .foregroundStyle(draft.skipped ? Color.orange : Color.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func detailView(_ detail: String) -> some View {
        if item.approveLabel == nil {
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { planExpanded.toggle() }
                    MobileHaptics.selection()
                } label: {
                    HStack(spacing: 6) {
                        Label("计划内容", systemImage: "doc.text")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(planExpanded ? 0 : -90))
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if planExpanded {
                    Divider().padding(.horizontal, 12)
                    AssistantMessageView(text: detail, reasoning: nil, showCopy: false)
                        .padding(12)
                }
            }
            .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
        }
    }

    private func optionRow(_ option: String) -> some View {
        let selected = !draft.skipped && draft.selected.contains(option)
        let approved = option == item.approveLabel
        return Button {
            var next = draft
            next.skipped = false
            if item.multiSelect {
                next.selected = selected
                    ? draft.selected.filter { $0 != option }
                    : draft.selected + [option]
            } else {
                next.selected = [option]
                next.custom = ""
            }
            MobileHaptics.selection()
            withAnimation(.easeInOut(duration: 0.14)) {
                onChange(next)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: selected
                      ? (item.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                      : (item.multiSelect ? "square" : "circle"))
                    .font(.body)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option)
                        .font(.subheadline.weight(selected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if approved {
                        Text("同意执行").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.12) : Color(uiColor: .systemBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: selected ? 1.2 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
    }

    private var customBinding: Binding<String> {
        Binding(
            get: { draft.custom },
            set: { value in
                var next = draft
                next.custom = value
                next.skipped = false
                if !item.multiSelect && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    next.selected = []
                }
                onChange(next)
            })
    }
}
