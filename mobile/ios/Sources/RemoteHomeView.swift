import SwiftUI
import UIKit
import WebKit

private struct RemoteSession: Decodable, Identifiable {
    let sessionId: String
    let cwd: String?
    let running: Bool
    let updatedAt: Double
    let projections: Projections?
    var draftTitle: String? = nil
    var id: String { sessionId }
    var title: String { draftTitle ?? projections?.values.title.flatMap { $0.isEmpty ? nil : $0 } ?? "未命名对话" }
    var project: String { cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "其他" }

    struct Projections: Decodable {
        let values: Values
    }
    struct Values: Decodable {
        let title: String?
    }
}

private struct SessionListResponse: Decodable {
    let result: ResultValue
    struct ResultValue: Decodable {
        let ok: Bool
        let value: Value?
        let error: Failure?
    }
    struct Value: Decodable { let items: [RemoteSession] }
    struct Failure: Decodable { let message: String }
}

private struct RemoteWorkspace: Decodable {
    let workspaceId: String?
    let path: String
    let title: String
    let sessionIds: [String]

    init(path: String, title: String, sessionIds: [String], workspaceId: String? = nil) {
        self.path = path
        self.title = title
        self.sessionIds = sessionIds
        self.workspaceId = workspaceId
    }
}

private struct RemoteDirectory: Decodable, Identifiable {
    let name: String
    let path: String
    let hidden: Bool
    var id: String { path }
}

private struct RemoteDirectoryListing: Decodable {
    let path: String
    let home: String
    let crumbs: [RemoteDirectory]
    let entries: [RemoteDirectory]
    let truncated: Bool
}

private struct ComposerModel: Identifiable {
    let provider: String
    let model: String
    let name: String
    let efforts: [MobileModelReasoning]
    let defaultEffort: String?

    /// Describes one route the new-conversation menu can start with.
    /// - Parameters:
    ///   - provider: provider id owning the route.
    ///   - model: adapter model id.
    ///   - name: display name reported by the Host.
    ///   - efforts: reasoning levels; empty when the route offers none.
    ///   - defaultEffort: level the Host applies when a selection omits one.
    init(provider: String, model: String, name: String,
         efforts: [MobileModelReasoning] = [], defaultEffort: String? = nil) {
        self.provider = provider
        self.model = model
        self.name = name
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }

    var id: String { "\(provider)/\(model)" }
    var shortName: String { mobileModelDisplayName(name, modelID: model, provider: provider) }
}

func mobileModelDisplayName(_ name: String, modelID: String, provider: String) -> String {
    "\(mobileModelShortName(name, modelID: modelID)) · \(provider == "deepseek-account" ? "账号" : "API")"
}

private func mobileModelShortName(_ name: String, modelID: String) -> String {
    let words = name.split(whereSeparator: { $0.isWhitespace })
    if let version = words.firstIndex(where: { word in
        let text = word.lowercased()
        return text.hasPrefix("v") && text.dropFirst().first?.isNumber == true
    }) {
        return words[version...].joined(separator: " ")
    }
    let parts = modelID.split(separator: "-").map(String.init)
    let modelParts = parts.first?.lowercased() == "deepseek" ? parts.dropFirst() : parts[...]
    return modelParts.map { part in
        part.first?.lowercased() == "v" && part.dropFirst().first?.isNumber == true
            ? part.uppercased() : part.capitalized
    }.joined(separator: " ")
}

private struct WorkspaceBaseline: Decodable {
    let items: [RemoteWorkspace]
    let pinnedSessionIds: [String]
}

private struct WorkspaceFrame: Decodable {
    let type: String
    let streamId: String
    let value: WorkspaceValue?
    struct WorkspaceValue: Decodable {
        let type: String
        let value: WorkspaceBaseline?
    }
}

private struct HomePermission: Identifiable {
    let id: String
    let name: String
    let description: String

    static let defaults: [HomePermission] = [
        HomePermission(id: "read-only", name: "仅可查看", description: "只能读取，不允许修改文件"),
        HomePermission(id: "workspace-write", name: "工作区内修改", description: "可修改工作区文件，超出范围需确认"),
        HomePermission(id: "danger-full-access", name: "完全权限", description: "可访问整台电脑，不再逐项请求批准"),
    ]
}

@MainActor
private final class RemoteSessions: ObservableObject {
    @Published var items: [RemoteSession] = []
    @Published var loading = false
    @Published var error: String?
    @Published var lastConnectedAt: Date?
    @Published var workspaces: [RemoteWorkspace] = []
    @Published var pinnedSessionIds: [String] = []
    @Published var starting = false
    @Published var startError: String?
    @Published var models: [ComposerModel] = []
    @Published var defaultModel: String?
    @Published var permissions: [HomePermission] = HomePermission.defaults
    @Published var funds = MobileBalanceSnapshot()
    var balance: String? { funds.account }
    private var fundsOrigin: String?
    private var balanceRevision = UUID()
    private var loadToken: UUID?
    /// When this computer's model catalog and balances were last requested.
    private var composerRefreshedAt: Date?
    private var consecutiveFailures = 0
    /// Whether the last load failed because the route itself was unreachable.
    private(set) var transportUnreachable = false

    /// Reads the session list once.
    /// - Parameters:
    ///   - computer: paired computer whose active route to dial.
    ///   - quietly: suppress the loading indicator for background refreshes.
    /// - Returns: `true` when the Host answered with a session list.
    @discardableResult
    func load(computer: SavedComputer, quietly: Bool = false) async -> Bool {
        if fundsOrigin != computer.id {
            funds = MobileBalanceSnapshot()
            fundsOrigin = computer.id
            balanceRevision = UUID()
            loadToken = nil
            composerRefreshedAt = nil
        }
        if loadToken != nil { return false }
        let token = UUID()
        loadToken = token
        defer { if loadToken == token { loadToken = nil } }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-sessions"),
           arguments.indices.contains(index + 1),
           let data = arguments[index + 1].data(using: .utf8),
           let fixture = try? JSONDecoder().decode([RemoteSession].self, from: data) {
            items = fixture
            applyModelCatalog(["groups": [["id": "deepseek-account", "models": [
                ["id": "deepseek-v41-flash", "name": "DeepSeek Official V41 Flash"]
            ]]], "default": ["provider": "deepseek-account", "model": "deepseek-v41-flash"]])
            if let index = arguments.firstIndex(of: "--dsh-mobile-test-balance"),
               arguments.indices.contains(index + 1) {
                let recharge = Decimal(string: arguments[index + 1]) ?? 0
                let bonus = arguments.firstIndex(of: "--dsh-mobile-test-bonus")
                    .flatMap { arguments.indices.contains($0 + 1) ? Decimal(string: arguments[$0 + 1]) : nil } ?? 0
                funds.account = Self.formatBalance(recharge + bonus)
                if let index = arguments.firstIndex(of: "--dsh-mobile-test-api-balance"), arguments.indices.contains(index + 1) {
                    funds.providers["deepseek-official"] = "¥" + arguments[index + 1]
                    models.append(ComposerModel(provider: "deepseek-official", model: "deepseek-chat", name: "DeepSeek V41 Flash"))
                }
            }
            if let pinsIndex = arguments.firstIndex(of: "--dsh-mobile-test-pins"),
               arguments.indices.contains(pinsIndex + 1) {
                pinnedSessionIds = arguments[pinsIndex + 1].split(separator: ",").map(String.init)
            }
            error = nil
            lastConnectedAt = .now
            return true
        }
        #endif
        guard let url = URL(string: computer.connectionURL), let origin = URL(string: computer.origin) else {
            return false
        }
        if !quietly { loading = true }
        defer { if !quietly { loading = false } }
        do {
            let configuration = URLSessionConfiguration.default
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpShouldSetCookies = true
            let cookies = await withCheckedContinuation { continuation in
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                    continuation.resume(returning: $0)
                }
            }
            for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
                configuration.httpCookieStorage?.setCookie(cookie)
            }
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: origin.appendingPathComponent("api/session/list"))
            request.httpMethod = "POST"
            request.timeoutInterval = 8
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "type": "client-request",
                "rpcId": UUID().uuidString,
                "method": "session/list",
                "payload": ["args": ["_request": [:]]]
            ])
            var (data, response) = try await session.data(for: request)
            if (response as? HTTPURLResponse)?.statusCode == 401 {
                let (_, authentication) = try await session.data(from: url)
                if (authentication as? HTTPURLResponse)?.statusCode == 401 {
                    throw RemoteError.pairingExpired
                }
                guard (authentication as? HTTPURLResponse)?.statusCode == 200 else {
                    throw RemoteError.unavailable
                }
                (data, response) = try await session.data(for: request)
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw RemoteError.unavailable
            }
            let decoded = try JSONDecoder().decode(SessionListResponse.self, from: data)
            guard decoded.result.ok, let value = decoded.result.value else {
                throw RemoteError.server(decoded.result.error?.message ?? "请求失败")
            }
            guard loadToken == token, fundsOrigin == computer.id else { return false }
            items = value.items.filter { $0.cwd != nil }
            if #available(iOS 16.1, *) {
                let digests = items.map { item in
                    MobileLiveActivityFormatting.SessionEntry(
                        sessionId: item.sessionId,
                        title: item.title,
                        project: item.project,
                        running: item.running,
                        updatedAt: item.updatedAt)
                }
                MobileLiveActivity.syncHostSessions(computerName: computer.name, sessions: digests)
            }
            error = nil
            consecutiveFailures = 0
            transportUnreachable = false
            lastConnectedAt = .now
            if let baseline = try? await readWorkspaces(session: session, origin: origin) {
                workspaces = baseline.items
                pinnedSessionIds = baseline.pinnedSessionIds
            }
            if MobileResumePolicy.shouldRefreshComposer(lastRefreshedAt: composerRefreshedAt, quietly: quietly,
                                                        hasModels: !models.isEmpty) {
                composerRefreshedAt = .now
                await loadComposerSettings(session: session, origin: origin, computerID: computer.id)
            }
            return true
        } catch {
            transportUnreachable = MobileFailover.isRouteFailure(error)
            guard loadToken == token, fundsOrigin == computer.id else { return false }
            consecutiveFailures += 1
            if !quietly || consecutiveFailures >= 2 {
                lastConnectedAt = nil
                self.error = "无法读取这台电脑的对话：\(error.localizedDescription)"
            }
            return false
        }
    }

    /// Runs one Remote action against the paired Host with the stored pairing cookie.
    /// - Parameters:
    ///   - method: Remote endpoint, such as `session/rename`.
    ///   - arguments: endpoint arguments.
    ///   - computer: paired computer whose active route is dialed.
    /// - Returns: the endpoint value.
    private func perform(_ method: String, arguments: [String: Any], computer: SavedComputer) async throws -> Any {
        guard let origin = URL(string: computer.origin), let pairing = URL(string: computer.connectionURL) else {
            throw RemoteError.unavailable
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        let cookies = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
        for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
            configuration.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            return try await rpcValue(session: session, origin: origin, method: method, args: arguments)
        } catch {
            // The pairing cookie may have expired; renew it once and replay the action.
            var pairingRequest = URLRequest(url: pairing)
            pairingRequest.timeoutInterval = 8
            let (_, authentication) = try await session.data(for: pairingRequest)
            guard (authentication as? HTTPURLResponse)?.statusCode == 200 else { throw error }
            return try await rpcValue(session: session, origin: origin, method: method, args: arguments)
        }
    }

    /// Renames one conversation and refreshes the list.
    /// - Parameters:
    ///   - item: conversation to rename.
    ///   - title: new title; surrounding whitespace is ignored.
    ///   - computer: paired computer.
    /// - Returns: an error message, or nil when the Host accepted the title.
    func rename(_ item: RemoteSession, to title: String, computer: SavedComputer) async -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { return "对话名称需为 1–120 个字符" }
        do {
            _ = try await perform("session/rename", arguments: ["request": [
                "sessionId": item.sessionId, "title": trimmed,
            ]], computer: computer)
            await load(computer: computer)
            return nil
        } catch {
            return "重命名失败，请重试"
        }
    }

    /// Pins or unpins one conversation and adopts the Host's pinned order.
    /// - Parameters:
    ///   - item: conversation to change.
    ///   - pinned: whether it should be pinned.
    ///   - computer: paired computer.
    /// - Returns: an error message, or nil on success.
    func setPinned(_ item: RemoteSession, pinned: Bool, computer: SavedComputer) async -> String? {
        do {
            let value = try await perform(pinned ? "workspace/pinSession" : "workspace/unpinSession",
                                          arguments: ["request": ["sessionId": item.sessionId]], computer: computer)
            if let value = value as? [String: Any], let ids = value["pinnedSessionIds"] as? [String] {
                pinnedSessionIds = ids
            } else {
                await load(computer: computer)
            }
            return nil
        } catch {
            return pinned ? "置顶失败，请重试" : "取消置顶失败，请重试"
        }
    }

    /// Archives one conversation, optionally stopping its running turn first.
    /// - Parameters:
    ///   - item: conversation to archive.
    ///   - stopActivity: whether the Host should stop a running turn.
    ///   - computer: paired computer.
    /// - Returns: an error message, or nil on success.
    func archive(_ item: RemoteSession, stopActivity: Bool, computer: SavedComputer) async -> String? {
        do {
            var request: [String: Any] = ["sessionId": item.sessionId]
            if stopActivity { request["stopActivity"] = true }
            _ = try await perform("workspace/archiveSession", arguments: ["request": request], computer: computer)
            await load(computer: computer)
            return nil
        } catch {
            return "归档失败，请重试"
        }
    }

    private func loadComposerSettings(session: URLSession, origin: URL, computerID: String) async {
        let modelCatalog: [String: Any]?
        if let catalog = try? await rpc(session: session, origin: origin, method: "models/catalog", args: [:]) {
            modelCatalog = catalog
        } else {
            modelCatalog = try? await rpc(session: session, origin: origin, method: "session/modelCatalog", args: [:])
        }
        if let catalog = modelCatalog {
            applyModelCatalog(catalog)
        }
        if let permCatalog = try? await rpc(session: session, origin: origin,
                                            method: "permissionPresets/catalog", args: [:]) {
            applyPermissionCatalog(permCatalog)
        }
        let revision = UUID()
        balanceRevision = revision
        let model = MobileModelPreference.read(computerID: computerID) ?? defaultModel
        let provider = model?.split(separator: "/").first.map(String.init)
        let value = await MobileBalanceSnapshot.load(provider: provider) { method, args in
            try await self.rpcValue(session: session, origin: origin, method: method, args: args)
        }
        guard revision == balanceRevision, fundsOrigin == computerID else { return }
        funds = value
    }

    /// Refreshes only the balance snapshot for the selected model provider without reloading all sessions.
    /// - Parameters:
    ///   - computer: paired computer to query.
    ///   - provider: model provider id whose balance should be queried.
    func refreshBalances(computer: SavedComputer, provider: String?) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-sessions") { return }
        #endif
        guard let origin = URL(string: computer.origin),
              let pairing = URL(string: computer.connectionURL) else { return }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        let cookies = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
        for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
            configuration.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let revision = UUID()
        balanceRevision = revision
        var value = await MobileBalanceSnapshot.load(provider: provider) { method, args in
            try await self.rpcValue(session: session, origin: origin, method: method, args: args)
        }
        if value.account == nil && value.providers.isEmpty {
            var pairingRequest = URLRequest(url: pairing)
            pairingRequest.timeoutInterval = 8
            if let (_, response) = try? await session.data(for: pairingRequest),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                value = await MobileBalanceSnapshot.load(provider: provider) { method, args in
                    try await self.rpcValue(session: session, origin: origin, method: method, args: args)
                }
            }
        }
        guard revision == balanceRevision, fundsOrigin == computer.id else { return }
        funds = value
    }

    private func applyPermissionCatalog(_ catalog: [String: Any]) {
        let parsed = (catalog["options"] as? [[String: Any]] ?? []).compactMap { item -> HomePermission? in
            guard let id = item["value"] as? String else { return nil }
            let labels: [String: (String, String)] = [
                "read-only": ("仅可查看", "只能读取，不允许修改文件"),
                "workspace-write": ("工作区内修改", "可修改工作区文件，超出范围需确认"),
                "danger-full-access": ("完全权限", "可访问整台电脑，不再逐项请求批准"),
                "auto": ("自动审核", "由模型审核工具操作，部分操作仍需你确认")
            ]
            let display = labels[id]
            return HomePermission(id: id, name: display?.0 ?? (item["name"] as? String ?? id),
                                  description: display?.1 ?? (item["description"] as? String ?? ""))
        }
        if !parsed.isEmpty { permissions = parsed }
    }

    private func applyModelCatalog(_ catalog: [String: Any]) {
        models = MobileModelCatalog.models(from: catalog).map { model in
            ComposerModel(provider: model.provider, model: model.model, name: model.name,
                          efforts: model.efforts, defaultEffort: model.defaultEffort)
        }
        if let fallback = MobileModelCatalog.defaultRoute(from: catalog) {
            defaultModel = fallback
        }
    }

    private static func formatBalance(_ amount: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return "¥\(formatter.string(from: NSDecimalNumber(decimal: amount)) ?? "0.00")"
    }

    private func readWorkspaces(session: URLSession, origin: URL) async throws -> WorkspaceBaseline {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw RemoteError.unavailable
        }
        components.scheme = MobileConnectionAddress.webSocketScheme(for: origin)
        components.path = "/api/remote.mux"
        guard let socketURL = components.url else { throw RemoteError.unavailable }
        var request = URLRequest(url: socketURL)
        let cookies = session.configuration.httpCookieStorage?.cookies(for: origin) ?? []
        request.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                         forHTTPHeaderField: "Cookie")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        let streamId = UUID().uuidString
        let opening = try JSONSerialization.data(withJSONObject: [
            "type": "open", "streamId": streamId, "endpoint": "workspace/follow",
            "payload": ["args": [:]]
        ])
        guard let text = String(data: opening, encoding: .utf8) else { throw RemoteError.unavailable }
        try await socket.send(.string(text))
        for _ in 0..<4 {
            let message = try await socket.receive()
            let data: Data
            switch message {
            case .string(let text): data = Data(text.utf8)
            case .data(let bytes): data = bytes
            @unknown default: continue
            }
            let frame = try JSONDecoder().decode(WorkspaceFrame.self, from: data)
            if frame.streamId == streamId, frame.type == "item",
               frame.value?.type == "baseline", let baseline = frame.value?.value {
                return baseline
            }
        }
        throw RemoteError.unavailable
    }

    /// Creates or resumes the draft Session and submits its saved first message.
    func start(_ submission: MobilePendingSubmission, computer: SavedComputer, cwd: String?,
               permission: String?, model: ComposerModel?, effort: String?, existingSessionID: String?,
               onCreated: (String) throws -> Void,
               beforeDelivery: () throws -> Void) async -> (RemoteSession?, MobileSendOutcome) {
        guard !starting, let origin = URL(string: computer.origin),
              let pairing = URL(string: computer.connectionURL) else { return (nil, .notSent) }
        starting = true
        startError = nil
        defer { starting = false }
        var creating = false
        var attempt = submission
        attempt.awaitingReceipt = false
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--dsh-mobile-test-sessions"),
           let index = arguments.firstIndex(of: "--dsh-mobile-test-start"),
           arguments.indices.contains(index + 1), arguments[index + 1] == "success" {
            let id = existingSessionID ?? submission.requestId
            guard (try? onCreated(id)) != nil else { return (nil, .notSent) }
            return (RemoteSession(sessionId: id, cwd: cwd, running: false,
                                 updatedAt: Date().timeIntervalSince1970 * 1000,
                                 projections: nil, draftTitle: "新对话测试"), .accepted)
        }
        if arguments.contains("--dsh-mobile-test-sessions"),
           let index = arguments.firstIndex(of: "--dsh-mobile-test-start"),
           arguments.indices.contains(index + 1), arguments[index + 1] == "delayed-failure" {
            try? await Task.sleep(for: .seconds(2))
            startError = "无法开始对话，请重试"
            return (nil, .notSent)
        }
        #endif
        do {
            let configuration = URLSessionConfiguration.default
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpShouldSetCookies = true
            let cookies = await withCheckedContinuation { continuation in
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                    continuation.resume(returning: $0)
                }
            }
            for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
                configuration.httpCookieStorage?.setCookie(cookie)
            }
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var pairingRequest = URLRequest(url: pairing)
            pairingRequest.timeoutInterval = 8
            let (_, response) = try await session.data(for: pairingRequest)
            if (response as? HTTPURLResponse)?.statusCode == 401 { throw RemoteError.pairingExpired }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RemoteError.unavailable }
            let workspaceId = workspaces.first(where: { $0.path == cwd })?.workspaceId
            var createRequest: [String: Any] = workspaceId.map { ["workspaceId": $0] }
                ?? cwd.map { ["cwd": $0] } ?? [:]
            let sessionId: String
            if let existingSessionID {
                sessionId = existingSessionID
            } else {
                createRequest["sessionId"] = submission.requestId
                creating = true
                let created = try await MobileComposerTransport(session: session, origin: origin)
                    .call("session/create", args: ["request": createRequest], timeout: 30)
                guard let result = created as? [String: Any], let id = result["sessionId"] as? String else {
                    throw RemoteError.unavailable
                }
                sessionId = id
                try onCreated(id)
                creating = false
            }
            if !submission.awaitingReceipt, let model {
                var selection: [String: Any] = ["sessionId": sessionId,
                                                "provider": model.provider, "model": model.model]
                if let effort { selection["reasoningEffort"] = effort }
                _ = try await rpc(session: session, origin: origin, method: "session/selectModel",
                                  args: ["request": selection])
            }
            if !submission.awaitingReceipt, let permission {
                let result = try await rpc(session: session, origin: origin,
                                           method: "commands/execute", args: [
                                            "agentId": sessionId, "line": "/permission \(permission)",
                                            "submittedAttachments": []
                                           ])
                guard let command = result["result"] as? [String: Any],
                      command["kind"] as? String == "success" else { throw RemoteError.unavailable }
            }
            try await MobileComposerTransport(session: session, origin: origin)
                .submit(text: submission.trimmedText, attachments: submission.attachments,
                        mode: submission.mode, sessionId: sessionId, requestId: submission.requestId) {
                    try beforeDelivery()
                    attempt.awaitingReceipt = true
                }
            error = nil
            if let model { MobileModelPreference.save(model.id, effort: effort, computerID: computer.id) }
            let text = submission.trimmedText
            return (RemoteSession(sessionId: sessionId, cwd: cwd,
                                  running: true, updatedAt: Date().timeIntervalSince1970 * 1000,
                                  projections: nil, draftTitle: text.isEmpty ? "新对话" : String(text.prefix(40))),
                    .accepted)
        } catch {
            if attempt.isUnconfirmed(after: error) { return (nil, .unconfirmed) }
            if creating {
                if case MobileComposerFailure.hostRejected(let code, _, _) = error,
                   !code.hasPrefix("gateway/") {
                    startError = "无法创建对话：\(error.localizedDescription)"
                    return (nil, .notSent)
                }
                return (nil, .unconfirmed)
            }
            if case RemoteError.pairingExpired = error {
                startError = "配对已过期，请从电脑重新扫码连接"
            } else if let failure = error as? MobileComposerFailure {
                startError = "草稿与附件已保留：\(failure.localizedDescription)"
            } else {
                startError = "无法开始对话，请重试"
            }
            return (nil, attempt.awaitingReceipt ? .rejected : .notSent)
        }
    }

    func listDirectories(computer: SavedComputer, path: String? = nil) async throws -> RemoteDirectoryListing {
        let (session, origin) = try await directorySession(computer: computer)
        defer { session.invalidateAndCancel() }
        let value = try await rpc(session: session, origin: origin,
                                  method: "directoryPicker/list", args: path.map { ["path": $0] } ?? [:])
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(RemoteDirectoryListing.self, from: data)
    }

    func addDirectory(computer: SavedComputer, path: String) async throws -> String {
        let (session, origin) = try await directorySession(computer: computer)
        defer { session.invalidateAndCancel() }
        let value = try await rpc(session: session, origin: origin,
                                  method: "workspace/create", args: ["request": ["path": path]])
        guard let workspace = value["workspace"] as? [String: Any],
              let selectedPath = workspace["path"] as? String,
              let title = workspace["title"] as? String,
              let workspaceId = workspace["workspaceId"] as? String else { throw RemoteError.unavailable }
        if !workspaces.contains(where: { $0.path == selectedPath }) {
            workspaces.append(RemoteWorkspace(path: selectedPath, title: title, sessionIds: [],
                                              workspaceId: workspaceId))
        }
        return selectedPath
    }

    func createDirectory(computer: SavedComputer, parent: String, name: String) async throws -> String {
        let segment = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !segment.isEmpty, segment != ".", segment != "..",
              !segment.contains("/"), !segment.contains("\\") else {
            throw RemoteError.server("文件夹名称只能是一段名称")
        }
        let (session, origin) = try await directorySession(computer: computer)
        defer { session.invalidateAndCancel() }
        guard let path = try await rpcValue(session: session, origin: origin,
                                            method: "directoryPicker/createDirectory",
                                            args: ["path": parent, "name": segment]) as? String else {
            throw RemoteError.unavailable
        }
        return path
    }

    private func directorySession(computer: SavedComputer) async throws -> (URLSession, URL) {
        guard let origin = URL(string: computer.origin), let pairing = URL(string: computer.connectionURL) else {
            throw RemoteError.unavailable
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        let session = URLSession(configuration: configuration)
        do {
            let (_, response) = try await session.data(from: pairing)
            if (response as? HTTPURLResponse)?.statusCode == 401 { throw RemoteError.pairingExpired }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RemoteError.unavailable }
            return (session, origin)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private func rpc(session: URLSession, origin: URL, method: String,
                     args: [String: Any]) async throws -> [String: Any] {
        guard let value = try await rpcValue(session: session, origin: origin, method: method,
                                              args: args) as? [String: Any] else {
            throw RemoteError.unavailable
        }
        return value
    }

    private func rpcValue(session: URLSession, origin: URL, method: String,
                          args: [String: Any]) async throws -> Any {
        var request = URLRequest(url: origin.appendingPathComponent("api/\(method)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "type": "client-request", "rpcId": UUID().uuidString,
            "method": method, "payload": ["args": args]
        ])
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = body["result"] as? [String: Any], result["ok"] as? Bool == true,
              let value = result["value"] else { throw RemoteError.unavailable }
        return value
    }

    private enum RemoteError: LocalizedError {
        case unavailable
        case pairingExpired
        case server(String)
        var errorDescription: String? {
            switch self {
            case .unavailable: return "连接已失效或服务器不可用"
            case .pairingExpired: return "配对已过期，请从电脑重新扫码连接"
            case .server(let message): return message
            }
        }
    }
}

struct RemoteHomeView: View {
    private enum SortMode: String {
        case priority
        case project
        case recent
    }

    private enum PendingSettingsSheet {
        case connect
        case fullWorkspace
    }

    @ObservedObject var connection: MobileConnection
    let computer: SavedComputer
    var notificationDestination: MobileNotificationDestination? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var sessions = RemoteSessions()
    @State private var openedNotification = false
    @State private var showingComputers = false
    @State private var showingSettings = false
    @State private var pendingSettingsSheet: PendingSettingsSheet?
    @State private var confirmingDisconnectAll = false
    @State private var notificationDeniedNotice = false
    @AppStorage(MobileNotifications.enabledKey) private var notificationsEnabled = false
    @State private var showingSearch = false
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var runningOnly = false
    @State private var selectedSession: RemoteSession?
    @State private var showingWorkspace = false
    /// Set when the conversation's new-draft button asks for a fresh composer after it closes.
    @State private var pendingNewConversation = false
    /// Project preselected when opening the new-conversation composer from a project folder row.
    @State private var newConversationWorkspace: String?
    /// Project groups the reader folded on this visit.
    @State private var collapsedProjects: Set<String> = []
    @State private var renamingSession: RemoteSession?
    @State private var renameDraft = ""
    @FocusState private var renameFocused: Bool
    @State private var archivingSession: RemoteSession?
    @State private var sessionActionMessage: String?
    @State private var toastMessage: String?
    @State private var showingNewConversation = false
    @State private var showingFullWorkspace = false
    @State private var showingTopMenu = false
    @State private var showingConnect = false
    @AppStorage(MobilePreferences.homeSortModeKey) private var sortModeRaw = SortMode.project.rawValue
    @AppStorage(MobilePreferences.homeRecentFirstKey) private var recentFirst = false
    @AppStorage(MobilePreferences.showContextUsageKey) private var showContextUsage = false
    @AppStorage(MobilePreferences.followUpDeliveryKey) private var followUpDelivery = MobilePromptDelivery.queue.rawValue
    @AppStorage(MobilePreferences.voiceEngineKey) private var voiceEngineRaw = MobileVoiceEngine.auto.rawValue

    private var sortMode: SortMode {
        SortMode(rawValue: sortModeRaw) ?? .project
    }

    private func setSortMode(_ mode: SortMode) {
        sortModeRaw = mode.rawValue
        MobileHaptics.selection()
    }

    private var runningCount: Int {
        sessions.items.filter(\.running).count
    }

    private var visibleSessions: [RemoteSession] {
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = sessions.items.filter { item in
            if runningOnly && !item.running { return false }
            return trimmed.isEmpty ||
                item.title.localizedCaseInsensitiveContains(trimmed) ||
                item.project.localizedCaseInsensitiveContains(trimmed)
        }
        switch sortMode {
        case .project:
            return recentFirst ? filtered.sorted { $0.updatedAt > $1.updatedAt } : filtered
        case .recent:
            return filtered.sorted { $0.updatedAt > $1.updatedAt }
        case .priority:
            return filtered.sorted {
                if $0.running != $1.running { return $0.running }
                return $0.updatedAt > $1.updatedAt
            }
        }
    }

    private var projects: [String] {
        guard sortMode == .project else { return [] }
        let pinnedIDs = Set(sessions.pinnedSessionIds)
        var seen = Set<String>()
        return visibleSessions.compactMap { item in
            guard !pinnedIDs.contains(item.id), let cwd = item.cwd else { return nil }
            return seen.insert(cwd).inserted ? cwd : nil
        }
    }

    private var pinned: [RemoteSession] {
        sessions.pinnedSessionIds.compactMap { id in visibleSessions.first(where: { $0.id == id }) }
    }

    private func projectTitle(_ path: String) -> String {
        sessions.workspaces.first(where: { $0.path == path })?.title
            ?? URL(fileURLWithPath: path).lastPathComponent
    }

    private func open(_ item: RemoteSession) {
        selectedSession = item
        showingWorkspace = true
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        MobileHaptics.selection()
                        withAnimation(.snappy(duration: 0.2)) { showingTopMenu.toggle() }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 17, weight: .medium))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .mobileGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开顶部菜单")
                    Spacer(minLength: 4)
                    Button {
                        MobileHaptics.selection()
                        showingComputers = true
                    } label: {
                        VStack(spacing: 2) {
                            HStack(spacing: 4) {
                                Text("远程").font(.subheadline.weight(.semibold))
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                            }
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(sessions.lastConnectedAt != nil ? Color.green
                                          : (sessions.loading ? Color.accentColor : Color.orange))
                                    .frame(width: 6, height: 6)
                                Text("\(computer.name)\(computer.usingFallback ? " · 中继" : "")")
                                    .lineLimit(1)
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 4)
                    Button {
                        MobileHaptics.selection()
                        withAnimation(.snappy(duration: 0.2)) { showingSearch.toggle() }
                    } label: {
                        Image(systemName: showingSearch ? "xmark" : "magnifyingglass")
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .mobileGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showingSearch ? "关闭搜索" : "搜索")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                if connection.connectedComputers.count > 1 {
                    computerShortcuts
                        .padding(.bottom, 4)
                }
                if runningCount > 0 || runningOnly {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { runningOnly.toggle() }
                            MobileHaptics.selection()
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(runningOnly ? Color.white : Color.green)
                                    .frame(width: 7, height: 7)
                                Text(runningOnly ? "仅看运行中（\(runningCount)）" : "运行中 \(runningCount)")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                if runningOnly {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                }
                            }
                            .padding(.horizontal, 13)
                            .frame(minHeight: 36)
                            .foregroundStyle(runningOnly ? Color.white : Color.primary)
                            .background(runningOnly ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground),
                                        in: Capsule())
                            .overlay(
                                Capsule().stroke(runningOnly ? Color.clear : Color.primary.opacity(0.06), lineWidth: 0.5)
                            )
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(MobilePressedButtonStyle())
                        .accessibilityLabel(runningOnly ? "取消仅看运行中筛选" : "仅查看 \(runningCount) 个运行中的对话")
                        .accessibilityIdentifier("homeRunningFilter")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if showingSearch {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("搜索项目或对话", text: $search)
                                    .font(.subheadline)
                                    .focused($searchFocused)
                                    .submitLabel(.search)
                                if !search.isEmpty {
                                    Button {
                                        search = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("清空搜索")
                                }
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, search.isEmpty ? 12 : 2)
                            .frame(minHeight: 44)
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Button("取消") {
                                withAnimation(.snappy(duration: 0.2)) { showingSearch = false }
                                searchFocused = false
                            }
                            .font(.subheadline)
                            .frame(minHeight: 44)
                        }
                        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("找到 \(visibleSessions.count) 条对话")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.leading, 6)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let connectionError = connection.error {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(connectionError).font(.caption).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Button {
                                    withAnimation(.snappy(duration: 0.18)) { connection.error = nil }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("关闭提示")
                            }
                            .padding(.leading, 14)
                            .padding(.trailing, 4)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        if sessions.loading && sessions.items.isEmpty {
                            homeLoadingSkeleton
                        } else if let error = sessions.error, sessions.items.isEmpty {
                            emptyState(error, symbol: "wifi.exclamationmark")
                            Button("重试") { Task { await loadSessions() } }
                                .buttonStyle(.borderedProminent)
                                .frame(maxWidth: .infinity)
                        } else if visibleSessions.isEmpty {
                            let hasQuery = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            emptyState(runningOnly ? "当前没有运行中的对话" : (hasQuery ? "没有匹配的对话" : "暂无对话"),
                                       symbol: hasQuery ? "magnifyingglass" : "bubble.left")
                            if runningOnly {
                                Button("显示全部对话") {
                                    withAnimation(.snappy(duration: 0.2)) { runningOnly = false }
                                }
                                .buttonStyle(.bordered)
                                .frame(maxWidth: .infinity)
                            } else if hasQuery {
                                Button("清空搜索") {
                                    search = ""
                                }
                                .buttonStyle(.bordered)
                                .frame(maxWidth: .infinity)
                            } else {
                                Button {
                                    showingNewConversation = true
                                } label: {
                                    Label("开始新对话", systemImage: "square.and.pencil")
                                }
                                .buttonStyle(.borderedProminent)
                                .frame(maxWidth: .infinity)
                            }
                        }
                        if let error = sessions.error, !sessions.items.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Text(error).font(.caption).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await loadSessions() } }
                                    .font(.caption.weight(.semibold))
                                    .frame(minHeight: 44)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        if !pinned.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                sectionHeading("置顶")
                                VStack(spacing: 0) {
                                    ForEach(Array(pinned.enumerated()), id: \.element.id) { index, item in
                                        sessionRow(item)
                                            .padding(.horizontal, 14)
                                        if index < pinned.count - 1 {
                                            Divider().padding(.leading, 14)
                                        }
                                    }
                                }
                                .background(Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                        if !projects.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                sectionHeading("项目")
                                ForEach(projects, id: \.self) { project in
                                    let projectSessions = visibleSessions.filter {
                                        $0.cwd == project && !sessions.pinnedSessionIds.contains($0.id)
                                    }
                                    let projectRunning = projectSessions.filter(\.running).count
                                    let collapsed = collapsedProjects.contains(project)
                                    VStack(spacing: 0) {
                                        HStack(spacing: 8) {
                                            Button {
                                                withAnimation(.snappy(duration: 0.22)) {
                                                    if collapsed {
                                                        collapsedProjects.remove(project)
                                                    } else {
                                                        collapsedProjects.insert(project)
                                                    }
                                                }
                                                MobileProjectCollapseStore.save(collapsedProjects, computerID: computer.id)
                                                MobileHaptics.selection()
                                            } label: {
                                                HStack(spacing: 8) {
                                                    Image(systemName: collapsed ? "folder" : "folder.fill")
                                                        .font(.subheadline)
                                                        .foregroundStyle(Color.accentColor.opacity(0.88))
                                                    Text(projectTitle(project))
                                                        .font(.subheadline.weight(.semibold))
                                                        .lineLimit(1)
                                                    Text("\(projectSessions.count)")
                                                        .font(.caption2.monospacedDigit().weight(.medium))
                                                        .foregroundStyle(.secondary)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                                    if collapsed && projectRunning > 0 {
                                                        HStack(spacing: 4) {
                                                            Circle().fill(.green).frame(width: 6, height: 6)
                                                            Text("\(projectRunning) 运行中")
                                                                .font(.caption2.monospacedDigit())
                                                                .foregroundStyle(.secondary)
                                                        }
                                                    }
                                                    Spacer(minLength: 4)
                                                    Image(systemName: "chevron.down")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(.tertiary)
                                                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                                                }
                                                .frame(minHeight: 46)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.995))
                                            .accessibilityLabel(collapsed
                                                ? "展开\(projectTitle(project))，共 \(projectSessions.count) 条对话"
                                                : "折叠\(projectTitle(project))，共 \(projectSessions.count) 条对话")
                                            .accessibilityValue(collapsed ? "已折叠" : "已展开")
                                            Button {
                                                MobileHaptics.selection()
                                                newConversationWorkspace = project
                                                showingNewConversation = true
                                            } label: {
                                                Image(systemName: "square.and.pencil")
                                                    .font(.subheadline).foregroundStyle(.secondary)
                                                    .frame(width: 44, height: 44)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(MobilePressedButtonStyle())
                                            .accessibilityLabel("在\(projectTitle(project))新建对话")
                                        }
                                        .padding(.leading, 14)
                                        .padding(.trailing, 4)
                                        if !collapsed && !projectSessions.isEmpty {
                                            Divider().padding(.leading, 14)
                                            ForEach(Array(projectSessions.enumerated()), id: \.element.id) { index, item in
                                                sessionRow(item)
                                                    .padding(.horizontal, 14)
                                                if index < projectSessions.count - 1 {
                                                    Divider().padding(.leading, 14)
                                                }
                                            }
                                        }
                                    }
                                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                            }
                        }
                        if sortMode != .project, !visibleSessions.isEmpty {
                            let unpinned = visibleSessions.filter { !sessions.pinnedSessionIds.contains($0.id) }
                            if !unpinned.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    sectionHeading(sortMode == .priority ? "优先级" : "最近")
                                    VStack(spacing: 0) {
                                        ForEach(Array(unpinned.enumerated()), id: \.element.id) { index, item in
                                            sessionRow(item)
                                                .padding(.horizontal, 14)
                                            if index < unpinned.count - 1 {
                                                Divider().padding(.leading, 14)
                                            }
                                        }
                                    }
                                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await loadSessions() }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    homeComposer
                }
            }
            .animation(.snappy(duration: 0.2), value: runningCount > 0 || runningOnly)
            .background(Color(uiColor: .systemGroupedBackground))
            .mobileToast($toastMessage, topPadding: 64)
            .overlay {
                if showingTopMenu {
                    GeometryReader { geometry in
                        ZStack(alignment: .topLeading) {
                            Color.black.opacity(0.14).ignoresSafeArea()
                                .onTapGesture {
                                    withAnimation(.snappy(duration: 0.2)) { showingTopMenu = false }
                                }
                                .accessibilityLabel("关闭顶部菜单")
                                .accessibilityAddTraits(.isButton)
                            topMenu
                                .frame(width: min(286, geometry.size.width - 36))
                                .padding(.leading, 16)
                                .padding(.top, 58)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: showingTopMenu)
            .toolbar(.hidden, for: .navigationBar)
            .task(id: computer.connectionURL) {
                collapsedProjects = MobileProjectCollapseStore.load(computerID: computer.id)
                if computer.usingFallback {
                    _ = await connection.restorePreferredRouteIfReachable(computer)
                }
                await loadSessions()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    if Task.isCancelled { break }
                    if computer.usingFallback,
                       await connection.restorePreferredRouteIfReachable(computer) != nil { continue }
                    await loadSessions(quietly: true)
                }
            }
            .sheet(isPresented: $showingComputers) { computerSheet }
            .sheet(isPresented: $showingSettings, onDismiss: {
                guard let next = pendingSettingsSheet else { return }
                pendingSettingsSheet = nil
                switch next {
                case .connect: showingConnect = true
                case .fullWorkspace: showingFullWorkspace = true
                }
            }) { settingsSheet }
            .sheet(isPresented: $showingConnect) { ConnectView(connection: connection) }
            .sheet(item: $renamingSession) { target in
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                NavigationStack {
                    Form {
                        Section {
                            TextField("对话名称", text: $renameDraft)
                                .focused($renameFocused)
                                .submitLabel(.done)
                                .onSubmit { submitHomeRename(target) }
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
                            Button("取消") { renamingSession = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") { submitHomeRename(target) }
                                .disabled(trimmed.isEmpty || trimmed.count > 120)
                        }
                    }
                    .onAppear { renameFocused = true }
                }
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
            }
            .confirmationDialog("归档这个对话？", isPresented: Binding(
                get: { archivingSession != nil },
                set: { if !$0 { archivingSession = nil } }
            ), titleVisibility: .visible) {
                if let target = archivingSession {
                    if target.running {
                        // The Host refuses to archive active work unless the stop is requested with it.
                        Button("归档并停止运行中的任务", role: .destructive) {
                            archivingSession = nil
                            archiveSession(target, stopActivity: true)
                        }
                    } else {
                        Button("归档", role: .destructive) {
                            archivingSession = nil
                            archiveSession(target, stopActivity: false)
                        }
                    }
                }
                Button("取消", role: .cancel) { archivingSession = nil }
            } message: {
                Text("归档后从 iPhone 列表隐藏，可在电脑端恢复；不会删除历史。")
            }
            .alert("提示", isPresented: Binding(
                get: { sessionActionMessage != nil },
                set: { if !$0 { sessionActionMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(sessionActionMessage ?? "")
            }
            .sheet(isPresented: $showingFullWorkspace) {
                if let url = URL(string: computer.connectionURL) {
                    DshWebView(url: url, onUnauthorized: connection.expireActive)
                }
            }
            .navigationDestination(isPresented: $showingWorkspace) {
                if let selected = selectedSession {
                    RemoteChatView(connection: connection, computer: computer, sessionId: selected.sessionId,
                                   title: selected.title, project: selected.project,
                                   onUnauthorized: connection.expireActive,
                                   onNewConversation: { pendingNewConversation = true })
                        .id(selected.sessionId)
                }
            }
            .navigationDestination(isPresented: $showingNewConversation) {
                RemoteNewConversationView(connection: connection, computer: computer,
                                          sessions: sessions, initialWorkspace: newConversationWorkspace)
            }
            .onChange(of: showingNewConversation) { visible in
                if !visible {
                    newConversationWorkspace = nil
                    Task { await loadSessions() }
                }
            }
            // Returning from the background checks the preferred LAN route and reloads the list immediately.
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    Task {
                        if computer.usingFallback {
                            _ = await connection.restorePreferredRouteIfReachable(computer)
                        }
                        await loadSessions(quietly: true)
                    }
                }
            }
            .onAppear { openNotificationSessionIfNeeded() }
            // A hidden search must not keep filtering the list after its field closes.
            .onChange(of: showingSearch) { visible in
                if visible {
                    searchFocused = true
                } else {
                    searchFocused = false
                    search = ""
                }
            }
            // The conversation's new-draft button closes the conversation first, then
            // opens a fresh composer with the previous draft restored by its own store.
            .onChange(of: showingWorkspace) { visible in
                if !visible {
                    Task { await loadSessions(quietly: true) }
                }
                guard !visible, pendingNewConversation else { return }
                pendingNewConversation = false
                // Push the composer after the pop settles so the navigation stack keeps both requests.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    showingNewConversation = true
                }
            }
        }
    }

    private var computerShortcuts: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(connection.connectedComputers) { item in
                        let selected = item.id == computer.id
                        Button {
                            if !selected {
                                MobileHaptics.selection()
                                connection.select(item.id)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "desktopcomputer")
                                    .font(.caption.weight(.medium))
                                Text(item.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 200)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                }
                            }
                            .font(.subheadline.weight(selected ? .medium : .regular))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 38)
                            .background(selected ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground),
                                        in: Capsule())
                            .overlay(
                                Capsule().stroke(selected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 0.5)
                            )
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(MobilePressedButtonStyle())
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                        .accessibilityIdentifier("computerShortcut-\(item.id)")
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { proxy.scrollTo(computer.id, anchor: .center) }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
            .padding(.top, 6)
    }

    private var homeLoadingSkeleton: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 12) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(uiColor: .secondarySystemFill))
                        .frame(width: 130, height: 15)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .frame(height: 14)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .frame(width: 210, height: 14)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .mobileSkeletonShimmer(true)
            }
        }
        .padding(.top, 12)
        .accessibilityLabel("正在读取 \(computer.name) 的对话")
    }

    private var topMenu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                topMenuRow("优先级", symbol: "bell", selected: sortMode == .priority) {
                    setSortMode(.priority)
                }
                topMenuRow("按项目", symbol: "folder", selected: sortMode == .project) {
                    setSortMode(.project)
                }
                topMenuRow("按时间倒序排列", symbol: "clock.arrow.circlepath", selected: sortMode == .recent) {
                    setSortMode(.recent)
                }
                Divider().padding(.vertical, 6)
                topMenuRow("项目内按最近排序", symbol: "arrow.up.arrow.down", selected: recentFirst) {
                    recentFirst.toggle()
                    MobileHaptics.selection()
                }
                .disabled(sortMode != .project)
                .opacity(sortMode == .project ? 1 : 0.45)
                Divider().padding(.vertical, 6)
                Text("管理")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 28).padding(.bottom, 4)
                topMenuRow("添加连接", symbol: "link") { showingConnect = true }
                topMenuRow("设置", symbol: "gearshape") { showingSettings = true }
                Divider().padding(.vertical, 6)
                Text("可用余额")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 28).padding(.bottom, 2)
                Text(sessions.balance ?? "—")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .padding(.leading, 28)
                    .frame(minHeight: 36)
            }
            .padding(12)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: 480)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
    }

    private func topMenuRow(_ title: String, symbol: String, selected: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) { showingTopMenu = false }
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14)
                    .opacity(selected ? 1 : 0)
                Image(systemName: symbol)
                    .font(.subheadline)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 20)
                Text(title)
                    .font(.subheadline.weight(selected ? .medium : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
    }

    private func sessionRow(_ item: RemoteSession) -> some View {
        let relative = MobileRelativeTime.label(updatedAtMs: item.updatedAt)
        return Button {
            MobileHaptics.selection()
            open(item)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if isPinned(item) {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor.opacity(0.85))
                        }
                        Text(item.title)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    }
                    if showsProjectContext(item) {
                        Text("\(item.project) · \(computer.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if item.running {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("运行中")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                    .accessibilityLabel("正在运行")
                } else if let relative {
                    Text(relative)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.vertical, 9)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
        .accessibilityLabel("\(item.title)，项目 \(item.project)\(item.running ? "，正在运行" : relative.map { "，\($0)" } ?? "")")
        .contextMenu {
            Button {
                beginRename(item)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button {
                Task { await togglePinned(item) }
            } label: {
                Label(isPinned(item) ? "取消置顶" : "置顶", systemImage: isPinned(item) ? "pin.slash" : "pin")
            }
            Button {
                UIPasteboard.general.string = item.sessionId
                MobileHaptics.impact(.light)
                toastMessage = "已复制会话 ID"
            } label: {
                Label("复制会话 ID", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                archivingSession = item
            } label: {
                Label("归档…", systemImage: "archivebox")
            }
        }
        .accessibilityAction(named: "重命名对话") { beginRename(item) }
        .accessibilityAction(named: isPinned(item) ? "取消置顶" : "置顶") {
            Task { await togglePinned(item) }
        }
        .accessibilityAction(named: "复制会话 ID") {
            UIPasteboard.general.string = item.sessionId
            MobileHaptics.impact(.light)
            toastMessage = "已复制会话 ID"
        }
        .accessibilityAction(named: "归档对话") { archivingSession = item }
    }

    private func submitHomeRename(_ target: RemoteSession) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { return }
        renamingSession = nil
        Task {
            if let message = await sessions.rename(target, to: trimmed, computer: computer) {
                sessionActionMessage = message
                MobileHaptics.notify(.error)
            } else {
                MobileHaptics.notify(.success)
                toastMessage = "已更新对话名称"
            }
        }
    }

    /// Opens the notification directly on its paired computer, including sessions outside the loaded list.
    private func openNotificationSessionIfNeeded() {
        guard !openedNotification, let route = notificationDestination,
              route.computerID == computer.id, connection.activeID == computer.id else { return }
        openedNotification = true
        if let found = sessions.items.first(where: { $0.sessionId == route.sessionID }) {
            open(found)
        } else {
            open(RemoteSession(sessionId: route.sessionID, cwd: nil, running: false,
                               updatedAt: Date().timeIntervalSince1970 * 1000,
                               projections: nil, draftTitle: "对话"))
        }
    }

    /// Whether this row needs its project and Mac shown as context.
    /// - Parameter item: listed conversation.
    /// - Returns: true for pinned rows and for flat sort modes where rows are not grouped under project cards.
    private func showsProjectContext(_ item: RemoteSession) -> Bool {
        if isPinned(item) { return true }
        return sortMode != .project
    }

    /// Whether this conversation is currently pinned on the Host.
    /// - Parameter item: listed conversation.
    /// - Returns: true when the Host pinned it.
    private func isPinned(_ item: RemoteSession) -> Bool {
        sessions.pinnedSessionIds.contains(item.sessionId)
    }

    /// Opens the rename sheet with the current title filled in.
    /// - Parameter item: conversation to rename.
    private func beginRename(_ item: RemoteSession) {
        renameDraft = item.title
        renamingSession = item
    }

    /// Pins or unpins one conversation and reports a Host refusal.
    /// - Parameter item: conversation to change.
    private func togglePinned(_ item: RemoteSession) async {
        let nextPinned = !isPinned(item)
        if let message = await sessions.setPinned(item, pinned: nextPinned, computer: computer) {
            sessionActionMessage = message
            MobileHaptics.notify(.error)
        } else {
            MobileHaptics.impact(.light)
            toastMessage = nextPinned ? "已置顶对话" : "已取消置顶"
        }
    }

    /// Archives one conversation, reporting a Host refusal.
    /// - Parameters:
    ///   - item: conversation to archive.
    ///   - stopActivity: whether to stop a running turn first.
    private func archiveSession(_ item: RemoteSession, stopActivity: Bool) {
        Task {
            if let message = await sessions.archive(item, stopActivity: stopActivity, computer: computer) {
                sessionActionMessage = message
                MobileHaptics.notify(.error)
            } else {
                MobileHaptics.notify(.success)
                toastMessage = "已归档对话"
            }
        }
    }

    /// Loads the session list, switching to the fallback route when the preferred route is unreachable.
    /// - Parameter quietly: suppress the loading indicator for background refreshes.
    private func loadSessions(quietly: Bool = false) async {
        if await sessions.load(computer: computer, quietly: quietly) { return }
        guard sessions.transportUnreachable,
              let updated = connection.switchToFallback(computer) else { return }
        _ = await sessions.load(computer: updated, quietly: quietly)
    }

    private var homeComposer: some View {
        HStack(spacing: 4) {
            Button {
                MobileHaptics.selection()
                showingNewConversation = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建对话")
            Button {
                MobileHaptics.selection()
                showingNewConversation = true
            } label: {
                Text("向点点够提问")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新对话输入框")
            Button {
                MobileHaptics.selection()
                showingNewConversation = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开新对话")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .mobileGlass(in: Capsule(), interactive: true)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var computerSheet: some View {
        NavigationStack {
            List {
                Section("已配对的电脑") {
                    ForEach(connection.computers) { item in
                        Button {
                            MobileHaptics.selection()
                            connection.select(item.id)
                            showingComputers = false
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer")
                                    .foregroundStyle(item.id == computer.id ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(item.id)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                if item.id == computer.id {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    Button {
                        showingComputers = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            showingConnect = true
                        }
                    } label: {
                        Label("添加新连接", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("选择电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingComputers = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        pendingSettingsSheet = .fullWorkspace
                        showingSettings = false
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "safari.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("完整工作区")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("在内置网页中访问终端、配置与账户资料")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Section {
                    Toggle(isOn: $notificationsEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("完成与审批通知")
                            Text("回合完成、等待批准或出错时提醒")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: notificationsEnabled) { enabled in
                        guard enabled else {
                            notificationDeniedNotice = false
                            return
                        }
                        Task {
                            if !(await MobileNotifications.shared.requestAuthorization()) {
                                notificationsEnabled = false
                                notificationDeniedNotice = true
                            } else {
                                notificationDeniedNotice = false
                            }
                        }
                    }
                    if notificationDeniedNotice, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        HStack(spacing: 8) {
                            Image(systemName: "bell.slash")
                                .foregroundStyle(.orange)
                            Text("系统通知权限已关闭")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("打开设置") {
                                UIApplication.shared.open(settingsURL)
                            }
                            .font(.caption.weight(.medium))
                        }
                    }
                } header: {
                    Text("通知")
                }

                Section("额度与余额") {
                    HStack {
                        Text("账号余额")
                        Spacer()
                        Text(sessions.funds.account ?? "暂不可用")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sessions.funds.accountDetails, id: \.self) { detail in
                        Text(detail)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("API 余额")
                        Spacer()
                        Text(sessions.funds.providers["deepseek-official"] ?? "暂不可用")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    ForEach(connection.computers) { item in
                        let connected = connection.isConnected(item.id)
                        let isActive = item.id == connection.activeID
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                Button {
                                    if connected && !isActive {
                                        connection.select(item.id)
                                        MobileHaptics.selection()
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "desktopcomputer")
                                            .font(.title3)
                                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                            .frame(width: 28)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            HStack(spacing: 5) {
                                                Circle().fill(isActive
                                                    ? (sessions.lastConnectedAt == nil ? .orange : .green)
                                                    : (connected ? .green : .gray))
                                                    .frame(width: 7, height: 7)
                                                Text(isActive
                                                    ? (sessions.lastConnectedAt == nil ? "连接待确认" : "当前已连接")
                                                    : (connected ? "已连接 · 点按切换" : "已断开连接"))
                                                    .lineLimit(1)
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Toggle(item.name, isOn: Binding(
                                    get: { connection.isConnected(item.id) },
                                    set: { enabled in
                                        connection.setConnected(item.id, enabled: enabled)
                                    }
                                ))
                                .labelsHidden()
                                .tint(.green)
                            }
                            HStack {
                                Text(item.id)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                SavedComputerActions(connection: connection, computer: item)
                            }
                            .padding(.leading, 40)
                        }
                        .padding(.vertical, 2)
                    }
                    Button {
                        pendingSettingsSheet = .connect
                        showingSettings = false
                    } label: {
                        Label("添加连接", systemImage: "plus")
                    }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("连接检查")
                            Text(sessions.lastConnectedAt.map { "上次成功：\($0.formatted(date: .omitted, time: .shortened))" }
                                 ?? "尚未连通这台电脑")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if computer.fallbackURL != nil {
                                Text(computer.usingFallback ? "当前链路：互联网中继" : "当前链路：局域网直连")
                                    .font(.caption)
                                    .foregroundStyle(computer.usingFallback ? .orange : .green)
                            }
                        }
                        Spacer()
                        if sessions.loading { ProgressView() }
                        Button("检查") {
                            MobileHaptics.selection()
                            Task { await loadSessions() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(sessions.loading)
                    }
                } header: {
                    HStack {
                        Text("连接")
                        Spacer()
                        Button("全部断开", role: .destructive) {
                            confirmingDisconnectAll = true
                        }
                        .font(.caption.weight(.medium))
                        .textCase(nil)
                    }
                }

                Section {
                    Toggle(isOn: $showContextUsage) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("显示上下文窗口使用情况")
                            Text("开启后在对话页显示当前剩余上下文额度")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Picker("运行中发送", selection: $followUpDelivery) {
                        Text("排队发送").tag(MobilePromptDelivery.queue.rawValue)
                        Text("插话发送").tag(MobilePromptDelivery.steer.rawValue)
                    }
                    Picker("语音输入引擎", selection: $voiceEngineRaw) {
                        ForEach(MobileVoiceEngine.allCases, id: \.rawValue) { engine in
                            Text(engine.title).tag(engine.rawValue)
                        }
                    }
                } header: {
                    Text("编写器")
                } footer: {
                    Text(MobilePreferences.voiceEngine(from: voiceEngineRaw).subtitle)
                }

                Section {
                    HStack {
                        Spacer()
                        Text("点点够终端 \(appVersionText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("远程控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingSettings = false }
                        .accessibilityLabel("关闭远程控制设置")
                }
            }
            .confirmationDialog("断开所有电脑连接？", isPresented: $confirmingDisconnectAll, titleVisibility: .visible) {
                Button("全部断开", role: .destructive) {
                    MobileHaptics.notify(.warning)
                    showingSettings = false
                    connection.leave()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("断开后将返回欢迎页，已配对的电脑仍会保留，可随时重新连接。")
            }
        }
    }

    private var appVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }

    private func emptyState(_ message: String, symbol: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            Text(message).font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 55)
    }
}

private struct RemoteNewConversationView: View {
    @ObservedObject var connection: MobileConnection
    let computer: SavedComputer
    @ObservedObject var sessions: RemoteSessions
    var initialWorkspace: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var inputFocused: Bool
    @State private var draft = ""
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var sendTask: Task<Void, Never>?
    @State private var pendingSubmission: MobilePendingSubmission?
    @State private var draftStorageError: String?
    @State private var draftLoaded = false
    @StateObject private var additions = MobileComposerAdditions()
    @State private var createdDraftID: String?
    @State private var selectedWorkspace: String?
    @State private var selectedPermission: String?
    @State private var selectedModelID: String?
    @State private var selectedEffortID: String?
    @State private var showingFullWorkspace = false
    @State private var showingProjectMenu = false
    @State private var projectSearch = ""
    @State private var showingDirectoryBrowser = false
    @State private var createdSession: RemoteSession?
    @State private var showingCreatedSession = false
    @State private var pendingNewConversation = false
    @StateObject private var voice = MobileVoiceInput()
    @AppStorage(MobilePreferences.voiceEngineKey) private var voiceEngineRaw = MobileVoiceEngine.auto.rawValue
    @State private var voiceBaseDraft = ""
    @State private var submitting = false

    /// Loads the session list, switching to the fallback route when the preferred route is unreachable.
    /// - Parameter quietly: suppress the loading indicator for background refreshes.
    private func loadSessions(quietly: Bool = false) async {
        if await sessions.load(computer: computer, quietly: quietly) { return }
        guard sessions.transportUnreachable,
              let updated = connection.switchToFallback(computer) else { return }
        _ = await sessions.load(computer: updated, quietly: quietly)
    }

    private var availableWorkspaces: [RemoteWorkspace] {
        if !sessions.workspaces.isEmpty { return sessions.workspaces }
        var seen = Set<String>()
        return sessions.items.compactMap { item in
            guard let path = item.cwd, seen.insert(path).inserted else { return nil }
            return RemoteWorkspace(path: path, title: item.project, sessionIds: [])
        }
    }

    private var workspaceTitle: String {
        guard let selectedWorkspace else { return "默认工作区" }
        return availableWorkspaces.first(where: { $0.path == selectedWorkspace })?.title
            ?? URL(fileURLWithPath: selectedWorkspace).lastPathComponent
    }

    private var currentModel: ComposerModel? {
        let lastUsed = selectedModelID ?? MobileModelPreference.read(computerID: computer.id)
        return sessions.models.first(where: { $0.id == lastUsed })
            ?? sessions.models.first(where: { $0.id == sessions.defaultModel })
            ?? sessions.models.first
    }

    /// The level this iPhone last confirmed for the current route, or that route's default.
    private var currentEffort: String? {
        guard let model = currentModel, !model.efforts.isEmpty else { return nil }
        let stored = selectedEffortID ?? MobileModelPreference.readEffort(computerID: computer.id)
        return model.efforts.first(where: { $0.id == stored })?.id ?? model.defaultEffort
    }

    /// The Host's label for the level the current route uses.
    private var currentEffortName: String? {
        guard let model = currentModel, let effort = currentEffort else { return nil }
        return model.efforts.first(where: { $0.id == effort })?.name ?? effort
    }

    /// Names one model the way the new-conversation menu shows it.
    /// - Parameter model: menu row route.
    /// - Returns: the display name, with the current level when it applies.
    private func composerModelLabel(_ model: ComposerModel) -> String {
        guard model.id == currentModel?.id, let name = currentEffortName else { return model.shortName }
        return "\(model.shortName) · \(name)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回远程首页")
                VStack(alignment: .leading, spacing: 1) {
                    Text("新建对话")
                        .font(.headline)
                    Text(computer.name)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            GeometryReader { geometry in
                ScrollView {
                    conversationChoices
                        .frame(minHeight: geometry.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .foregroundStyle(.primary)
        .background(Color(uiColor: .systemGroupedBackground))
        .mobileSwipeBackEnabled()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if voice.recording || voice.starting || voice.finalizing {
                    recordingComposer
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    composer
                        .transition(.opacity)
                }
            }
            .animation(.snappy(duration: 0.22), value: voice.recording || voice.starting || voice.finalizing)
        }
        .overlay {
            if showingProjectMenu {
                GeometryReader { geometry in
                    ZStack(alignment: .top) {
                        Color.black.opacity(0.14).ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.snappy(duration: 0.2)) { showingProjectMenu = false }
                            }
                            .accessibilityLabel("关闭项目菜单")
                            .accessibilityAddTraits(.isButton)
                        projectMenu
                            .frame(width: min(312, geometry.size.width - 36))
                            .padding(.top, 58)
                            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: showingProjectMenu)
        .mobileComposerActions(additions, computer: computer)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showingDirectoryBrowser) {
            RemoteDirectoryBrowser(computer: computer, sessions: sessions) { path in
                chooseWorkspace(path)
                showingDirectoryBrowser = false
            }
        }
        .sheet(isPresented: $showingFullWorkspace) {
            if let url = URL(string: computer.connectionURL) {
                DshWebView(url: url, onUnauthorized: connection.expireActive)
            }
        }
        .navigationDestination(isPresented: $showingCreatedSession) {
            if let createdSession {
                RemoteChatView(connection: connection, computer: computer, sessionId: createdSession.sessionId,
                               title: createdSession.title, project: createdSession.project,
                               onUnauthorized: connection.expireActive,
                               onNewConversation: { pendingNewConversation = true })
            }
        }
        .task {
            sessions.startError = nil
            if !draftLoaded {
                selectedWorkspace = initialWorkspace ?? availableWorkspaces.first?.path
                restoreDraft()
            }
            voice.onAutoFinalized = { transcript in
                draft = mergedVoiceDraft(transcript)
            }
            inputFocused = true
        }
        .onChange(of: draft) { _ in scheduleDraftSave() }
        .onChange(of: additions.mode) { _ in scheduleDraftSave() }
        .onChange(of: additions.attachments) { _ in saveDraftNow() }
        .onChange(of: scenePhase) { phase in
            if phase != .active { saveDraftNow() }
        }
        .onDisappear {
            sendTask?.cancel()
            voice.cancel()
            saveDraftNow()
        }
        .onChange(of: showingCreatedSession) { visible in
            guard !visible, pendingNewConversation else { return }
            pendingNewConversation = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                inputFocused = true
            }
        }

        .onChange(of: sessions.workspaces.count) { _ in
            if selectedWorkspace == nil, pendingSubmission == nil, createdDraftID == nil {
                selectedWorkspace = availableWorkspaces.first?.path
            }
        }
    }

    private var selectedPermissionName: String? {
        guard let selectedPermission else { return nil }
        return sessions.permissions.first(where: { $0.id == selectedPermission })?.name ?? selectedPermission
    }

    private var filteredWorkspaces: [RemoteWorkspace] {
        let needle = projectSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return availableWorkspaces }
        return availableWorkspaces.filter {
            $0.title.localizedCaseInsensitiveContains(needle) || $0.path.localizedCaseInsensitiveContains(needle)
        }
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

    private var conversationChoices: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 24)
            VStack(alignment: .leading, spacing: 0) {
                let connectedChoices = connection.connectedComputers.isEmpty ? [computer] : connection.connectedComputers
                if connectedChoices.count > 1 {
                    Menu {
                        ForEach(connectedChoices) { item in
                            Button {
                                MobileHaptics.selection()
                                connection.select(item.id)
                            } label: {
                                if item.id == computer.id {
                                    Label(item.name, systemImage: "checkmark")
                                } else {
                                    Text(item.name)
                                }
                            }
                        }
                    } label: {
                        selectionRow("desktopcomputer", computer.name, tint: .accentColor, selectable: true)
                    }
                    .disabled(submitting)
                } else {
                    selectionRow("desktopcomputer", computer.name, tint: .accentColor, selectable: false)
                }
                Divider().padding(.leading, 54)
                Button {
                    projectSearch = ""
                    inputFocused = false
                    MobileHaptics.selection()
                    withAnimation(.snappy(duration: 0.2)) { showingProjectMenu = true }
                } label: {
                    selectionRow("folder.fill", workspaceTitle, tint: .orange, selectable: true)
                }
                .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
                .accessibilityLabel("选择项目目录")
                .disabled(submitting || pendingSubmission != nil)
                Divider().padding(.leading, 54)
                Menu {
                    ForEach(sessions.permissions) { permission in
                        Button {
                            selectedPermission = permission.id
                            MobileHaptics.selection()
                        } label: {
                            if selectedPermission == permission.id {
                                Label(permission.name, systemImage: "checkmark")
                            } else {
                                Text(permission.name)
                            }
                        }
                    }
                    if selectedPermission != nil {
                        Divider()
                        Button("使用电脑默认权限") {
                            selectedPermission = nil
                            MobileHaptics.selection()
                        }
                    }
                } label: {
                    selectionRow(
                        selectedPermission == nil ? "shield.lefthalf.filled" : "shield.checkered",
                        selectedPermissionName.map { "权限：\($0)" } ?? "权限：电脑默认",
                        tint: permissionTint(selectedPermission),
                        selectable: true
                    )
                }
                .disabled(submitting)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 18)
            Spacer(minLength: 24)
        }
    }

    private func selectionRow(_ symbol: String, _ title: String, tint: Color, selectable: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(selectable ? .primary : .secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if selectable {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    private var projectMenu: some View {
        let list = filteredWorkspaces
        return VStack(alignment: .leading, spacing: 0) {
            if availableWorkspaces.count > 6 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("筛选项目", text: $projectSearch)
                        .font(.subheadline)
                    if !projectSearch.isEmpty {
                        Button { projectSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空项目筛选")
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, projectSearch.isEmpty ? 10 : 2)
                .frame(minHeight: 38)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.bottom, 6)
            }
            Button {
                chooseWorkspace(nil)
                MobileHaptics.selection()
                withAnimation(.snappy(duration: 0.2)) { showingProjectMenu = false }
            } label: {
                projectMenuRow("不在项目中工作", symbol: "bubble.left", selected: selectedWorkspace == nil)
            }
            Divider().padding(.vertical, 6)
            if list.isEmpty {
                Text("没有匹配的项目")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(list, id: \.path) { workspace in
                            Button {
                                chooseWorkspace(workspace.path)
                                MobileHaptics.selection()
                                withAnimation(.snappy(duration: 0.2)) { showingProjectMenu = false }
                            } label: {
                                projectMenuRow(workspace.title, symbol: "folder",
                                               selected: selectedWorkspace == workspace.path)
                            }
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(list.count) * 44, 280))
            }
            Divider().padding(.vertical, 6)
            Button {
                MobileHaptics.selection()
                withAnimation(.snappy(duration: 0.2)) { showingProjectMenu = false }
                showingDirectoryBrowser = true
            } label: {
                projectMenuRow("添加新文件夹", symbol: "plus", selected: false)
            }
        }
        .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
        .padding(12)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
    }

    private func projectMenuRow(_ title: String, symbol: String, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 14)
                .opacity(selected ? 1 : 0)
            Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 20)
            Text(title)
                .font(.subheadline.weight(selected ? .medium : .regular))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    /// Toggles dictation on the new-conversation page.
    private func toggleVoice() {
        if voice.starting {
            voice.cancel()
            return
        }
        if voice.recording {
            Task { draft = mergedVoiceDraft(await voice.stop()) }
            return
        }
        voiceBaseDraft = draft
        inputFocused = false
        let preference = MobilePreferences.voiceEngine(from: voiceEngineRaw)
        Task { await voice.start(computer: computer, enginePreference: preference) }
    }

    /// Keeps typed text ahead of the final dictation transcript.
    private func mergedVoiceDraft(_ transcript: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return voiceBaseDraft }
        return voiceBaseDraft.isEmpty ? trimmed : voiceBaseDraft + "\n" + trimmed
    }

    private var recordingComposer: some View {
        MobileRecordingBar(
            voice: voice,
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
                    startDraft()
                }
            })
            .padding(.horizontal, 14).padding(.bottom, 9)
    }

    private var composer: some View {
        let canSend = (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || additions.hasAttachments)
            && pendingSubmission == nil && !submitting && !sessions.starting && !additions.importing
            && (additions.mode != .goal || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        return VStack(alignment: .leading, spacing: 12) {
            MobileComposerAttachmentStrip(additions: additions)
            draftDeliveryFeedback
            if submitting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在创建对话…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("newConversationProgress")
                }
            } else if let voiceError = voice.error {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash.fill").font(.caption).foregroundStyle(.orange)
                    Text(voiceError).font(.footnote).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Button {
                        voice.clearError()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭语音提示")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let error = sessions.startError {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    Text(error).font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("newConversationError")
                    Spacer(minLength: 0)
                    Button { startDraft() } label: {
                        Text("重试")
                            .font(.footnote.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .disabled(pendingSubmission != nil)
                    .accessibilityIdentifier("newConversationRetry")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if additions.mode == .goal && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && additions.hasAttachments {
                Text("目标模式需要填写文字描述才能发送")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            TextField(additions.mode == .goal ? "输入你想持续推进的目标…" : "向点点够提问", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .font(.subheadline)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit { startDraft() }
                .disabled(submitting)
                .accessibilityIdentifier("newConversationInput")
            composerToolbar(canSend: canSend)
        }
        .padding(.horizontal, 15).padding(.vertical, 12)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 14).padding(.bottom, 9)
    }

    private var composerMetadata: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(sessions.models) { model in
                    if model.efforts.isEmpty {
                        Button {
                            selectNewConversationModel(model, effort: nil)
                        } label: {
                            if currentModel?.id == model.id {
                                Label(model.shortName, systemImage: "checkmark")
                            } else {
                                Text(model.shortName)
                            }
                        }
                    } else {
                        Menu {
                            ForEach(model.efforts) { effort in
                                Button {
                                    selectNewConversationModel(model, effort: effort.id)
                                } label: {
                                    if currentModel?.id == model.id && currentEffort == effort.id {
                                        Label(effort.name, systemImage: "checkmark")
                                    } else {
                                        Text(effort.name)
                                    }
                                }
                            }
                        } label: {
                            if currentModel?.id == model.id {
                                Label(composerModelLabel(model), systemImage: "checkmark")
                            } else {
                                Text(model.shortName)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(currentModel.map(composerModelLabel)
                         ?? (sessions.loading ? "正在读取模型…" : "模型不可用"))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("newConversationModel")
            if currentModel != nil {
                Text("余额 \(sessions.funds.available(provider: currentModel?.provider) ?? "暂不可用")")
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("newConversationBalance")
                    .layoutPriority(1)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func selectNewConversationModel(_ model: ComposerModel, effort: String?) {
        selectedModelID = model.id
        selectedEffortID = effort
        let resolvedEffort = effort ?? model.defaultEffort
        MobileModelPreference.save(model.id, effort: resolvedEffort, computerID: computer.id)
        MobileHaptics.selection()
        Task { await sessions.refreshBalances(computer: computer, provider: model.provider) }
    }

    private func composerToolbar(canSend: Bool) -> some View {
        HStack(spacing: 0) {
            MobileComposerAddButton(additions: additions) {
                inputFocused = false
                showingProjectMenu = false
            }
            .disabled(submitting || additions.importing)
            Menu {
                ForEach(sessions.permissions) { permission in
                    Button {
                        selectedPermission = permission.id
                        MobileHaptics.selection()
                    } label: {
                        if selectedPermission == permission.id {
                            Label(permission.name, systemImage: "checkmark")
                        } else {
                            Text(permission.name)
                        }
                    }
                }
                if selectedPermission != nil {
                    Divider()
                    Button("使用电脑默认权限") {
                        selectedPermission = nil
                        MobileHaptics.selection()
                    }
                }
            } label: {
                Image(systemName: selectedPermission == nil ? "shield.lefthalf.filled" : "shield.checkered")
                    .font(.system(size: 17))
                    .foregroundStyle(permissionTint(selectedPermission))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(submitting)
            .accessibilityLabel("访问权限")
            composerMetadata.frame(maxWidth: .infinity, alignment: .leading)
            MobileVoiceButton(voice: voice, action: toggleVoice)
                .disabled(submitting || voice.recording || voice.finalizing)
            Button { startDraft() } label: {
                ZStack {
                    Circle()
                        .fill(canSend || submitting ? Color.accentColor : Color(uiColor: .tertiaryLabel))
                        .frame(width: 34, height: 34)
                    if submitting {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .disabled(!canSend)
            .accessibilityLabel(submitting ? "正在创建对话" : "发送新对话")
            .accessibilityIdentifier("newConversationSend")
        }
    }

    @ViewBuilder
    private var draftDeliveryFeedback: some View {
        if let draftStorageError {
            Text(draftStorageError).font(.caption).foregroundStyle(.orange)
        }
        if let pendingSubmission, !submitting {
            MobilePendingSubmissionNotice(
                submission: pendingSubmission, canReplay: pendingSubmission.canReplay(),
                connected: true, onRetry: { start(pendingSubmission) },
                onForget: { updateDraft(pending: nil, sessionID: pendingSubmission.awaitingReceipt ? nil : createdDraftID) })
        }
    }

    private var newDraftKey: String {
        MobileDraftStore.newConversationKey(computerID: computer.id)
    }

    private func chooseWorkspace(_ path: String?) {
        guard pendingSubmission == nil, selectedWorkspace != path else { return }
        selectedWorkspace = path
        createdDraftID = nil
        saveDraftNow()
    }

    private var currentDraft: MobileDraft {
        MobileDraft(text: draft, mode: additions.mode, attachments: additions.attachments,
                    pending: pendingSubmission, createdSessionID: createdDraftID,
                    workspace: selectedWorkspace)
    }

    private func restoreDraft() {
        do {
            let stored = try MobileDraftStore.load(key: newDraftKey)
            draftLoaded = true
            guard let stored else { return }
            pendingSubmission = stored.pending
            createdDraftID = stored.createdSessionID
            if stored.pending != nil || stored.createdSessionID != nil {
                selectedWorkspace = stored.workspace
            }
            draft = stored.text
            additions.restoreAttachments(stored.attachments ?? [])
            additions.mode = stored.mode
        } catch {
            draftStorageError = "无法读取本机草稿，请重新打开新对话后重试"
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
    private func updateDraft(pending: MobilePendingSubmission?, sessionID: String?) -> Bool {
        var value = currentDraft
        value.pending = pending
        value.createdSessionID = sessionID
        guard writeDraft(value) else { return false }
        pendingSubmission = pending
        createdDraftID = sessionID
        return true
    }

    @discardableResult
    private func writeDraft(_ value: MobileDraft) -> Bool {
        guard draftLoaded else { return false }
        do {
            try MobileDraftStore.save(value, key: newDraftKey)
            draftStorageError = nil
            return true
        } catch {
            draftStorageError = "无法保存本机草稿，请保留输入并重试"
            return false
        }
    }

    private func startDraft() {
        guard pendingSubmission == nil else { return }
        let submission = MobilePendingSubmission(text: draft, mode: additions.mode, attachments: additions.attachments)
        guard !submission.trimmedText.isEmpty || (!submission.attachments.isEmpty && submission.mode != .goal) else { return }
        start(submission)
    }

    private func start(_ submission: MobilePendingSubmission) {
        guard !submitting, !sessions.starting, !additions.importing, submission.canReplay(),
              updateDraft(pending: submission, sessionID: createdDraftID) else { return }
        submitting = true
        showingProjectMenu = false
        additions.showingMenu = false
        sendTask = Task {
            defer {
                submitting = false
                sendTask = nil
            }
            var dispatched = submission
            dispatched.awaitingReceipt = true
            let (session, outcome) = await sessions.start(
                submission, computer: connection.computers.first { $0.id == computer.id } ?? computer,
                cwd: selectedWorkspace, permission: selectedPermission, model: currentModel,
                effort: currentEffort, existingSessionID: createdDraftID,
                onCreated: { id in
                    try Task.checkCancellation()
                    guard updateDraft(pending: submission, sessionID: id) else { throw MobileComposerFailure.draftStorage }
                },
                beforeDelivery: {
                    try Task.checkCancellation()
                    guard updateDraft(pending: dispatched, sessionID: createdDraftID) else { throw MobileComposerFailure.draftStorage }
                })
            guard !Task.isCancelled else { return }
            switch outcome {
            case .accepted:
                guard let session else { return }
                var remaining = currentDraft
                remaining.acknowledge(submission)
                guard writeDraft(remaining) else { return }
                inputFocused = false
                draft = remaining.text
                additions.removeDelivered(Set(submission.attachments.map(\.id)))
                additions.mode = remaining.mode
                pendingSubmission = nil
                createdDraftID = nil
                createdSession = session
                MobileHaptics.impact(.light)
                showingCreatedSession = true
            case .rejected:
                updateDraft(pending: nil, sessionID: createdDraftID)
            case .notSent:
                if !submission.awaitingReceipt { updateDraft(pending: nil, sessionID: createdDraftID) }
            case .unconfirmed:
                break
            }
        }
    }

}

private struct RemoteDirectoryBrowser: View {
    let computer: SavedComputer
    @ObservedObject var sessions: RemoteSessions
    let onSelected: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var listing: RemoteDirectoryListing?
    @State private var loading = false
    @State private var error: String?
    @State private var showingCreate = false
    @State private var newName = ""
    @State private var showHidden = false

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            Text(error).font(.subheadline).foregroundStyle(.red)
                        }
                        Button("重试") { Task { await load(path: listing?.path) } }
                    }
                }
                if let listing {
                    let visibleEntries = listing.entries.filter { showHidden || !$0.hidden }
                    Section("位置") {
                        Menu {
                            ForEach(listing.crumbs) { crumb in
                                Button(crumb.name) { Task { await load(path: crumb.path) } }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(Color.accentColor)
                                Text(listing.path)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                if loading {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .disabled(loading)
                        if listing.crumbs.count > 1, let parent = listing.crumbs.dropLast().last {
                            Button {
                                Task { await load(path: parent.path) }
                            } label: {
                                Label("返回上一级（\(parent.name)）", systemImage: "arrow.uturn.backward")
                                    .font(.subheadline)
                            }
                            .disabled(loading)
                        }
                        Toggle("显示隐藏文件夹", isOn: $showHidden)
                            .font(.subheadline)
                    }
                    Section("文件夹") {
                        if visibleEntries.isEmpty {
                            Text("此目录下没有子文件夹")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(visibleEntries) { entry in
                            Button {
                                MobileHaptics.selection()
                                Task { await load(path: entry.path) }
                            } label: {
                                HStack {
                                    Label(entry.name, systemImage: "folder.fill")
                                        .foregroundStyle(entry.hidden ? Color.secondary : Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .disabled(loading)
                        }
                        if listing.truncated {
                            Text("此目录项目过多，仅显示部分文件夹")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取电脑文件夹…").foregroundStyle(.secondary)
                    }
                }
            }
            .refreshable { await load(path: listing?.path) }
            .navigationTitle("添加项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        newName = ""
                        showingCreate = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .accessibilityLabel("新建文件夹")
                    .disabled(listing == nil || loading)
                    Button("使用此目录") {
                        if let path = listing?.path { Task { await add(path: path) } }
                    }
                    .disabled(listing == nil || loading)
                }
            }
            .alert("新建文件夹", isPresented: $showingCreate) {
                TextField("文件夹名称", text: $newName)
                Button("取消", role: .cancel) {}
                Button("创建并添加") {
                    if let parent = listing?.path { Task { await create(parent: parent) } }
                }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("在当前电脑目录下新建文件夹，并加入项目列表")
            }
        }
        .interactiveDismissDisabled(loading)
        .task { await load(path: nil) }
    }

    private func load(path: String?) async {
        loading = true
        defer { loading = false }
        do {
            listing = try await sessions.listDirectories(computer: computer, path: path)
            error = nil
        } catch {
            self.error = "无法浏览这台电脑的文件夹，请重试"
        }
    }

    private func add(path: String) async {
        loading = true
        defer { loading = false }
        do {
            let selected = try await sessions.addDirectory(computer: computer, path: path)
            MobileHaptics.notify(.success)
            onSelected(selected)
        } catch {
            self.error = "无法将此文件夹添加为项目，请重试"
            MobileHaptics.notify(.error)
        }
    }

    private func create(parent: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        loading = true
        defer { loading = false }
        do {
            let path = try await sessions.createDirectory(computer: computer,
                                                           parent: parent, name: trimmed)
            let selected = try await sessions.addDirectory(computer: computer, path: path)
            MobileHaptics.notify(.success)
            onSelected(selected)
        } catch {
            self.error = "无法新建项目文件夹：\(error.localizedDescription)"
            MobileHaptics.notify(.error)
        }
    }
}

struct RemoteLandingView: View {
    @ObservedObject var connection: MobileConnection
    @State private var showingConnect = false
    @State private var autoScanOnConnect = false

    var body: some View {
        VStack(spacing: 0) {
            MobileWelcomeBrand()
                .padding(.horizontal, 24)
                .padding(.top, 36)
                .padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let error = connection.error {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .padding(.top, 2)
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { connection.error = nil }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭错误提示")
                        }
                        .padding(14)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    if !connection.computers.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("已配对的电脑")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(connection.computers.enumerated()), id: \.element.id) { index, computer in
                                    Button {
                                        MobileHaptics.selection()
                                        connection.select(computer.id)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "desktopcomputer")
                                                .font(.title3)
                                                .foregroundStyle(Color.accentColor)
                                                .frame(width: 28)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(computer.name)
                                                    .font(.headline)
                                                    .lineLimit(1)
                                                Text(computer.id)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }
                                            Spacer(minLength: 8)
                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.tertiary)
                                        }
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
                                    if index < connection.computers.count - 1 {
                                        Divider().padding(.leading, 54)
                                    }
                                }
                            }
                            .background(Color(uiColor: .secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    } else {
                        MobileWelcomeMessage()
                            .padding(.top, 36)
                        Text("在电脑应用中打开“连接手机”，扫码或粘贴链接后即可查看项目和对话")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 12) {
                        Button {
                            autoScanOnConnect = true
                            showingConnect = true
                        } label: {
                            Label("扫码连接电脑", systemImage: "qrcode.viewfinder")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .foregroundStyle(.white)
                                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(MobilePressedButtonStyle())
                        Button {
                            autoScanOnConnect = false
                            showingConnect = true
                        } label: {
                            Label("连接电脑", systemImage: "link")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .foregroundStyle(.primary)
                                .background(Color(uiColor: .secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(MobilePressedButtonStyle())
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .sheet(isPresented: $showingConnect) {
            ConnectView(connection: connection, autoOpenScanner: autoScanOnConnect)
        }
    }
}
