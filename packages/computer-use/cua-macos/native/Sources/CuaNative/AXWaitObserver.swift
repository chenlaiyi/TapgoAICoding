// Native AXObserver-backed wait primitive on the main RunLoop with token-guarded cleanup.
import ApplicationServices
import CoreFoundation
import Foundation

struct AXWaitSpec: @unchecked Sendable {
    let identity: ProcessIdentity
    let event: String
    let windowID: UInt32?
    let targetElement: AXUIElement?
    let titleContains: String?
    let timeoutMs: Int
}

private final class AXWaitEntry {
    let observer: AXObserver
    let source: CFRunLoopSource
    let registrations: [(AXUIElement, CFString)]
    let spec: AXWaitSpec
    let started: ContinuousClock.Instant
    let continuation: CheckedContinuation<JSONValue, any Error>
    var timerTask: Task<Void, Never>?
    var settled = false

    init(observer: AXObserver, source: CFRunLoopSource, registrations: [(AXUIElement, CFString)],
         spec: AXWaitSpec, started: ContinuousClock.Instant,
         continuation: CheckedContinuation<JSONValue, any Error>) {
        self.observer = observer
        self.source = source
        self.registrations = registrations
        self.spec = spec
        self.started = started
        self.continuation = continuation
    }
}

/// UnsafePointer/CFRunLoop observer bridge isolated to MainActor; integer tokens prevent dangling pointer dereferences.
@MainActor enum AXWaitObserver {
    private static var nextToken: UInt = 1
    private static var active: [UInt: AXWaitEntry] = [:]

    nonisolated static let supportedEvents: Set<String> = [
        "windowCreated", "windowClosed", "focusChanged", "windowFocusChanged", "titleChanged", "valueChanged", "uiChanged",
    ]

    nonisolated static func notifications(for event: String) -> [String] {
        switch event {
        case "windowCreated": [kAXWindowCreatedNotification]
        case "windowClosed": [kAXUIElementDestroyedNotification]
        case "focusChanged": [kAXFocusedUIElementChangedNotification]
        case "windowFocusChanged": [kAXFocusedWindowChangedNotification]
        case "titleChanged": [kAXTitleChangedNotification]
        case "valueChanged": [kAXValueChangedNotification]
        case "uiChanged": [
            kAXLayoutChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
            kAXValueChangedNotification, kAXTitleChangedNotification,
        ]
        default: []
        }
    }

    static func wait(_ spec: AXWaitSpec, cancellation: CancellationLatch) async throws -> JSONValue {
        try cancellation.check()
        try NativePlatform.verify(spec.identity)
        let started = ContinuousClock.now
        if let immediate = immediateMatch(spec) { return immediate }
        let names = notifications(for: spec.event)
        guard !names.isEmpty else {
            throw RequestParameters.invalid("Unsupported waitFor event: \(spec.event)")
        }

        var created: AXObserver?
        let createStatus = AXObserverCreate(spec.identity.pid, axWaitCallback, &created)
        guard createStatus == .success, let observer = created else {
            throw NativeFailure(code: createStatus == .apiDisabled ? "PERMISSION_DENIED" : "NATIVE_ERROR",
                                message: "Could not create AXObserver (error \(createStatus.rawValue))")
        }
        let token = allocateToken()
        let refcon = UnsafeMutableRawPointer(bitPattern: token)
        let app = AXUIElementCreateApplication(spec.identity.pid)
        let observeTarget: AXUIElement
        if let explicit = spec.targetElement {
            observeTarget = explicit
        } else {
            observeTarget = app
        }
        var registered: [(AXUIElement, CFString)] = []
        for name in names {
            let cfName = name as CFString
            let status = AXObserverAddNotification(observer, observeTarget, cfName, refcon)
            if status == .success || status == .notificationAlreadyRegistered {
                registered.append((observeTarget, cfName))
            } else if status == .apiDisabled {
                for (element, registeredName) in registered {
                    AXObserverRemoveNotification(observer, element, registeredName)
                }
                throw NativeFailure(code: "PERMISSION_DENIED", message: "Accessibility permission is required for waitFor")
            }
        }
        guard !registered.isEmpty else {
            throw NativeFailure(code: "UNSUPPORTED", message: "Application does not support AX notifications for \(spec.event)")
        }

        let source = AXObserverGetRunLoopSource(observer)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, any Error>) in
                let entry = AXWaitEntry(observer: observer, source: source, registrations: registered,
                                        spec: spec, started: started, continuation: continuation)
                active[token] = entry
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                entry.timerTask = Task { @MainActor in
                    let deadline = started + .milliseconds(spec.timeoutMs)
                    while ContinuousClock.now < deadline {
                        if cancellation.isCancelled || Task.isCancelled {
                            finish(token: token, outcome: .failure(NativeFailure(code: "NATIVE_CANCELLED", message: "waitFor cancelled")))
                            return
                        }
                        do {
                            try NativePlatform.verify(spec.identity)
                        } catch let failure as NativeFailure {
                            if spec.event == "windowClosed" {
                                finish(token: token, outcome: .success(matchedPayload(spec: spec, notification: kAXUIElementDestroyedNotification,
                                                                                      elapsedMs: elapsed(since: started), windowID: spec.windowID,
                                                                                      title: nil, role: nil, value: nil, alreadyPresent: false)))
                            } else {
                                finish(token: token, outcome: .failure(failure))
                            }
                            return
                        } catch {
                            finish(token: token, outcome: .failure(error))
                            return
                        }
                        if spec.event == "windowClosed", let targetWindow = spec.windowID,
                           NativePlatform.windowInfo(for: targetWindow)?.pid != spec.identity.pid {
                            finish(token: token, outcome: .success(matchedPayload(spec: spec, notification: kAXUIElementDestroyedNotification,
                                                                                  elapsedMs: elapsed(since: started), windowID: targetWindow,
                                                                                  title: nil, role: nil, value: nil, alreadyPresent: false)))
                            return
                        }
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        let slice = min(remaining, .milliseconds(150))
                        guard slice > .zero else { break }
                        do { try await Task.sleep(for: slice) } catch {
                            finish(token: token, outcome: .failure(NativeFailure(code: "NATIVE_CANCELLED", message: "waitFor cancelled")))
                            return
                        }
                    }
                    finish(token: token, outcome: .success(.object([
                        "matched": .bool(false),
                        "event": .string(spec.event),
                        "elapsedMs": .number(Double(elapsed(since: started))),
                    ])))
                }
            }
        } onCancel: {
            Task { @MainActor in
                finish(token: token, outcome: .failure(NativeFailure(code: "NATIVE_CANCELLED", message: "waitFor cancelled")))
            }
        }
    }

    private static func allocateToken() -> UInt {
        let token = nextToken
        nextToken = nextToken == UInt.max ? 1 : nextToken + 1
        return token
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        return max(0, Int((duration / .milliseconds(1)).rounded()))
    }

    private static func immediateMatch(_ spec: AXWaitSpec) -> JSONValue? {
        if spec.event == "windowClosed", let windowID = spec.windowID {
            let info = NativePlatform.windowInfo(for: windowID)
            if info == nil || info?.pid != spec.identity.pid {
                return matchedPayload(spec: spec, notification: kAXUIElementDestroyedNotification, elapsedMs: 0,
                                      windowID: windowID, title: nil, role: nil, value: nil, alreadyPresent: true)
            }
            return nil
        }
        if let needle = spec.titleContains, !needle.isEmpty,
           spec.event == "windowCreated" || spec.event == "titleChanged" {
            let windows = NativePlatform.applicationWindows(spec.identity.pid)
            if let hit = windows.first(where: { win in
                (spec.windowID == nil || win.windowID == spec.windowID) && win.title.localizedCaseInsensitiveContains(needle)
            }) {
                let notification = spec.event == "windowCreated" ? kAXWindowCreatedNotification : kAXTitleChangedNotification
                return matchedPayload(spec: spec, notification: notification, elapsedMs: 0,
                                      windowID: hit.windowID, title: hit.title, role: "AXWindow", value: nil, alreadyPresent: true)
            }
        }
        return nil
    }

    fileprivate static func handleNotification(token: UInt, element: AXUIElement, notification: String) {
        guard let entry = active[token], !entry.settled else { return }
        let spec = entry.spec
        let title = copyString(element, kAXTitleAttribute)
        let role = copyString(element, kAXRoleAttribute)
        let value = copyString(element, kAXValueAttribute)
        let eventWindowID = copyWindowID(element)
        if let expectedWindow = spec.windowID, let eventWindowID, eventWindowID != expectedWindow { return }
        if let needle = spec.titleContains, !needle.isEmpty {
            let matchesTitle = title?.localizedCaseInsensitiveContains(needle) == true
            if !matchesTitle {
                if let eventWindowID, let win = NativePlatform.windowInfo(for: eventWindowID),
                   win.title.localizedCaseInsensitiveContains(needle) {
                    // WindowServer title matched even when AXTitle was empty.
                } else {
                    return
                }
            }
        }
        finish(token: token, outcome: .success(matchedPayload(spec: spec, notification: notification,
                                                              elapsedMs: elapsed(since: entry.started),
                                                              windowID: eventWindowID ?? spec.windowID,
                                                              title: title, role: role, value: value, alreadyPresent: false)))
    }

    private static func finish(token: UInt, outcome: Result<JSONValue, any Error>) {
        guard let entry = active.removeValue(forKey: token), !entry.settled else { return }
        entry.settled = true
        entry.timerTask?.cancel()
        entry.timerTask = nil
        for (element, name) in entry.registrations {
            AXObserverRemoveNotification(entry.observer, element, name)
        }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.source, .commonModes)
        switch outcome {
        case .success(let value): entry.continuation.resume(returning: value)
        case .failure(let error): entry.continuation.resume(throwing: error)
        }
    }

    private static func matchedPayload(spec: AXWaitSpec, notification: String, elapsedMs: Int,
                                       windowID: UInt32?, title: String?, role: String?, value: String?,
                                       alreadyPresent: Bool) -> JSONValue {
        var payload: [String: JSONValue] = [
            "matched": .bool(true),
            "event": .string(spec.event),
            "notification": .string(notification),
            "elapsedMs": .number(Double(elapsedMs)),
        ]
        if alreadyPresent { payload["alreadyPresent"] = .bool(true) }
        if let windowID { payload["windowId"] = .string(String(windowID)) }
        if let title { payload["title"] = .string(title) }
        if let role { payload["role"] = .string(role) }
        if let value { payload["value"] = .string(AXTextFormatter.truncate(value, maxChars: 500)) }
        return .object(payload)
    }

    private static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let value = raw, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as? String
    }

    private static let axGetWindow: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY | RTLD_LOCAL),
              let sym = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: GetWindow.self)
    }()

    private static func copyWindowID(_ element: AXUIElement) -> UInt32? {
        guard let fn = axGetWindow else { return nil }
        var id: CGWindowID = 0
        guard fn(element, &id) == .success, id != 0 else { return nil }
        return id
    }
}

private let axWaitCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let token = UInt(bitPattern: refcon)
    let name = notification as String
    nonisolated(unsafe) let target = element
    MainActor.assumeIsolated {
        AXWaitObserver.handleNotification(token: token, element: target, notification: name)
    }
}
