import AVFoundation
import Security
import SwiftUI
import UIKit
import WebKit

@main
struct DshMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var connection = MobileConnection()
    @StateObject private var interactions = MobileInteractionCenter()
    @ObservedObject private var notifications = MobileNotifications.shared
    @State private var notificationDestination: MobileNotificationDestination?
    @State private var notificationRevision = UUID()
    @State private var notificationError: String?
    @State private var showingLaunch = true
    @State private var backgroundedAt: Date?

    init() {
        let defaults = UserDefaults.standard
        MobilePreferences.migrateIfNeeded(defaults: defaults)
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--dsh-mobile-test-url") || arguments.contains("--dsh-mobile-test-welcome") {
            defaults.removeObject(forKey: MobilePreferences.homeSortModeKey)
            defaults.removeObject(forKey: MobilePreferences.homeRecentFirstKey)
            defaults.removeObject(forKey: MobilePreferences.showContextUsageKey)
            defaults.removeObject(forKey: MobilePreferences.followUpDeliveryKey)
        }
        #endif
        _ = MobileNotifications.shared
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                Group {
                    if let computer = connection.activeComputer {
                        RemoteHomeView(connection: connection, computer: computer,
                                       notificationDestination: notificationDestination)
                            .id("\(computer.id)#\(notificationRevision)")
                    } else {
                        RemoteLandingView(connection: connection)
                    }
                }
                .overlay {
                    MobileInteractionOverlay(center: interactions, computer: connection.activeComputer,
                                             notificationDestination: notificationDestination)
                }
                .environmentObject(interactions)

                if showingLaunch {
                    MobileLaunchView()
                        .preferredColorScheme(.light)
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            #if DEBUG
            .preferredColorScheme(fixtureColorScheme)
            #endif
            .task {
                // A Live Activity outlives its process; clear one left by the previous launch.
                if #available(iOS 16.1, *) { MobileLiveActivity.end() }
                try? await Task.sleep(for: .milliseconds(550))
                withAnimation(.easeOut(duration: 0.22)) { showingLaunch = false }
            }
            .task(id: connection.activeComputer?.connectionURL) {
                await interactions.connect(computer: connection.activeComputer)
            }
            .onAppear {
                openNotificationDestination()
                #if DEBUG
                let arguments = ProcessInfo.processInfo.arguments
                if let index = arguments.firstIndex(of: "--dsh-mobile-test-notification"),
                   arguments.indices.contains(index + 1),
                   let fields = try? JSONDecoder().decode([String: String].self,
                                                          from: Data(arguments[index + 1].utf8)),
                   let route = MobileNotificationDestination(userInfo: fields) {
                    openNotificationDestination(route)
                }
                #endif
            }
            .onChange(of: notifications.pendingDestination) { _ in openNotificationDestination() }
            .onChange(of: connection.activeID) { id in
                if notificationDestination?.computerID != id { notificationDestination = nil }
            }
            .alert("无法打开通知", isPresented: Binding(
                get: { notificationError != nil },
                set: { if !$0 { notificationError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(notificationError ?? "")
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    backgroundedAt = .now
                } else if phase == .active {
                    let stale = MobileResumePolicy.mustReconnect(backgroundedAt: backgroundedAt)
                    backgroundedAt = nil
                    if stale, let computer = connection.activeComputer {
                        Task { await interactions.reconnectIfNeeded(computer: computer) }
                    }
                }
            }
            .onOpenURL { url in
                connection.connect(url)
                if connection.error == nil {
                    MobileHaptics.notify(.success)
                } else {
                    MobileHaptics.notify(.error)
                }
            }
        }
    }
    private func openNotificationDestination() {
        guard let destination = notifications.consumeDestination() else { return }
        openNotificationDestination(destination)
    }

    private func openNotificationDestination(_ destination: MobileNotificationDestination) {
        guard let computer = destination.resolve(in: connection.computers) else {
            notificationError = destination.computerID == nil
                ? "这条旧通知没有记录来源电脑，请从远程首页打开对应会话。"
                : "来源电脑已移除，请重新配对后打开对应会话。"
            return
        }
        if connection.activeID != computer.id { connection.select(computer.id) }
        notificationDestination = destination
        notificationRevision = UUID()
    }

    #if DEBUG
    private var fixtureColorScheme: ColorScheme? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--dsh-mobile-test-url"),
              let index = arguments.firstIndex(of: "-AppleInterfaceStyle"),
              arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1] == "Dark" ? .dark : .light
    }
    #endif

}

/// Brand header shared by startup and the unpaired welcome page.
struct MobileWelcomeBrand: View {
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 28

    var body: some View {
        HStack(spacing: 12) {
            Image("SplashMark")
                .resizable()
                .scaledToFit()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            Text("点点够终端")
                .font(.system(size: titleSize, weight: .bold))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("welcomeBrand")
    }
}

/// Desktop welcome copy with semantic colors and Dynamic Type support.
struct MobileWelcomeMessage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            (Text("点点够").bold() + Text("，一切都一点点变好！"))
                .foregroundStyle(.primary)
            Text("组装无限可能，共探智能上限")
                .foregroundStyle(.secondary)
        }
        .font(.title3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("welcomeMessage")
    }
}

/// Matches the system launch storyboard with a fixed brand palette in both appearances.
private struct MobileLaunchView: View {
    private var appVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }

    var body: some View {
        GeometryReader { geometry in
            let artworkSize = min(geometry.size.width - 64, 300)
            let artworkCenter = geometry.size.height / 2 - 72
            ZStack {
                Color(red: 245 / 255, green: 249 / 255, blue: 252 / 255)
                Image("LaunchArtwork")
                    .resizable()
                    .scaledToFit()
                    .frame(width: artworkSize, height: artworkSize)
                    .position(x: geometry.size.width / 2, y: artworkCenter)
                    .accessibilityHidden(true)
                VStack(spacing: 12) {
                    Text("点点够终端")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .tracking(1)
                        .foregroundStyle(Color(red: 20 / 255, green: 37 / 255, blue: 61 / 255))
                    Text("点点够，一切都一点点变好！")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color(red: 92 / 255, green: 112 / 255, blue: 136 / 255))
                }
                .position(x: geometry.size.width / 2, y: artworkCenter + artworkSize / 2 + 62)
                Text("组装无限可能，共探智能上限")
                    .font(.system(size: 12))
                    .tracking(2)
                    .foregroundStyle(Color(red: 92 / 255, green: 112 / 255, blue: 136 / 255))
                    .position(x: geometry.size.width / 2, y: geometry.size.height - 82)
                Text(verbatim: appVersionText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(red: 122 / 255, green: 140 / 255, blue: 160 / 255))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .allowsTightening(true)
                    .truncationMode(.tail)
                    .frame(width: max(120, geometry.size.width - 48))
                    .position(x: geometry.size.width / 2, y: geometry.size.height - 46)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("launchBrand")
        }
        .ignoresSafeArea()
    }
}


@MainActor
final class MobileConnection: ObservableObject {
    @Published private(set) var computers: [SavedComputer] = []
    @Published private(set) var activeID: String?
    @Published private(set) var connectedIDs: [String] = []
    @Published var error: String?
    var activeComputer: SavedComputer? { computers.first(where: { $0.id == activeID }) }
    /// Computers currently connected in Settings, in saved order.
    var connectedComputers: [SavedComputer] {
        let enabled = Set(connectedIDs)
        return computers.filter { enabled.contains($0.id) }
    }
    func isConnected(_ id: String) -> Bool { connectedIDs.contains(id) }
    private let service = "com.devtools.terminalSimple.dsh-computers"
    private let account = "connections"
    private var ephemeralFixture = false

    private var currentState: SavedComputersState {
        SavedComputersState(items: computers, activeID: activeID, connectedIDs: connectedIDs)
    }

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-welcome") {
            ephemeralFixture = true
            return
        }
        #endif
        if let data = read(service: service, account: account),
           let saved = try? JSONDecoder().decode(SavedComputersState.self, from: data) {
            computers = saved.items
            activeID = saved.activeID
            connectedIDs = saved.effectiveConnectedIDs
        } else if let data = read(service: "com.devtools.terminalSimple.dsh-url", account: "connection-url"),
                  let text = String(data: data, encoding: .utf8), let saved = URL(string: text) {
            connect(saved)
            if activeComputer != nil {
                SecItemDelete(query(service: "com.devtools.terminalSimple.dsh-url",
                                    account: "connection-url") as CFDictionary)
            }
        }
        #if DEBUG
        if computers.contains(where: { URL(string: $0.id)?.host?.hasSuffix(".example") == true }) {
            let retained = computers.filter { URL(string: $0.id)?.host?.hasSuffix(".example") != true }
            let retainedIDs = Set(retained.map(\.id))
            let restored = retained.contains(where: { $0.id == activeID }) ? activeID : retained.last?.id
            let restoredConnected = connectedIDs.filter { retainedIDs.contains($0) }
            commit(SavedComputersState(items: retained, activeID: restored, connectedIDs: restoredConnected))
        }
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--dsh-mobile-test-url"),
           arguments.indices.contains(index + 1),
           let fixture = URL(string: arguments[index + 1]) {
            ephemeralFixture = true
            connect(fixture)
            if arguments.contains("--dsh-mobile-test-second-computer") {
                connect(URL(string: "https://second.example/?token=fixture&name=Second%20Mac")!)
                let originalID = "https://\(fixture.host ?? "")\(fixture.port.map { ":\($0)" } ?? "")"
                select(originalID)
            }
        }
        #endif
    }

    private func query(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func read(service: String, account: String) -> Data? {
        var lookup = query(service: service, account: account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func commit(_ state: SavedComputersState) {
        let normalizedConnected = state.effectiveConnectedIDs
        let payload = SavedComputersState(items: state.items, activeID: state.activeID, connectedIDs: normalizedConnected)
        if ephemeralFixture {
            computers = payload.items
            activeID = payload.activeID
            connectedIDs = normalizedConnected
            error = nil
            return
        }
        guard let data = try? JSONEncoder().encode(payload) else {
            error = "无法保存电脑列表"
            return
        }
        let lookup = query(service: service, account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let existing = SecItemUpdate(lookup as CFDictionary, attributes as CFDictionary)
        var status = existing
        if existing == errSecItemNotFound {
            var insert = lookup
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        if status != errSecSuccess {
            #if !targetEnvironment(simulator)
            error = "无法安全保存电脑列表"
            return
            #endif
        }
        computers = payload.items
        activeID = payload.activeID
        connectedIDs = normalizedConnected
        error = nil
    }

    func connect(_ candidate: URL, name: String = "") {
        let destination: URL
        if candidate.scheme == "dsh-mobile",
           let encoded = URLComponents(url: candidate, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value,
           let decoded = URL(string: encoded) {
            destination = decoded
        } else {
            destination = candidate
        }
        guard MobileConnectionAddress.isSupported(destination), let host = destination.host else {
            error = "请输入 HTTPS 或局域网 HTTP 的 DSH 连接链接"
            return
        }
        guard URLComponents(url: destination, resolvingAgainstBaseURL: false)?
            .queryItems?.contains(where: { $0.name == "token" && !$0.value.isNilOrEmpty }) == true else {
            error = "连接链接缺少认证令牌"
            return
        }
        guard let id = MobileConnectionAddress.identity(for: destination) else {
            error = "请输入 HTTPS 或局域网 HTTP 的 DSH 连接链接"
            return
        }
        let parsed = URLComponents(url: destination, resolvingAgainstBaseURL: false)?.queryItems
        let fallback = parsed?.first(where: { $0.name == "fallback" })?.value
            .flatMap(URL.init(string:))
            .flatMap { MobileConnectionAddress.isSupported($0) && $0.host != destination.host ? $0 : nil }
        let previous = computers.first(where: { $0.id == id })
        let transmittedName = URLComponents(url: destination, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "name" })?.value?
            .replacingOccurrences(of: "+", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceName = transmittedName.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? host
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyName = previous?.sourceName == nil && previous?.name != host ? previous?.name : nil
        let customName = label.isEmpty ? (previous?.customName ?? legacyName) : label
        let computer = SavedComputer(id: id, name: customName ?? sourceName,
                                     url: destination.absoluteString, sourceName: sourceName,
                                     customName: customName,
                                     fallbackURL: fallback?.absoluteString, activeURL: nil)
        var next = currentState
        next.connect(computer)
        commit(next)
    }

    /// Switches one paired computer to its fallback route after the preferred route stops answering.
    /// - Parameter computer: record whose preferred route failed.
    /// - Returns: the record now dialing its fallback route, or nil when it has none.
    @discardableResult
    func switchToFallback(_ computer: SavedComputer) -> SavedComputer? {
        guard !computer.usingFallback, let fallback = computer.fallbackURL, fallback != computer.url,
              let index = computers.firstIndex(where: { $0.id == computer.id }) else { return nil }
        var next = currentState
        next.items[index].activeURL = fallback
        commit(next)
        return next.items[index]
    }

    /// Returns one paired computer to its preferred route.
    /// - Parameter computer: record currently dialing its fallback route.
    /// - Returns: the record back on its preferred route, or nil when it was already preferred.
    @discardableResult
    func restorePreferredRoute(_ computer: SavedComputer) -> SavedComputer? {
        guard computer.usingFallback,
              let index = computers.firstIndex(where: { $0.id == computer.id }) else { return nil }
        var next = currentState
        next.items[index].activeURL = nil
        commit(next)
        return next.items[index]
    }

    /// Probes the preferred route with a short deadline and restores it when it answers.
    /// - Parameter computer: record currently dialing its fallback route.
    /// - Returns: the record back on its preferred route, or nil when it stays on the fallback.
    @discardableResult
    func restorePreferredRouteIfReachable(_ computer: SavedComputer) async -> SavedComputer? {
        guard computer.usingFallback, let preferred = URL(string: computer.url) else { return nil }
        var request = URLRequest(url: preferred)
        request.timeoutInterval = 2
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode, status < 400 else { return nil }
        return restorePreferredRoute(computer)
    }

    func rename(_ id: String, to value: String) {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 80 else {
            error = "电脑名称需为 1–80 个字符"
            return
        }
        var next = currentState
        guard let index = next.items.firstIndex(where: { $0.id == id }) else { return }
        next.items[index].name = label
        next.items[index].customName = label
        commit(next)
    }

    func select(_ id: String) {
        var next = currentState
        next.select(id)
        commit(next)
    }

    func setConnected(_ id: String, enabled: Bool) {
        var next = currentState
        next.setConnected(id, enabled: enabled)
        commit(next)
    }

    func leave() {
        var next = currentState
        next.leaveAll()
        commit(next)
    }

    func expireActive() {
        var next = currentState
        next.expireActive()
        commit(next)
        error = "连接已失效，请从电脑重新复制连接链接"
    }

    func remove(_ id: String) {
        var next = currentState
        next.remove(id)
        commit(next)
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool { self?.isEmpty ?? true }
}

struct SavedComputerActions: View {
    @ObservedObject var connection: MobileConnection
    let computer: SavedComputer
    @State private var editing = false
    @State private var deleting = false

    var body: some View {
        HStack(spacing: 8) {
            Button { editing = true } label: {
                Text("编辑").frame(minWidth: 44, minHeight: 44)
            }
                .accessibilityLabel("编辑\(computer.name)")
            Button(role: .destructive) { deleting = true } label: {
                Text("删除").frame(minWidth: 44, minHeight: 44)
            }
                .accessibilityLabel("删除\(computer.name)")
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .sheet(isPresented: $editing) {
            SavedComputerEditor(connection: connection, computer: computer)
        }
        .alert("删除\(computer.name)？", isPresented: $deleting) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                MobileHaptics.notify(.warning)
                connection.remove(computer.id)
            }
        } message: {
            Text("只删除这台手机保存的连接，不会删除电脑上的数据。")
        }
    }
}

struct SavedComputerEditor: View {
    @ObservedObject var connection: MobileConnection
    let computer: SavedComputer
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var validationError: String?

    init(connection: MobileConnection, computer: SavedComputer) {
        self.connection = connection
        self.computer = computer
        _name = State(initialValue: computer.name)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && trimmedName.count <= 80 && trimmedName != computer.name
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField("电脑名称", text: $name)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .onSubmit { saveIfValid() }
                        if !name.isEmpty {
                            Button {
                                name = ""
                                validationError = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空名称")
                        }
                    }
                    if let validationError {
                        Label(validationError, systemImage: "exclamationmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("电脑名称")
                } footer: {
                    HStack {
                        Text("只修改这台手机上显示的名称。")
                        Spacer()
                        Text("\(trimmedName.count)/80")
                            .monospacedDigit()
                            .foregroundStyle(trimmedName.count > 80 ? .red : .secondary)
                    }
                }
                Section {
                    Text(computer.id)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } header: {
                    Text("连接地址")
                } footer: {
                    Text("连接信息变化时，请使用电脑提供的新链接重新配对。")
                }
            }
            .navigationTitle("编辑电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveIfValid() }
                        .disabled(trimmedName.isEmpty)
                }
            }
            .onAppear { nameFocused = true }
            .onChange(of: name) { _ in validationError = nil }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func saveIfValid() {
        guard !trimmedName.isEmpty, trimmedName.count <= 80 else {
            validationError = "电脑名称需为 1–80 个字符"
            MobileHaptics.notify(.error)
            return
        }
        if !canSave {
            dismiss()
            return
        }
        connection.rename(computer.id, to: trimmedName)
        if let err = connection.error {
            validationError = err
            connection.error = nil
            MobileHaptics.notify(.error)
        } else {
            MobileHaptics.notify(.success)
            dismiss()
        }
    }
}

struct ConnectView: View {
    @ObservedObject var connection: MobileConnection
    var autoOpenScanner = false
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var scanning = false
    @State private var clipboardNotice: String?

    var body: some View {
        NavigationStack {
            Form {
                if !connection.computers.isEmpty {
                    Section("已配对的电脑") {
                        ForEach(connection.computers) { computer in
                            HStack(spacing: 10) {
                                Button {
                                    connection.select(computer.id)
                                    MobileHaptics.selection()
                                    dismiss()
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(computer.name)
                                                    .font(.headline)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                if computer.id == connection.activeID {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.caption)
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                            }
                                            Text(computer.id)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                SavedComputerActions(connection: connection, computer: computer)
                            }
                        }
                    }
                }
                Section {
                    Button {
                        connection.error = nil
                        clipboardNotice = nil
                        scanning = true
                    } label: {
                        Label("扫描二维码", systemImage: "qrcode.viewfinder")
                            .font(.body.weight(.medium))
                            .frame(minHeight: 34)
                    }
                    HStack(spacing: 8) {
                        TextField("https://… 或 http://192.168.x.x:19389/?token=…", text: $text)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit { submitLink() }
                        if !text.isEmpty {
                            Button {
                                text = ""
                                connection.error = nil
                                clipboardNotice = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空链接")
                        }
                    }
                    Button {
                        let pasted = (UIPasteboard.general.string ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if pasted.isEmpty {
                            clipboardNotice = "剪贴板里没有链接"
                            MobileHaptics.notify(.warning)
                        } else {
                            text = pasted
                            clipboardNotice = nil
                            connection.error = nil
                            MobileHaptics.impact(.light)
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                    if let clipboardNotice {
                        Label(clipboardNotice, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let error = connection.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("连接电脑")
                } footer: {
                    Text("从电脑端「连接手机」扫码或粘贴连接链接，电脑名称会自动识别。连接后可在手机上改名。")
                }
                Section {
                    Button {
                        submitLink()
                    } label: {
                        Text("连接")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("连接电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: text) { _ in
                if connection.error != nil { connection.error = nil }
                if clipboardNotice != nil { clipboardNotice = nil }
            }
            .task {
                if autoOpenScanner {
                    scanning = true
                }
            }
            .fullScreenCover(isPresented: $scanning) {
                QRScannerSheet(
                    onCode: { value in
                        scanning = false
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let url = URL(string: trimmed) {
                            connection.connect(url)
                            if connection.error == nil {
                                MobileHaptics.notify(.success)
                                dismiss()
                            } else {
                                MobileHaptics.notify(.error)
                            }
                        } else {
                            connection.error = "二维码不是连接链接"
                            MobileHaptics.notify(.error)
                        }
                    },
                    onCancel: { scanning = false }
                )
            }
        }
    }

    private func submitLink() {
        clipboardNotice = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed) {
            connection.connect(url)
            if connection.error == nil {
                MobileHaptics.notify(.success)
                dismiss()
            } else {
                MobileHaptics.notify(.error)
            }
        } else {
            connection.error = "连接链接无效"
            MobileHaptics.notify(.error)
        }
    }
}

/// Full-workspace WebView wrapped in native sheet chrome with progress, reload, back navigation, and error recovery.
struct DshWebView: View {
    let url: URL
    var sessionId: String? = nil
    let onUnauthorized: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = DshWebViewController()

    var body: some View {
        NavigationStack {
            ZStack {
                DshWebViewRepresentable(url: url, sessionId: sessionId,
                                        controller: controller, onUnauthorized: {
                                            dismiss()
                                            onUnauthorized()
                                        })
                    .ignoresSafeArea(edges: .bottom)
                if let error = controller.error {
                    VStack(spacing: 14) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 32))
                            .foregroundStyle(.orange)
                        Text("无法打开完整工作区")
                            .font(.headline)
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { controller.reload() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemBackground))
                }
            }
            .overlay(alignment: .top) {
                if controller.isLoading {
                    ProgressView(value: max(0.08, controller.progress))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: controller.isLoading)
            .navigationTitle(controller.pageTitle ?? "完整工作区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if controller.canGoBack {
                        Button { controller.goBack() } label: {
                            Image(systemName: "chevron.backward")
                        }
                        .accessibilityLabel("后退")
                    }
                    if controller.canGoForward {
                        Button { controller.goForward() } label: {
                            Image(systemName: "chevron.forward")
                        }
                        .accessibilityLabel("前进")
                    }
                    Button {
                        if controller.isLoading {
                            controller.stopLoading()
                        } else {
                            controller.reload()
                        }
                    } label: {
                        Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                    }
                    .accessibilityLabel(controller.isLoading ? "停止加载" : "刷新页面")
                }
            }
        }
    }
}

@MainActor
private final class DshWebViewController: ObservableObject {
    @Published var isLoading = true
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var pageTitle: String?
    @Published var error: String?
    weak var webView: WKWebView?
    var initialURL: URL?

    func reload() {
        error = nil
        if webView?.url != nil {
            webView?.reload()
        } else if let initialURL {
            webView?.load(URLRequest(url: initialURL))
        }
    }

    func stopLoading() {
        webView?.stopLoading()
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }
}

private struct DshWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let sessionId: String?
    let controller: DshWebViewController
    let onUnauthorized: () -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        if let sessionId,
           let selection = try? JSONSerialization.data(withJSONObject: ["sessionId": sessionId]),
           let value = String(data: selection, encoding: .utf8),
           let quoted = try? JSONSerialization.data(withJSONObject: ["dsh.sessions.current", value]),
           let arguments = String(data: quoted, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(
                source: "localStorage.setItem(...\(arguments))",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .systemBackground
        view.allowsBackForwardNavigationGestures = true
        view.navigationDelegate = context.coordinator
        context.coordinator.observe(view)
        Task { @MainActor in
            controller.webView = view
            controller.initialURL = url
        }
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(origin: url, controller: controller, onUnauthorized: onUnauthorized)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let origin: URL
        let controller: DshWebViewController
        let onUnauthorized: () -> Void
        private var progressObservation: NSKeyValueObservation?
        private var loadingObservation: NSKeyValueObservation?
        private var backObservation: NSKeyValueObservation?
        private var forwardObservation: NSKeyValueObservation?
        private var titleObservation: NSKeyValueObservation?

        init(origin: URL, controller: DshWebViewController, onUnauthorized: @escaping () -> Void) {
            self.origin = origin
            self.controller = controller
            self.onUnauthorized = onUnauthorized
        }

        func observe(_ webView: WKWebView) {
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                Task { @MainActor in self?.controller.progress = value }
            }
            loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                let loading = view.isLoading
                Task { @MainActor in self?.controller.isLoading = loading }
            }
            backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                let back = view.canGoBack
                Task { @MainActor in self?.controller.canGoBack = back }
            }
            forwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                let forward = view.canGoForward
                Task { @MainActor in self?.controller.canGoForward = forward }
            }
            titleObservation = webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                let title = view.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { @MainActor in
                    self?.controller.pageTitle = (title?.isEmpty == false) ? title : nil
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.request.url else { decisionHandler(.cancel); return }
            if target.scheme == origin.scheme && target.host == origin.host && target.port == origin.port {
                decisionHandler(.allow)
            } else {
                if action.navigationType == .linkActivated,
                   let scheme = target.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                    Task { @MainActor in UIApplication.shared.open(target) }
                }
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if (response.response as? HTTPURLResponse)?.statusCode == 401 {
                decisionHandler(.cancel)
                Task { @MainActor in self.onUnauthorized() }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in self.controller.error = nil }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            let message = error.localizedDescription
            Task { @MainActor in self.controller.error = message }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            let message = error.localizedDescription
            Task { @MainActor in self.controller.error = message }
        }
    }
}

/// Camera QR scanner wrapped with a close control, torch toggle, viewfinder cutout, and permission fallback.
struct QRScannerSheet: View {
    let onCode: (String) -> Void
    let onCancel: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var torchOn = false
    @State private var hasTorch = false
    @State private var unavailableMessage: String?
    @State private var scannerSessionKey = UUID()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let unavailableMessage {
                VStack(spacing: 16) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.white.opacity(0.65))
                    Text(unavailableMessage)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        Button("打开系统设置") {
                            UIApplication.shared.open(settingsURL)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(28)
            } else {
                QRScanner(
                    torchOn: torchOn,
                    onCode: onCode,
                    onTorchAvailable: { hasTorch = $0 },
                    onUnavailable: { unavailableMessage = $0 }
                )
                .id(scannerSessionKey)
                .ignoresSafeArea()
                // Dimmed cutout around the viewfinder keeps bright Mac screens readable.
                Color.black.opacity(0.48)
                    .ignoresSafeArea()
                    .reverseMask {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .frame(width: 248, height: 248)
                    }
                    .allowsHitTesting(false)
                VStack(spacing: 22) {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.white.opacity(0.9), lineWidth: 2.5)
                        .frame(width: 248, height: 248)
                        .allowsHitTesting(false)
                    Text("将电脑端「连接手机」二维码放入框内")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .mobileGlass(in: Capsule())
                }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { phase in
            if phase == .active, unavailableMessage != nil,
               AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                unavailableMessage = nil
                scannerSessionKey = UUID()
            }
        }
        .overlay(alignment: .top) {
            HStack {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .mobileGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭扫码")
                Spacer()
                if hasTorch && unavailableMessage == nil {
                    Button {
                        torchOn.toggle()
                        MobileHaptics.selection()
                    } label: {
                        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(torchOn ? .yellow : .white)
                            .frame(width: 44, height: 44)
                            .mobileGlass(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(torchOn ? "关闭闪光灯" : "打开闪光灯")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }
}

private extension View {
    func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
        self.mask {
            Rectangle()
                .overlay {
                    mask().blendMode(.destinationOut)
                }
                .compositingGroup()
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    var torchOn: Bool = false
    let onCode: (String) -> Void
    var onTorchAvailable: (Bool) -> Void = { _ in }
    var onUnavailable: (String) -> Void = { _ in }

    func makeUIViewController(context: Context) -> ScannerController {
        ScannerController(onCode: onCode, onTorchAvailable: onTorchAvailable, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.setTorch(torchOn)
    }
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let onCode: (String) -> Void
    private let onTorchAvailable: (Bool) -> Void
    private let onUnavailable: (String) -> Void
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var device: AVCaptureDevice?
    private var delivered = false

    init(onCode: @escaping (String) -> Void,
         onTorchAvailable: @escaping (Bool) -> Void = { _ in },
         onUnavailable: @escaping (String) -> Void = { _ in }) {
        self.onCode = onCode
        self.onTorchAvailable = onTorchAvailable
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.start() }
                    else { self?.onUnavailable("需要相机权限才能扫描二维码，请在系统设置中允许访问相机") }
                }
            }
        default:
            onUnavailable("需要相机权限才能扫描二维码，请在系统设置中允许访问相机")
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    private func start() {
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
            onUnavailable("此设备无法打开相机，请返回使用粘贴链接连接")
            return
        }
        device = camera
        onTorchAvailable(camera.hasTorch)
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onUnavailable("无法初始化二维码识别，请返回使用粘贴链接连接")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.frame = view.bounds
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        previewLayer = preview
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    func setTorch(_ enabled: Bool) {
        guard let device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = enabled ? .on : .off
            device.unlockForConfiguration()
        } catch {
            // Torch configuration may fail if camera is temporarily busy.
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !delivered, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        delivered = true
        setTorch(false)
        onCode(code)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(false)
        if session.isRunning { session.stopRunning() }
    }
}
