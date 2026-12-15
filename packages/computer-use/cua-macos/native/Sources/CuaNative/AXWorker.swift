// Actor-owned native identities, scoped AX snapshots and desktop operations.
import Foundation
import Dispatch
import ApplicationServices

final class NativeSerialExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "dsh.cua.ax")
    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        queue.async { unowned.runSynchronously(on: executor) }
    }
    func checkIsolated() { dispatchPrecondition(condition: .onQueue(queue)) }
}

struct SnapshotScope: Hashable { let appHandle: String; let windowID: UInt32? }
struct NativeSnapshot {
    let id: String
    let scope: SnapshotScope
    let elements: [Int: AXUIElement]
    let tree: AXTreeBaseline?
}
struct CaptureTarget: Sendable {
    let appHandle: String
    let process: ProcessIdentity
    let window: WindowInfo
    let recovery: AXChildRecoveryBudget
    var crop: WindowBounds? = nil
    var showsCursor: Bool = false
    var maxLongEdge: Int? = nil
}
struct ForegroundPlan: Sendable {
    let appHandle: String
    let identity: ProcessIdentity
}
struct ForegroundObservation: Sendable {
    let frontPID: Int32?
    let focusedWindowID: UInt32?
    let frontWindowID: UInt32?
    let frontWindowPID: Int32?
    static func change(beforePID: Int32?, beforeWindow: UInt32?, afterPID: Int32?, afterWindow: UInt32?) -> JSONValue {
        if let beforePID, let afterPID, beforePID != afterPID { return .bool(true) }
        if let beforeWindow, let afterWindow, beforeWindow != afterWindow { return .bool(true) }
        guard beforePID != nil, afterPID != nil, beforeWindow != nil, afterWindow != nil else { return .null }
        return .bool(false)
    }
    /// The frontmost window when it belongs to the process `pid`, as the reply of `activate` reports it; null when
    /// another process owns the frontmost window or none was observed.
    func frontWindow(of pid: Int32) -> JSONValue {
        guard frontWindowPID == pid, let frontWindowID else { return .null }
        return .string(String(frontWindowID))
    }
    var json: JSONValue {
        .object(["frontPid": frontPID.map { .number(Double($0)) } ?? .null,
                 "focusedWindowId": focusedWindowID.map { .string(String($0)) } ?? .null,
                 "frontWindowId": frontWindowID.map { .string(String($0)) } ?? .null,
                 "frontWindowPid": frontWindowPID.map { .number(Double($0)) } ?? .null])
    }
}
/// The application's Paste menu command. Only the worker that found the element uses it.
struct PasteCommand: @unchecked Sendable { let element: AXUIElement }
struct PastePlan: Sendable {
    let handle: String
    let text: String
    let format: String
    let maxBytes: Int
    let readTimeout: Duration
    let command: PasteCommand?
    var useSystemInput: Bool = false
}
struct ApplicationLaunch: Sendable {
    let handle: String
    let application: InstalledApplication
    let authorization: JSONValue
    let source: ProcessIdentity?
}
private enum ApplicationTarget {
    case running(ProcessIdentity, JSONValue)
    case pending(InstalledApplication, JSONValue)
}
/// A system key release can reach a different app. Only the authorized recipient gets a new watch.
struct KeyboardActivity: Sendable {
    let watchedProcesses: Set<ProcessIdentity>
    let duration: UInt64
    let report: @Sendable (ActivityTarget, String?, TextWindowUse?) -> Void
}

enum DriverOutcome: Sendable {
    case result(JSONValue)
    case capture(CaptureTarget)
    case foreground(ForegroundPlan)
    case launch(ApplicationLaunch)
    case paste(PastePlan)
    case mouseMove(WindowRoute, WindowPoint)
    case systemButtonDown(WindowRoute, CGMouseButton)
    case waitFor(AXWaitSpec)
}

actor AXWorker {
    nonisolated let executor = NativeSerialExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private let namespace = UUID().uuidString
    private var generation: UInt64 = 0
    private var targets: [String: ApplicationTarget] = [:]
    private var snapshots: [SnapshotScope: NativeSnapshot] = [:]
    private var auxiliarySnapshots: [NativeSnapshot] = []
    private var nextAuxiliaryElementIndex: Int = 100_000_000
    private var observedWindowBounds: [String: [UInt32: WindowBounds]] = [:]
    private let cancellation: CancellationLatch
    private let axTimeout: Float
    private let textEventInterval: Double
    private let maxClickHoldMs: Int
    private let sessionState: @Sendable () -> Bool?
    private var access: AXAccess?
    private lazy var keyFocus = AXAccess.forInputObservation(cancellation: cancellation)
    private let connectionID: UUID
    private let heldInputs: HeldInputs
    private var keyboard: KeyboardInput?
    private var pointer: WindowPointerInput?
    private var hovers: [String: AXHover] = [:]
    private var closed = false

    init(cancellation: CancellationLatch, axTimeout: Float, textEventInterval: Double, maxClickHoldMs: Int, heldInputs: HeldInputs = HeldInputs(), connectionID: UUID = UUID(),
         sessionState: @escaping @Sendable () -> Bool? = NativePlatform.sessionLocked) {
        self.heldInputs = heldInputs
        self.connectionID = connectionID
        self.cancellation = cancellation
        self.axTimeout = axTimeout
        self.textEventInterval = textEventInterval
        self.maxClickHoldMs = maxClickHoldMs
        self.sessionState = sessionState
    }
    private func identifier(_ kind: String) throws -> String {
        guard generation < UInt64.max else { throw NativeFailure(code: "NATIVE_ERROR", message: "Native identity space exhausted") }
        generation += 1
        return "\(namespace):\(kind):\(generation)"
    }
    private func ax() -> AXAccess {
        if let access { return access }
        let created = AXAccess(timeout: axTimeout, cancellation: cancellation)
        access = created
        return created
    }
    /// Validates a hover change without applying it, and returns the step that applies it.
    private func resolveHover(_ element: AXUIElement?, windowID: UInt32, handle: String) throws -> () async throws -> DriverOutcome {
        let hover = hovers[handle] ?? AXHover()
        hovers[handle] = hover
        guard let change = try hover.resolve(to: element, in: windowID, access: ax()) else {
            throw NativeFailure(code: "HOVER_UNAVAILABLE", message: WindowPointerInput.hoverUnavailableMessage(
                windowID: windowID, foundElement: element != nil, onCurrentSpace: WindowPointerInput.currentSpaceMembership(windowID)))
        }
        return {
            try hover.apply(change, access: self.ax())
            return .result(Self.mouseMoveResult(route: "accessibility", pointerMoved: false))
        }
    }
    private func inputs() -> (KeyboardInput, WindowPointerInput) {
        if let keyboard, let pointer { return (keyboard, pointer) }
        let poster = PIDEventPoster()
        let latch = cancellation
        let key = KeyboardInput(post: poster.post, textEventInterval: textEventInterval, held: heldInputs, connection: connectionID, checkCancellation: { try latch.check() })
        let mouse = WindowPointerInput(poster: poster, held: heldInputs, checkCancellation: { try latch.check() })
        keyboard = key; pointer = mouse
        return (key, mouse)
    }
    private func observeSession() -> Bool? {
        let state = sessionState()
        if state != false { snapshots.removeAll(); auxiliarySnapshots.removeAll(); observedWindowBounds.removeAll() }
        return state
    }
    private func forget(_ handle: String) {
        hovers.removeValue(forKey: handle)
        targets.removeValue(forKey: handle)
        snapshots = snapshots.filter { $0.key.appHandle != handle }
        auxiliarySnapshots.removeAll { $0.scope.appHandle == handle }
        observedWindowBounds.removeValue(forKey: handle)
    }
    private func runningSelection(_ handle: String) throws -> (identity: ProcessIdentity, authorization: JSONValue) {
        guard !closed else { throw NativeFailure(code: "STALE_APP", message: "Helper is closing; acquire fresh application handles") }
        guard case .running(let identity, let authorization)? = targets[handle] else {
            throw NativeFailure(code: "STALE_APP", message: "Application handle expired; call getApp again")
        }
        do { try NativePlatform.verify(identity) }
        catch { forget(handle); throw error }
        return (identity, authorization)
    }
    func validateIdentity(_ handle: String) throws -> ProcessIdentity {
        try runningSelection(handle).identity
    }
    /// Advisory lookup leaves target validation and error ordering to the requested operation.
    func activityTarget(_ params: RequestParameters) -> ActivityTarget? {
        guard !closed, let handle = params.values["appHandle"]?.string,
              case .running(let identity, _)? = targets[handle] else { return nil }
        let window = params.values["windowId"]?.string.flatMap(UInt32.init)
        let scope = snapshots.values.first {
            $0.scope.appHandle == handle && $0.id == params.values["snapshotId"]?.string
        }
        guard let id = window ?? scope?.scope.windowID else { return nil }
        return ActivityTarget(process: identity, windowID: id)
    }
    func acquire(_ identity: ProcessIdentity, authorization: JSONValue, pendingHandle: String? = nil) throws -> String {
        // Reuse requires the same process and selected authorization; changed authorization must re-select.
        if let old = targets.first(where: { if case .running(let value, _) = $0.value { return value.pid == identity.pid }; return false }) {
            if case .running(let value, let selected) = old.value, value == identity, selected["id"] == authorization["id"] {
                return old.key
            }
            forget(old.key)
        }
        let id = try pendingHandle ?? identifier("app")
        targets[id] = .running(identity, authorization)
        return id
    }
    func discardSnapshot(_ scope: SnapshotScope) {
        snapshots.removeValue(forKey: scope)
        if let windowID = scope.windowID { observedWindowBounds[scope.appHandle]?.removeValue(forKey: windowID) }
        else { observedWindowBounds.removeValue(forKey: scope.appHandle) }
    }
    private func registerAuxiliary(handle: String, windowID: UInt32?, element: AXUIElement) throws -> (snapshotID: String, elementIndex: Int) {
        let id = try identifier("aux")
        nextAuxiliaryElementIndex += 1
        let index = nextAuxiliaryElementIndex
        let scope = SnapshotScope(appHandle: handle, windowID: windowID)
        auxiliarySnapshots.append(NativeSnapshot(id: id, scope: scope, elements: [index: element], tree: nil))
        if auxiliarySnapshots.count > 32 { auxiliarySnapshots.removeFirst(auxiliarySnapshots.count - 32) }
        return (id, index)
    }
    private func snapshot(_ handle: String, _ id: String) throws -> NativeSnapshot {
        if let result = snapshots.values.first(where: { $0.scope.appHandle == handle && $0.id == id }) { return result }
        if let result = auxiliarySnapshots.first(where: { $0.scope.appHandle == handle && $0.id == id }) { return result }
        throw NativeFailure(code: "STALE_SNAPSHOT", message: "Snapshot expired; read fresh getAccessibilityTree")
    }
    private func element(_ handle: String, _ params: RequestParameters, key: String = "elementId") throws -> AXUIElement {
        if let windowID = try params.optionalWindowID() {
            _ = try NativePlatform.ownedWindow(validateIdentity(handle).pid, windowID)
        }
        let value = try snapshot(handle, params.string("snapshotId"))
        let index = try params.elementIdIndex(key)
        guard let element = value.elements[index] else { throw RequestParameters.invalid("\(key) is absent from the selected snapshot") }
        return element
    }
    /// Resolve click point inside the window, falling back to the visible intersection center for partially clipped elements.
    static func clickPoint(elementBounds: WindowBounds, windowBounds: WindowBounds) -> WindowPoint {
        let centerX = elementBounds.x + elementBounds.width / 2 - windowBounds.x
        let centerY = elementBounds.y + elementBounds.height / 2 - windowBounds.y
        if centerX >= 0 && centerX < windowBounds.width && centerY >= 0 && centerY < windowBounds.height {
            return WindowPoint(x: centerX, y: centerY)
        }
        let left = max(elementBounds.x, windowBounds.x)
        let top = max(elementBounds.y, windowBounds.y)
        let right = min(elementBounds.x + elementBounds.width, windowBounds.x + windowBounds.width)
        let bottom = min(elementBounds.y + elementBounds.height, windowBounds.y + windowBounds.height)
        if right > left && bottom > top {
            return WindowPoint(x: (left + right) / 2 - windowBounds.x, y: (top + bottom) / 2 - windowBounds.y)
        }
        return WindowPoint(x: centerX, y: centerY)
    }
    /// Fast non-throwing check for whether activating this handle is already a no-op.
    func isAlreadyFront(_ handle: String) -> Bool {
        guard let identity = try? validateIdentity(handle), observeSession() == false else { return false }
        return NativePlatform.frontPID() == identity.pid
    }
    /// Conservative fast check for whether show() on this target is already visibly satisfied on the current Space.
    func isAlreadyVisibleForShow(_ params: RequestParameters) async -> Bool {
        guard let handle = params.values["appHandle"]?.string,
              let identity = try? validateIdentity(handle),
              observeSession() == false, AXIsProcessTrusted() else { return false }
        guard (try? await StageManagerShelf.current()) == nil else { return false }
        if (try? ax().boolean(AXUIElementCreateApplication(identity.pid), "AXHidden")) == true { return false }
        let requested = try? params.optionalWindowID()
        let windows = NativePlatform.applicationWindows(identity.pid)
        if let requested {
            guard let info = windows.first(where: { $0.windowID == requested }),
                  info.isOnScreen, info.onCurrentSpace == true else { return false }
            let axWindow = try? ax().exposedWindows(identity.pid).first { $0.id == requested }?.element
            if let axWindow, (try? ax().boolean(axWindow, "AXMinimized")) == true { return false }
            return true
        }
        return windows.contains { $0.layer == 0 && $0.isOnScreen && $0.onCurrentSpace == true }
    }
    private func coordinateSnapshot(_ handle: String, _ params: RequestParameters, _ windowID: UInt32) throws {
        guard let id = try params.optionalString("snapshotId") else { return }
        let value = try snapshot(handle, id)
        if let source = value.scope.windowID, source != windowID {
            throw NativeFailure(code: "STALE_SNAPSHOT", message: "Snapshot belongs to window \(source); read getAccessibilityTree on window \(windowID)")
        }
    }
    private func observedCoordinateWindow(_ handle: String, _ identity: ProcessIdentity, _ windowID: UInt32, budget: inout AXChildRecoveryBudget,
                                          forClick: Bool = false) throws -> (window: WindowInfo, element: AXUIElement?) {
        let target = try ax().coordinateWindow(identity, windowID, budget: &budget, forClick: forClick)
        try WindowGeometry.validateObservedSize(observed: observedWindowBounds[handle]?[windowID], current: target.window.bounds)
        return target
    }
    static var actionResult: JSONValue { .object(["dispatched": .bool(true)]) }
    /// Select the element's default action; Press takes precedence over Pick.
    static func defaultAction(_ advertised: [String]) -> String? {
        advertised.contains("AXPress") ? "AXPress" : advertised.contains("AXPick") ? "AXPick" : nil
    }

    // Only observation failures allow a fresh read. Input failures can follow
    // partial effects and keep their original classification.
    static func observationFailure(_ failure: NativeFailure) -> NativeFailure {
        guard failure.accessibilityError == AXError.invalidUIElement.rawValue
                || failure.accessibilityError == AXError.cannotComplete.rawValue else { return failure }
        return NativeFailure(code: "AX_OBSERVATION_UNAVAILABLE",
                             message: "Accessibility observation failed: \(failure.message). Read fresh state or use a screenshot; do not repeat input automatically",
                             accessibilityError: failure.accessibilityError, attribute: failure.attribute)
    }

    /// What an operation resolved before it acts: where it acts in its window, the window whose bounds place the
    /// events it posts when that differs from the window of its position, and the step that acts.
    private struct ResolvedOperation {
        var pointer: PointerSource = .none
        var route: WindowRoute?
        let perform: () async throws -> DriverOutcome
    }

    /// Where an operation acts in its window, for a request whose `prepare` frame carries pointer input.
    private enum PointerSource {
        /// The operation has no position.
        case none
        case point(WindowRoute, WindowPoint, PointerGesture)
        /// The center of an element of the given process. Its bounds are read only for a `prepare` frame.
        case element(AXUIElement, ProcessIdentity, PointerGesture)
    }

    /// Runs one operation. Every method takes the same steps: `resolve` makes its checks, a request that asked for it
    /// sends its `prepare` frame, and then the resolved step acts. The outcome is a result, or work that the caller
    /// continues.
    func execute(_ method: String, deadline: ContinuousClock.Instant, params: RequestParameters, catalog: ApplicationCatalogSnapshot, installed: InstalledApplication? = nil,
                 trace: ScreenshotTrace? = nil, keyboardActivity: KeyboardActivity? = nil,
                 pointerDown: (@MainActor @Sendable () -> Void)? = nil,
                 sendPrepare: OperationPrepare.Send? = nil) async throws -> DriverOutcome {
        try cancellation.check()
        guard !closed else { throw NativeFailure(code: "NATIVE_CLOSED", message: "Helper is closing") }
        var prepared: WindowRoute?
        return try await OperationPrepare.execute(
            sendPrepare: sendPrepare, deadline: deadline,
            resolve: {
                try await self.resolve(method, deadline: deadline, params: params, catalog: catalog, installed: installed, trace: trace,
                                       keyboardActivity: keyboardActivity, pointerDown: pointerDown)
            },
            target: { operation in
                guard let found = try self.target(of: operation.pointer, params: params) else { return nil }
                prepared = found.route
                return found.target
            },
            verify: { operation in
                try Task.checkCancellation()
                try self.cancellation.check()
                if let prepared { try WindowPointerInput.validateWindow(prepared) }
                if let route = operation.route, route.windowID != prepared?.windowID { try WindowPointerInput.validateWindow(route) }
            },
            perform: { operation in try await operation.perform() })
    }

    /// The pointer input that a request sends in its `prepare` frame, with the window whose bounds place it. A request
    /// carries pointer input only when it names its window; other requests read no bounds here. The center of an
    /// element can lie outside its window; the frame of such an operation carries no pointer input.
    private func target(of pointer: PointerSource, params: RequestParameters) throws -> (target: PointerTarget, route: WindowRoute)? {
        guard params.contains("windowId") else { return nil }
        let route: WindowRoute
        let position: WindowPoint
        let gesture: PointerGesture
        switch pointer {
        case .none: return nil
        case .point(let window, let point, let kind):
            route = window
            position = point
            gesture = kind
        case .element(let element, let identity, let kind):
            guard let id = try params.optionalWindowID(), (try? ax().enclosingWindow(element))?.id == id,
                  let bounds = try? ax().bounds(element),
                  let window = try? NativePlatform.ownedWindow(identity.pid, id) else { return nil }
            route = WindowRoute(owner: identity, windowID: id, bounds: window.bounds)
            position = WindowPoint(x: bounds.x + bounds.width / 2 - window.bounds.x, y: bounds.y + bounds.height / 2 - window.bounds.y)
            gesture = kind
        }
        let target = PointerTarget(windowID: route.windowID, position: position, gesture: gesture)
        guard OperationPrepare.inWindow(target, width: route.bounds.width, height: route.bounds.height) else { return nil }
        return (target, route)
    }

    // Each case makes every check that can refuse the operation before it acts, and returns the step that acts. A read
    // resolves its target and reads in that step. A release is not refused here, so that it reaches its key.
    private func resolve(_ method: String, deadline: ContinuousClock.Instant, params: RequestParameters, catalog: ApplicationCatalogSnapshot,
                         installed: InstalledApplication?, trace: ScreenshotTrace?, keyboardActivity: KeyboardActivity?,
                         pointerDown: (@MainActor @Sendable () -> Void)?) async throws -> ResolvedOperation {
        if method == "getActionSchema" {
            let schema = try ActionSchema.parameter(action: params.string("action"))
            return ResolvedOperation { .result(schema) }
        }
        var recovery = AXChildRecoveryBudget(maxElements: NativeProtocol.elementRange.upperBound, timeout: axTimeout)
        func prepareKey(_ recipient: Int32) -> (() -> Void)? {
            guard let keyboardActivity, let handle = params.values["appHandle"]?.string else { return nil }
            let pid = params.values["useSystemInput"] == .bool(true) ? NativePlatform.frontPID() : recipient
            guard let pid, let process = try? NativePlatform.identity(pid),
                  pid == recipient || keyboardActivity.watchedProcesses.contains(process),
                  let target = keyboardTarget(process) else { return nil }
            return { keyboardActivity.report(target, pid == recipient ? handle : nil, nil) }
        }
        if method == "sendKeyEvent", try params.string("direction") == "up" {
            let handle = try params.string("appHandle")
            let key = try params.string("key")
            let system = try params.optionalBoolean("useSystemInput") ?? false
            return ResolvedOperation {
                let dispatched = try self.inputs().0.keyUp(key, app: handle, useSystemInput: system, preparePost: prepareKey) {
                    try NativePlatform.requireUnlocked(self.observeSession())
                    try NativePlatform.requireAccessibility()
                    return try self.ax().keyboardRecipient(self.validateIdentity(handle), catalog: catalog, budget: &recovery)
                }
                return .result(.object(["dispatched": .bool(dispatched)]))
            }
        }
        let locked = observeSession()
        if method == "getCapabilities" {
            return ResolvedOperation {
                .result(.object(["permissions": .object([
                    "accessibility": .bool(AXIsProcessTrusted()), "screenRecording": .bool(CGPreflightScreenCaptureAccess())]),
                    "sessionLocked": locked.map(JSONValue.bool) ?? .null,
                    "diagnostics": .object([
                        "backgroundPointerRouting": .bool(PIDEventPoster.isBackgroundPointerRoutingAvailable),
                        "privateEventPost": .bool(PIDEventPoster.isPrivatePostAvailable),
                        "spaceInspection": .bool(WindowSpaces.isSpaceInspectionAvailable),
                        "frontProcessInspection": .bool(WindowSpaces.isFrontProcessAvailable),
                        "exactWindowFocus": .bool(ExactWindowFocus.isAvailable),
                    ])]))
            }
        }
        if method == "listApps" {
            let includeBackground = try params.optionalBoolean("includeBackground") ?? false
            let source = includeBackground ? catalog.backgroundSelectableApplications : catalog.selectableApplications
            // listApps enumerates running applications only, so each entry reports its running state.
            return ResolvedOperation {
                .result(.array(source.map { app in
                    var value = app.json.object ?? [:]
                    value["isRunning"] = .bool(true)
                    value["identity"] = app.identity.map(JSONValue.string) ?? .null
                    return .object(value)
                }))
            }
        }
        try NativePlatform.requireUnlocked(locked)
        if method == "getApp" {
            let selector = try params.string("selector")
            return ResolvedOperation { try self.selectApplication(selector, catalog: catalog, installed: installed) }
        }
        let handle = try params.string("appHandle")
        if method == "launchApp" {
            guard let target = targets[handle] else {
                throw NativeFailure(code: "STALE_APP", message: "Application selection expired; call getApp again")
            }
            switch target {
            case .pending(let app, let authorization):
                guard try ApplicationAuthorization.describeInstalled(app) == authorization else {
                    forget(handle)
                    throw NativeFailure(code: "STALE_APP", message: "Application executable changed before launch; select it again")
                }
                guard catalog.selectableApplications.filter(app.matchesProcess).count <= 1 else {
                    forget(handle)
                    throw Self.ambiguousApplication
                }
                return ResolvedOperation { .launch(ApplicationLaunch(handle: handle, application: app, authorization: authorization, source: nil)) }
            case .running(let identity, let authorization):
                do { try NativePlatform.verify(identity) }
                catch { forget(handle); throw error }
                guard let process = catalog.application(identity.pid) else {
                    throw NativeFailure(code: "APP_UNAVAILABLE", message: "Application is no longer running; select the application again")
                }
                let application = try ApplicationDiscovery.installedApplication(for: process)
                try ApplicationAuthorization.requireLaunchSelection(authorization, application: application)
                return ResolvedOperation {
                    .launch(ApplicationLaunch(handle: handle, application: application, authorization: authorization, source: identity))
                }
            }
        }
        let identity = try validateIdentity(handle)
        if method == "listWindows" {
            return ResolvedOperation {
                let windows = NativePlatform.applicationWindows(identity.pid)
                // Remove closed window scopes using the current WindowServer identity set.
                let ids = Set(windows.map(\.windowID))
                self.snapshots = self.snapshots.filter { key, _ in key.appHandle != handle || (key.windowID.map { ids.contains($0) } ?? true) }
                self.auxiliarySnapshots.removeAll { snap in snap.scope.appHandle == handle && (snap.scope.windowID.map { !ids.contains($0) } ?? false) }
                self.observedWindowBounds[handle] = self.observedWindowBounds[handle]?.filter { ids.contains($0.key) }
                return .result(.array(windows.map(\.json)))
            }
        }
        var previousTree: AXTreeBaseline?
        var resolvedSubtreeRoot: (element: AXUIElement, label: String)?
        if method == "getState" {
            let windowID = try params.optionalWindowID()
            let scope = SnapshotScope(appHandle: handle, windowID: windowID)
            if let rootID = try params.optionalString("rootElementId") {
                let rootElement = try element(handle, params, key: "rootElementId")
                resolvedSubtreeRoot = (rootElement, rootID)
            }
            previousTree = snapshots[scope]?.tree
            discardSnapshot(scope)
        }
        if method != "screenshot" { try NativePlatform.requireAccessibility() }
        switch method {
        case "setValue", "performAction", "invoke", "click", "mouseMove", "scroll", "drag", "gesture":
            return try await resolveInput(method, handle: handle, identity: identity, deadline: deadline, params: params,
                                          catalog: catalog, pointerDown: pointerDown)
        case "show":
            let shelf = try await StageManagerShelf.current()
            let show = try await resolveShow(params.optionalWindowID(), owner: identity, access: ax(), cancellation: cancellation,
                                             deadline: deadline, sessionState: sessionState, shelf: shelf)
            return ResolvedOperation {
                let result = try await show()
                _ = try self.validateIdentity(handle)
                try NativePlatform.requireUnlocked(self.observeSession())
                return .result(result)
            }
        case "activate":
            return ResolvedOperation { .foreground(ForegroundPlan(appHandle: handle, identity: identity)) }
        case "getState":
            let window = try params.optionalWindowID()
            if let window { _ = try NativePlatform.ownedWindow(identity.pid, window) }
            let options = try AXTreeReadOptions(params)
            let includeElements = try params.optionalBoolean("includeElements") ?? true
            let showDiff = try params.optionalBoolean("showDiff") ?? false
            let previous = previousTree
            let subtreeRoot = resolvedSubtreeRoot
            return ResolvedOperation {
                try self.readState(handle: handle, identity: identity, window: window, options: options,
                                   includeElements: includeElements, showDiff: showDiff, previousTree: previous,
                                   subtreeRoot: subtreeRoot)
            }
        case "getFocusedElement":
            let window = try params.optionalWindowID()
            if let window { _ = try NativePlatform.ownedWindow(identity.pid, window) }
            let maxValueChars = try params.optionalInteger("maxValueChars", in: 16...100_000)
            return ResolvedOperation {
                let focused: (element: AXUIElement, node: AXTextNode, windowID: UInt32?)?
                do { focused = try self.ax().focusedElement(identity: identity, windowID: window) }
                catch let failure as NativeFailure { throw Self.observationFailure(failure) }
                guard let focused else {
                    return .result(.object(["appHandle": .string(handle),
                        "windowId": window.map { .string(String($0)) } ?? .null, "element": .null]))
                }
                let aux = try self.registerAuxiliary(handle: handle, windowID: focused.windowID, element: focused.element)
                var node = focused.node
                node.index = aux.elementIndex
                return .result(.object([
                    "appHandle": .string(handle),
                    "windowId": focused.windowID.map { .string(String($0)) } ?? .null,
                    "snapshotId": .string(aux.snapshotID),
                    "elementId": .string(String(aux.elementIndex)),
                    "element": AXTreeProjection.elementJSON(index: aux.elementIndex, node: node),
                    "line": .string(AXTextFormatter.line(node, level: 0, details: true, maxValueChars: maxValueChars)),
                ]))
            }
        case "getElementAtPoint":
            let id = try params.windowID()
            let point = try params.point()
            let maxValueChars = try params.optionalInteger("maxValueChars", in: 16...100_000)
            let window = try observedCoordinateWindow(handle, identity, id, budget: &recovery).window
            let route = WindowRoute(owner: identity, windowID: id, bounds: window.bounds)
            try WindowPointerInput.validate(point, in: route)
            return ResolvedOperation {
                let hit: (element: AXUIElement, node: AXTextNode, windowID: UInt32)?
                do { hit = try await self.ax().elementAtPoint(point: point, in: route, deadline: deadline) }
                catch let failure as NativeFailure { throw Self.observationFailure(failure) }
                guard let hit else {
                    return .result(.object(["appHandle": .string(handle), "windowId": .string(String(id)), "element": .null]))
                }
                let aux = try self.registerAuxiliary(handle: handle, windowID: hit.windowID, element: hit.element)
                var node = hit.node
                node.index = aux.elementIndex
                return .result(.object([
                    "appHandle": .string(handle),
                    "windowId": .string(String(hit.windowID)),
                    "snapshotId": .string(aux.snapshotID),
                    "elementId": .string(String(aux.elementIndex)),
                    "element": AXTreeProjection.elementJSON(index: aux.elementIndex, node: node),
                    "line": .string(AXTextFormatter.line(node, level: 0, details: true, maxValueChars: maxValueChars)),
                ]))
            }
        case "waitFor":
            let spec = try prepareWaitFor(handle: handle, identity: identity, params: params)
            return ResolvedOperation { .waitFor(spec) }
        case "batch":
            return ResolvedOperation {
                .result(try await self.executeBatch(handle: handle, params: params, deadline: deadline, catalog: catalog))
            }
        case "screenshot":
            trace?.mark("screen-permission.begin")
            try NativePlatform.requireScreenRecording()
            trace?.mark("screen-permission.end")
            trace?.mark("geometry.before.begin")
            let window = try ax().coordinateWindow(identity, params.windowID(), budget: &recovery, trace: trace).window
            trace?.mark("geometry.before.end")
            let rawCrop = try params.optionalRect("rect")
            var crop: WindowBounds?
            if let rect = rawCrop {
                guard rect.x >= -0.5, rect.y >= -0.5,
                      rect.x + rect.width <= window.bounds.width + 0.5,
                      rect.y + rect.height <= window.bounds.height + 0.5 else {
                    throw RequestParameters.invalid("Screenshot rect must lie within the target window bounds")
                }
                let x = max(0, rect.x)
                let y = max(0, rect.y)
                let width = min(rect.width, window.bounds.width - x)
                let height = min(rect.height, window.bounds.height - y)
                guard width > 0, height > 0 else {
                    throw RequestParameters.invalid("Screenshot rect must have positive intersection with the window")
                }
                crop = WindowBounds(x: x, y: y, width: width, height: height)
            }
            let showsCursor = try params.optionalBoolean("showsCursor") ?? false
            let maxLongEdge = try params.optionalInteger("maxLongEdge", in: 64...8192)
            let target = CaptureTarget(appHandle: handle, process: identity, window: window, recovery: recovery,
                                       crop: crop, showsCursor: showsCursor, maxLongEdge: maxLongEdge)
            return ResolvedOperation { .capture(target) }
        case "listActions":
            let selected = try element(handle, params)
            return ResolvedOperation { .result(.array(try self.ax().listActions(selected).map { .string($0) })) }
        case "paste":
            let text = try params.string("text")
            let format = try params.optionalString("format") ?? "text"
            let maxBytes = try params.integer("maxClipboardBytes", in: 1024...Int.max)
            let readTimeout = Duration.milliseconds(try params.integer("pasteReadTimeoutMs", in: 1...2147483647))
            let maxElements = try params.integer("maxElements", in: NativeProtocol.elementRange)
            let maxDepth = try params.integer("maxDepth", in: NativeProtocol.depthRange)
            let useSystemInput = try params.optionalBoolean("useSystemInput") ?? false
            _ = try ClipboardPaste.content(text: text, format: format, maxBytes: maxBytes)
            // The application's Paste command is found before anything is staged on the clipboard.
            let command: PasteCommand?
            do {
                command = PasteCommand(element: try ax().pasteCommand(identity.pid, maxElements: maxElements, maxDepth: maxDepth))
            } catch let failure as NativeFailure where useSystemInput && failure.code == "UNSUPPORTED" {
                command = nil
            }
            let plan = PastePlan(handle: handle, text: text, format: format, maxBytes: maxBytes, readTimeout: readTimeout,
                                 command: command, useSystemInput: useSystemInput)
            return ResolvedOperation { .paste(plan) }
        case "sendKeyEvent":
            let system = try params.optionalBoolean("useSystemInput") ?? false
            let key = try params.string("key")
            let keyboard = inputs().0
            let recipient = try keyboard.validateKeyDown(key, app: handle, useSystemInput: system) {
                if system { return identity }
                return try ax().keyboardRecipient(identity, catalog: catalog, budget: &recovery)
            }
            return ResolvedOperation {
                try keyboard.keyDown(key, app: handle, useSystemInput: system, preparePost: prepareKey) {
                    if system { return identity }
                    return try recipient ?? self.ax().keyboardRecipient(identity, catalog: catalog, budget: &recovery)
                }
                return .result(Self.actionResult)
            }
        case "typeText", "pressKey":
            let requestedSystem = try params.optionalBoolean("useSystemInput") ?? false
            let keyboard = inputs().0
            if method == "typeText" {
                let recipient = requestedSystem ? identity : try ax().keyboardRecipient(identity, catalog: catalog, budget: &recovery)
                try NativePlatform.verify(recipient)
                let text = try params.string("text")
                let input = try keyboard.resolveText(text, to: recipient.pid, useSystemInput: requestedSystem)
                return ResolvedOperation {
                    let changes = keyboardActivity != nil && !text.isEmpty ? TextFocusChanges(pid: recipient.pid) : nil
                    var activity = TextWindowActivity()
                    try await keyboard.postAsync(input) { last in
                        guard let keyboardActivity else { return }
                        activity.post(last: last, duration: keyboardActivity.duration, changed: changes?.takeChange(),
                                      resolve: { self.keyboardTarget(recipient) }, report: { use in keyboardActivity.report(use.target, handle, use) })
                    }
                    return .result(Self.actionResult)
                }
            }
            let key = try params.string("key")
            let system = requestedSystem || KeyboardInput.isMediaKey(key)
            let repeatCount = try params.optionalInteger("repeat", in: 1...50) ?? 1
            let recipient = system ? identity : try ax().keyboardRecipient(identity, catalog: catalog, budget: &recovery)
            try NativePlatform.verify(recipient)
            let press = try keyboard.resolvePress(key, modifiers: params.modifiers(), to: recipient.pid,
                                                  useSystemInput: system, repeatCount: repeatCount)
            return ResolvedOperation {
                try await keyboard.postAsync(press, willPost: { prepareKey($0)?() })
                return .result(Self.actionResult)
            }
        case "selectText":
            let change = try ax().resolveSelectText(element(handle, params), text: params.string("text"), prefix: params.optionalString("prefix"),
                                                   suffix: params.optionalString("suffix"), mode: params.optionalString("selectionType") ?? "text")
            return ResolvedOperation {
                try self.ax().apply(change)
                return .result(Self.actionResult)
            }
        case "toggleMouse":
            let id = try params.windowID()
            _ = try NativePlatform.ownedWindow(identity.pid, id)
            guard NativePlatform.frontPID() == identity.pid else {
                throw NativeFailure(code: "FOREGROUND_REQUIRED", message: "Pressing a mouse button requires the selected application in front. "
                    + WindowPointerInput.foregroundAdvice(windowID: id, appInFront: false,
                                                          onCurrentSpace: WindowPointerInput.currentSpaceMembership(id)))
            }
            let window = try ax().coordinateWindow(identity, id, budget: &recovery).window
            let route = WindowRoute(owner: identity, windowID: id, bounds: window.bounds)
            let owner = HeldInputs.Owner(connection: connectionID, app: handle)
            if try params.optionalBoolean("useSystemInput") == true {
                let button = try WindowPointerInput.button(params.string("mouseButton"))
                try await SystemPointerInput.validateDown(held: heldInputs, owner: owner, in: route, button: button)
                return ResolvedOperation { .systemButtonDown(route, button) }
            }
            let pointer = inputs().1
            let press = try await pointer.resolveMouseDown(owner: owner, in: route, button: params.string("mouseButton"))
            return ResolvedOperation {
                try pointer.post(press)
                return .result(Self.actionResult)
            }
        default: throw NativeFailure(code: "UNSUPPORTED", message: method)
        }
    }

    /// Selects the application that `selector` names and issues or reuses its handle.
    private func selectApplication(_ selector: String, catalog: ApplicationCatalogSnapshot, installed: InstalledApplication?) throws -> DriverOutcome {
        let regularCandidates = catalog.selectableApplications
        var matches = installed.map { regularCandidates.filter($0.matchesProcess) } ?? regularCandidates.filter { $0.matches(selector) }
        if matches.isEmpty {
            let backgroundCandidates = catalog.backgroundSelectableApplications
            matches = installed.map { backgroundCandidates.filter($0.matchesProcess) } ?? backgroundCandidates.filter { $0.matches(selector) }
        }
        if matches.isEmpty, let installed {
            let authorization = try ApplicationAuthorization.describeInstalled(installed)
            let previous = targets.filter { if case .pending(let app, _) = $0.value { return app.path == installed.path }; return false }
            if let same = previous.first(where: { if case .pending(_, let value) = $0.value { return value == authorization }; return false }) {
                return .result(pendingApplication(installed, handle: same.key, authorization: authorization))
            }
            for (handle, _) in previous { forget(handle) }
            let handle = try identifier("app")
            targets[handle] = .pending(installed, authorization)
            return .result(pendingApplication(installed, handle: handle, authorization: authorization))
        }
        guard !matches.isEmpty else { throw NativeFailure(code: "APP_UNAVAILABLE", message: "No running or installed application matches selector") }
        guard matches.count == 1, let app = matches.first else { throw Self.ambiguousApplication }
        let identity = try NativePlatform.identity(app.pid)
        let authorization = try ApplicationAuthorization.describe(identity, name: app.name ?? selector, expectedExecutablePath: app.executablePath)
        let handle = try acquire(identity, authorization: authorization)
        var response = app.json.object ?? [:]
        response["running"] = .bool(true)
        response["appHandle"] = .string(handle)
        response["authorization"] = authorization
        return .result(.object(response))
    }

    /// Reads the accessibility tree of an application or one of its windows and publishes it as a snapshot.
    private func readState(handle: String, identity: ProcessIdentity, window: UInt32?, options: AXTreeReadOptions,
                           includeElements: Bool, showDiff: Bool, previousTree: AXTreeBaseline?,
                           subtreeRoot: (element: AXUIElement, label: String)?) throws -> DriverOutcome {
        let numbered = showDiff || previousTree != nil
        var projection: AXProjection
        do {
            projection = try ax().project(identity: identity, windowID: window,
                maxElements: options.maxElements, maxDepth: options.maxDepth,
                includeMenus: options.includeMenus, details: options.details, numbered: numbered,
                includeElements: includeElements, maxValueChars: options.maxValueChars,
                filter: options.filter, subtreeRoot: subtreeRoot)
        } catch let failure as NativeFailure {
            throw Self.observationFailure(failure)
        }
        if let window, projection.frame == .noWindowRoot,
           WindowSpaces().memberships(windowIDs: [window])[window]?.onCurrentSpace == false {
            throw NativeFailure(code: "WINDOW_ON_OTHER_SPACE", message: "Accessibility does not expose window \(window) on another Space. Inspect its getScreenshot() and verify the effect of each coordinate input, or ask the user to switch to its Space.")
        }
        _ = try validateIdentity(handle)
        try NativePlatform.requireUnlocked(observeSession())
        try NativePlatform.requireAccessibility()
        if let window { _ = try NativePlatform.ownedWindow(identity.pid, window) }
        try cancellation.check()
        let observedWindows = NativePlatform.applicationWindows(identity.pid)
        let id = try identifier("snapshot")
        let scope = SnapshotScope(appHandle: handle, windowID: window)
        let tree = numbered ? try AXTreeBaseline.observe(&projection, options: options, previous: showDiff ? previousTree : nil,
            windowTitle: window.flatMap { id in observedWindows.first { $0.windowID == id }?.title }, checkCancellation: { try self.cancellation.check() }) : nil
        try cancellation.check()
        snapshots[scope] = NativeSnapshot(id: id, scope: scope, elements: projection.indexed, tree: tree)
        for observed in observedWindows where window == nil || observed.windowID == window {
            observedWindowBounds[handle, default: [:]][observed.windowID] = observed.bounds
        }
        var state: [String: JSONValue] = ["appHandle": .string(handle),
            "windowId": window.map { .string(String($0)) } ?? .null,
            "focusedWindowId": projection.focusedWindowID.map { .string(String($0)) } ?? .null,
            "snapshotId": .string(id), "tree": .string(projection.tree), "elements": .array(projection.elements),
            "windows": .array(observedWindows.map(\.json)), "truncated": .bool(projection.truncated)]
        if projection.hasUnreadableElements { state["hasUnreadableElements"] = .bool(true) }
        return .result(.object(state))
    }

    // Each case makes every check that can fail before input is posted, and returns the step that posts it.
    private func resolveInput(_ method: String, handle: String, identity: ProcessIdentity, deadline: ContinuousClock.Instant,
                              params: RequestParameters, catalog: ApplicationCatalogSnapshot,
                              pointerDown: (@MainActor @Sendable () -> Void)?) async throws -> ResolvedOperation {
        var recovery = AXChildRecoveryBudget(maxElements: NativeProtocol.elementRange.upperBound, timeout: axTimeout)
        func changing(_ change: AXAccess.ElementChange) -> () async throws -> DriverOutcome {
            { try self.ax().apply(change); return .result(Self.actionResult) }
        }
        switch method {
        case "setValue":
            let selected = try element(handle, params)
            let change = try ax().resolveSetAttribute(selected, "AXValue", params.values["value"])
            return ResolvedOperation(pointer: .element(selected, identity, .move), perform: changing(change))
        case "performAction":
            let selected = try element(handle, params)
            let change = try ax().resolveAction(selected, action: params.string("action"), argument: params.values["argument"])
            return ResolvedOperation(pointer: .element(selected, identity, .click(count: 1, holdMs: 0)), perform: changing(change))
        case "invoke":
            let selected = try element(handle, params)
            let advertised = try ax().actions(selected, requireKnown: true)
            // An element without a default action receives nothing, so the operation has no position.
            guard let action = Self.defaultAction(advertised) else {
                return ResolvedOperation { .result(.object(["dispatched": .bool(false)])) }
            }
            try ax().requireEnabled(selected)
            return ResolvedOperation(pointer: .element(selected, identity, .click(count: 1, holdMs: 0)),
                                     perform: changing(.perform(selected, action: action)))
        case "click", "mouseMove":
            let useSystemInput = try params.optionalBoolean("useSystemInput") ?? false
            let holdMs = params.contains("holdMs") ? try params.integer("holdMs", in: 0...maxClickHoldMs) : nil
            let button = try params.optionalString("mouseButton") ?? "left"
            let count = params.contains("clickCount") ? try params.integer("clickCount", in: 1...3) : 1
            guard button == "left" || (["right", "middle", "back", "forward"].contains(button) && count == 1) else {
                throw RequestParameters.invalid("Unsupported mouse button or click count")
            }
            let modifiers = try params.modifiers()
            let window: WindowInfo
            let point: WindowPoint
            var elementWindow: AXUIElement?
            if params.contains("elementId") {
                guard !params.contains("x"), !params.contains("y") else { throw RequestParameters.invalid("Element and coordinate targets cannot be combined") }
                let requestedWindow = try params.optionalWindowID()
                if let requestedWindow { try coordinateSnapshot(handle, params, requestedWindow) }
                let selected = try element(handle, params)
                let enclosing = try ax().enclosingWindow(selected)
                if let requestedWindow, enclosing.id != requestedWindow {
                    throw NativeFailure(code: "STALE_SNAPSHOT", message: "Element belongs to window \(enclosing.id); select that window and read its tree")
                }
                if method == "mouseMove" {
                    _ = try NativePlatform.ownedWindow(identity.pid, enclosing.id)
                    if !useSystemInput {
                        return ResolvedOperation(pointer: .element(selected, identity, .move),
                                                 perform: try resolveHover(selected, windowID: enclosing.id, handle: handle))
                    }
                } else {
                    try ax().requireEnabled(selected)
                }
                elementWindow = enclosing.element
                guard let bounds = try ax().bounds(selected), bounds.width > 0, bounds.height > 0 else { throw NativeFailure(code: "NATIVE_ERROR", message: "Element has no pointer bounds") }
                window = try WindowGeometry.resolve(owner: identity, windowID: enclosing.id) { try ax().bounds(enclosing.element) }
                point = Self.clickPoint(elementBounds: bounds, windowBounds: window.bounds)
            } else {
                let id = try params.windowID()
                try coordinateSnapshot(handle, params, id)
                (window, elementWindow) = try observedCoordinateWindow(handle, identity, id, budget: &recovery, forClick: method == "click")
                point = try params.point()
            }
            let route = WindowRoute(owner: identity, windowID: window.windowID, bounds: window.bounds)
            try WindowPointerInput.validate(point, in: route)
            if method == "mouseMove" {
                if !useSystemInput {
                    let hit = try await ax().hoverElement(at: point, in: route, deadline: deadline)
                    return ResolvedOperation(pointer: .point(route, point, .move),
                                             perform: try resolveHover(hit, windowID: window.windowID, handle: handle))
                }
                try await SystemPointerInput.validateMove(held: heldInputs, owner: .init(connection: connectionID, app: handle),
                                                          in: route, at: point)
                return ResolvedOperation(pointer: .point(route, point, .move)) { .mouseMove(route, point) }
            }
            var clickRoute = route
            if let node = elementWindow,
               let panel = try ax().filePanelRecipient(node, owner: identity, catalog: catalog, budget: &recovery) {
                let serviceWindow = try NativePlatform.ownedWindow(panel.process.pid, panel.windowID)
                guard serviceWindow.bounds == window.bounds else {
                    throw NativeFailure(code: "WINDOW_CHANGED", message: "File panel and its input window have different frames; read fresh window state")
                }
                try NativePlatform.verify(identity)
                try NativePlatform.verify(panel.process)
                clickRoute = WindowRoute(owner: panel.process, windowID: panel.windowID, bounds: serviceWindow.bounds)
            }
            let pointer = inputs().1
            let pressRoute = clickRoute
            try await pointer.validatePress(in: pressRoute, at: point, button: button, modifiers: modifiers, useSystemInput: useSystemInput)
            return ResolvedOperation(pointer: .point(route, point, .click(count: count, holdMs: holdMs ?? 0)), route: pressRoute) {
                try await pointer.click(in: pressRoute, at: point, button: button, count: count, modifiers: modifiers, holdMs: holdMs,
                                        useSystemInput: useSystemInput, pointerDown: pointerDown)
                return .result(Self.actionResult)
            }
        default:
            let id = try params.windowID()
            try coordinateSnapshot(handle, params, id)
            let window = try observedCoordinateWindow(handle, identity, id, budget: &recovery).window
            let route = WindowRoute(owner: identity, windowID: id, bounds: window.bounds)
            let pointer = inputs().1
            if method == "scroll" {
                let unit = try params.optionalString("unit") ?? "line"
                let dx: Int
                let dy: Int
                if unit == "pixel" {
                    dx = try params.optionalInteger("deltaPixelsX", in: -5000...5000) ?? (params.optionalInteger("deltaLinesX", in: -100...100) ?? 0)
                    dy = try params.optionalInteger("deltaPixelsY", in: -5000...5000) ?? (params.optionalInteger("deltaLinesY", in: -100...100) ?? 0)
                } else {
                    dx = try params.optionalInteger("deltaLinesX", in: -100...100) ?? 0
                    dy = try params.optionalInteger("deltaLinesY", in: -100...100) ?? 0
                }
                let point = try params.point()
                let modifiers = try params.modifiers()
                let useSystemInput = try params.optionalBoolean("useSystemInput") ?? false
                try WindowPointerInput.validateScroll(in: route, at: point, deltaLinesX: Int32(dx), deltaLinesY: Int32(dy), unit: unit)
                return ResolvedOperation(pointer: .point(route, point, .move), route: route) {
                    try await pointer.scroll(in: route, at: point, deltaLinesX: Int32(dx), deltaLinesY: Int32(dy),
                                             unit: unit, modifiers: modifiers, useSystemInput: useSystemInput)
                    return .result(Self.actionResult)
                }
            }
            if method == "gesture" {
                let point = try params.point()
                let kind = try params.string("kind")
                let magnification = try params.optionalNumber("magnification")
                let rotation = try params.optionalNumber("rotation")
                let direction = try params.optionalString("direction")
                let useSystemInput = try params.optionalBoolean("useSystemInput") ?? false
                try WindowPointerInput.validate(point, in: route)
                return ResolvedOperation(pointer: .point(route, point, .move), route: route) {
                    try await pointer.gesture(in: route, at: point, kind: kind, magnification: magnification,
                                              rotation: rotation, direction: direction, useSystemInput: useSystemInput)
                    return .result(Self.actionResult)
                }
            }
            let start = try params.point("fromX", "fromY")
            let end = try params.point("toX", "toY")
            let durationMs = try params.integer("durationMs", in: 1...5000)
            let steps = try params.integer("steps", in: 1...240)
            let button = try params.optionalString("mouseButton") ?? "left"
            let modifiers = try params.modifiers()
            let waypoints = try params.optionalWaypoints()
            let targetWindowID = try params.optionalWindowID("targetWindowId")
            let targetAppHandle = try params.optionalString("targetAppHandle")
            var targetRoute: WindowRoute?
            var useSystemInput = try params.optionalBoolean("useSystemInput") ?? false
            if targetWindowID != nil || targetAppHandle != nil {
                guard let destWindowID = targetWindowID else {
                    throw RequestParameters.invalid("Cross-window drag requires targetWindowId")
                }
                let destHandle = targetAppHandle ?? handle
                let destIdentity = try validateIdentity(destHandle)
                let destWindow = try observedCoordinateWindow(destHandle, destIdentity, destWindowID, budget: &recovery).window
                targetRoute = WindowRoute(owner: destIdentity, windowID: destWindowID, bounds: destWindow.bounds)
                useSystemInput = true
            }
            let destinationRoute = targetRoute ?? route
            try WindowPointerInput.validate(start, in: route)
            try WindowPointerInput.validate(end, in: destinationRoute)
            for waypoint in waypoints { try WindowPointerInput.validate(waypoint, in: route) }
            try await pointer.validatePress(in: route, at: start, button: button, modifiers: modifiers, useSystemInput: useSystemInput)
            let finalTargetRoute = targetRoute
            let finalUseSystemInput = useSystemInput
            return ResolvedOperation(pointer: .point(route, start, .drag(to: end, durationMs: durationMs)), route: route) {
                try await pointer.drag(in: route, from: start, to: end, durationMs: durationMs, steps: steps, button: button,
                                       modifiers: modifiers, useSystemInput: finalUseSystemInput, waypoints: waypoints,
                                       targetRoute: finalTargetRoute, pointerDown: pointerDown)
                return .result(Self.actionResult)
            }
        }
    }

    private func prepareWaitFor(handle: String, identity: ProcessIdentity, params: RequestParameters) throws -> AXWaitSpec {
        let event = try params.string("event")
        guard AXWaitObserver.supportedEvents.contains(event) else {
            throw RequestParameters.invalid("Unsupported waitFor event: \(event)")
        }
        let windowID = try params.optionalWindowID()
        let titleContains = try params.optionalString("titleContains")
        let timeoutMs = try params.optionalInteger("timeoutMs", in: 50...30_000) ?? 5000
        let targetElement: AXUIElement?
        if params.contains("elementId") {
            targetElement = try element(handle, params)
        } else if let windowID {
            var recovery = AXChildRecoveryBudget(maxElements: NativeProtocol.elementRange.upperBound, timeout: axTimeout)
            targetElement = try? ax().windowElement(windowID, owner: identity, budget: &recovery, requireComplete: false)
        } else {
            targetElement = nil
        }
        return AXWaitSpec(identity: identity, event: event, windowID: windowID,
                          targetElement: targetElement, titleContains: titleContains, timeoutMs: timeoutMs)
    }

    private static let batchAllowedOps: Set<String> = [
        "pressKey", "typeText", "click", "scroll", "invoke", "setValue", "selectText", "waitFor", "sleep",
    ]
    private static let batchKeyboardOps: Set<String> = ["pressKey", "typeText"]

    private func executeBatch(handle: String, params: RequestParameters, deadline: ContinuousClock.Instant,
                              catalog: ApplicationCatalogSnapshot) async throws -> JSONValue {
        let rawSteps = try params.array("steps")
        guard !rawSteps.isEmpty, rawSteps.count <= 20 else {
            throw RequestParameters.invalid("batch steps must contain 1...20 entries")
        }
        let stopOnError = try params.optionalBoolean("stopOnError") ?? true
        let inheritedWindow = params.values["windowId"]
        let inheritedSnapshot = params.values["snapshotId"]
        var results: [JSONValue] = []
        var completed = 0
        var dispatched = false
        for (index, rawStep) in rawSteps.enumerated() {
            try cancellation.check()
            guard var stepObject = rawStep.object, let op = stepObject["op"]?.string else {
                throw RequestParameters.invalid("Batch step \(index) must be an object with string op")
            }
            guard Self.batchAllowedOps.contains(op) else {
                throw RequestParameters.invalid("Unsupported batch step op: \(op)")
            }
            stepObject.removeValue(forKey: "op")
            do {
                let stepResult: JSONValue
                if op == "sleep" {
                    guard Set(stepObject.keys) == ["ms"], let rawMs = stepObject["ms"]?.number, rawMs.isFinite,
                          rawMs.rounded(.towardZero) == rawMs, rawMs >= 1, rawMs <= 5000 else {
                        throw RequestParameters.invalid("sleep step requires integer ms in 1...5000")
                    }
                    try await Task.sleep(for: .milliseconds(Int(rawMs)))
                    stepResult = .object(["sleptMs": .number(rawMs)])
                } else {
                    if stepObject["appHandle"] == nil { stepObject["appHandle"] = .string(handle) }
                    if stepObject["windowId"] == nil, let inheritedWindow, !Self.batchKeyboardOps.contains(op) {
                        stepObject["windowId"] = inheritedWindow
                    }
                    if stepObject["snapshotId"] == nil, let inheritedSnapshot,
                       ["click", "scroll", "invoke", "setValue", "selectText", "waitFor"].contains(op) {
                        stepObject["snapshotId"] = inheritedSnapshot
                    }
                    let stepParams = try RequestParameters(method: op, values: stepObject)
                    let outcome = try await execute(op, deadline: deadline, params: stepParams, catalog: catalog)
                    switch outcome {
                    case .result(let value):
                        stepResult = value
                        if value["dispatched"] == .bool(true) { dispatched = true }
                    case .waitFor(let spec):
                        stepResult = try await AXWaitObserver.wait(spec, cancellation: cancellation)
                    default:
                        throw NativeFailure(code: "UNSUPPORTED", message: "Batch step \(op) produced an unsupported outcome")
                    }
                }
                completed += 1
                results.append(.object(["index": .number(Double(index)), "op": .string(op), "ok": .bool(true), "result": stepResult]))
            } catch let failure as NativeFailure {
                if failure.code == "NATIVE_CANCELLED" || failure.code == "NATIVE_TIMEOUT" { throw failure }
                let errorRecord = JSONValue.object(["index": .number(Double(index)), "op": .string(op),
                                                    "code": .string(failure.code), "message": .string(failure.message)])
                results.append(.object(["index": .number(Double(index)), "op": .string(op), "ok": .bool(false), "error": errorRecord]))
                if stopOnError {
                    return .object(["completed": .number(Double(completed)), "total": .number(Double(rawSteps.count)),
                                    "dispatched": .bool(dispatched), "results": .array(results), "error": errorRecord])
                }
            }
        }
        return .object(["completed": .number(Double(completed)), "total": .number(Double(rawSteps.count)),
                        "dispatched": .bool(dispatched), "results": .array(results)])
    }

    private func keyboardTarget(_ process: ProcessIdentity) -> ActivityTarget? {
        guard let id = try? keyFocus.focusedWindowID(process.pid),
              ExternalInputMonitor.windowOwner(id) == process.pid else { return nil }
        return ActivityTarget(process: process, windowID: id)
    }

    func performPaste(_ plan: PastePlan, observeWindow: Bool, beforeDispatch: @MainActor @Sendable () throws -> Void) async throws -> ActivityTarget? {
        let identity = try validateIdentity(plan.handle)
        try await beforeDispatch()
        try cancellation.check()
        _ = try validateIdentity(plan.handle)
        try NativePlatform.requireUnlocked(observeSession())
        let target = observeWindow ? keyboardTarget(identity) : nil
        if let command = plan.command {
            try ax().perform(command.element, "AXPress")
        } else {
            // Fallback for apps without a standard AXMenuBar Paste item (e.g. Electron/custom UI) when system input is authorized.
            try await inputs().0.pressKeyAsync("v", modifiers: ["cmd"], to: identity.pid, useSystemInput: true)
        }
        return target
    }

    private static let ambiguousApplication = NativeFailure(code: "AMBIGUOUS_APP", message: "Select an exact PID from listApps")

    private func pendingApplication(_ app: InstalledApplication, handle: String, authorization: JSONValue) -> JSONValue {
        var value: [String: JSONValue] = ["appHandle": .string(handle), "running": .bool(false), "name": .string(app.name), "authorization": authorization]
        if let bundleID = app.bundleID { value["bundleId"] = .string(bundleID) }
        return .object(value)
    }
    func finishLaunch(_ plan: ApplicationLaunch, pid: Int32, catalog: ApplicationCatalogSnapshot) throws -> JSONValue {
        if let source = plan.source {
            try cancellation.check()
            guard try validateIdentity(plan.handle) == source else {
                throw NativeFailure(code: "STALE_APP", message: "Application process changed during launch; select the application again")
            }
            guard pid > 0 else { throw NativeFailure(code: "APP_UNAVAILABLE", message: "Application exited during launch") }
            return Self.actionResult
        }
        do {
            try cancellation.check()
            guard case .pending(let app, let original)? = targets[plan.handle], app == plan.application, original == plan.authorization,
                  try ApplicationAuthorization.describeInstalled(app) == original else {
                throw NativeFailure(code: "STALE_APP", message: "Application selection changed during launch")
            }
            guard !catalog.selectableApplications.contains(where: { $0.pid != pid && app.matchesProcess($0) }) else {
                throw Self.ambiguousApplication
            }
            let identity = try NativePlatform.identity(pid)
            let actual = try ApplicationAuthorization.describe(identity, name: app.name, expectedExecutablePath: app.executablePath)
            if actual["id"] != original["id"] {
                throw NativeFailure(code: "STALE_APP", message: "Launched application does not match the approved application identity")
            }
            guard try acquire(identity, authorization: actual, pendingHandle: plan.handle) == plan.handle else {
                throw NativeFailure(code: "STALE_APP", message: "This connection already has a handle for this process. Use the existing handle or retrieve it with getApp")
            }
            var value: [String: JSONValue] = ["appHandle": .string(plan.handle), "running": .bool(true), "name": .string(app.name)]
            if let bundleID = app.bundleID { value["bundleId"] = .string(bundleID) }
            return .object(value)
        } catch {
            forget(plan.handle)
            throw error
        }
    }

    func foregroundObservation(_ plan: ForegroundPlan) throws -> ForegroundObservation {
        _ = try validateIdentity(plan.appHandle)
        try NativePlatform.requireUnlocked(observeSession())
        let top = NativePlatform.frontWindow()
        return ForegroundObservation(frontPID: NativePlatform.frontPID(), focusedWindowID: try ax().focusedWindowID(plan.identity.pid),
                                     frontWindowID: top?.windowID, frontWindowPID: top?.pid)
    }
    func finishCapture(_ target: CaptureTarget, image: CapturedPNG, trace: ScreenshotTrace? = nil) async throws -> JSONValue {
        trace?.mark("postflight.begin")
        try cancellation.check()
        let identity = try validateIdentity(target.appHandle)
        guard identity == target.process else { throw NativeFailure(code: "STALE_APP", message: "Capture process identity changed") }
        try NativePlatform.requireUnlocked(observeSession())
        try NativePlatform.requireScreenRecording()
        trace?.mark("geometry.after.begin")
        var recovery = target.recovery
        let after = try ax().coordinateWindow(identity, target.window.windowID, budget: &recovery, trace: trace).window
        trace?.mark("geometry.after.end")
        guard after.bounds == target.window.bounds else { throw NativeFailure(code: "WINDOW_CHANGED", message: "Window moved or resized during capture; observe again") }
        observedWindowBounds[target.appHandle, default: [:]][after.windowID] = after.bounds
        trace?.mark("base64.begin")
        let encoded = await Task.detached(priority: .userInitiated) { image.bytes.base64EncodedString() }.value
        trace?.mark("base64.end")
        trace?.mark("postflight.end")
        var result: [String: JSONValue] = ["mimeType": .string("image/png"), "data": .string(encoded),
            "pixelWidth": .number(Double(image.width)), "pixelHeight": .number(Double(image.height)), "bounds": after.bounds.json,
            "coordinateSpace": .string("window-points"), "windowId": .string(String(after.windowID))]
        if let crop = target.crop { result["cropBounds"] = crop.json }
        return .object(result)
    }
    static func mouseMoveResult(route: String, pointerMoved: Bool) -> JSONValue {
        .object(["dispatched": .bool(true), "hoverRoute": .string(route), "systemPointerMoved": .bool(pointerMoved)])
    }
    func shutdown() {
        closed = true; snapshots.removeAll(); auxiliarySnapshots.removeAll(); observedWindowBounds.removeAll(); targets.removeAll(); hovers.removeAll()
        access = nil; keyboard = nil; pointer = nil
    }
}
