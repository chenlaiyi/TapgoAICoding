// Pointer event fields and pacing follow DSH's MIT-licensed Cua Driver adaptation.
import CoreGraphics
import Dispatch
import Foundation

/// Window-local gestures for a route whose owner and process generation the caller has validated.
final class WindowPointerInput {
    private struct MousePair {
        let down: CGEvent
        let up: CGEvent
    }

    struct DragStep {
        let movement: CGEvent
        let release: CGEvent
    }

    private let held: HeldInputs
    private let poster: PIDEventPoster
    private let systemKeyboard: SystemKeyboardInput
    private let checkCancellation: @Sendable () throws -> Void

    init(poster: PIDEventPoster, held: HeldInputs = HeldInputs(), systemKeyboard: SystemKeyboardInput? = nil, checkCancellation: @escaping @Sendable () throws -> Void = {}) {
        self.poster = poster
        self.held = held
        self.systemKeyboard = systemKeyboard ?? SystemKeyboardInput(post: held.systemEvents.post)
        self.checkCancellation = checkCancellation
    }

    /// Requested movement time is distributed across every validated drag segment.
    static func dragStepInterval(durationMs: Int, steps: Int) -> TimeInterval {
        Double(durationMs) / Double(steps) / 1000
    }

    static func validateWindow(_ route: WindowRoute) throws {
        try NativePlatform.verify(route.owner)
        try NativePlatform.requireUnlocked(NativePlatform.sessionLocked())
        let current = try NativePlatform.ownedWindow(route.owner.pid, route.windowID)
        guard current.bounds == route.bounds else {
            throw NativeFailure(code: "WINDOW_CHANGED", message: "Window moved or resized before pointer input; read fresh state")
        }
    }

    @MainActor static func checkSystemHit(_ route: WindowRoute, at screen: CGPoint, gesture: PointerObstruction.Gesture,
                                          allowedRoutes: [WindowRoute] = [], tolerateDragPreview: Bool = false) throws {
        let hitWindowID = NativePlatform.mouseWindow(at: screen)
        if NativePlatform.frontPID() == route.owner.pid && hitWindowID == Int(route.windowID) { return }
        // Cross-window system drags may enter an explicitly authorized destination window.
        if allowedRoutes.contains(where: { Int($0.windowID) == hitWindowID }) { return }
        // During an active system drag, transient drag-preview / floating windows above layer 0 (owned by the app or system drag server) must not abort the gesture mid-flight.
        if tolerateDragPreview, hitWindowID > 0, let hit = NativePlatform.windowInfo(for: UInt32(hitWindowID)) {
            if hit.layer > 0 && (hit.pid == route.owner.pid || allowedRoutes.contains(where: { $0.owner.pid == hit.pid }) || hit.appName == "Dock" || hit.appName == "Window Server") {
                return
            }
        }
        try requireSystemPointerTarget(route, at: screen, frontPID: NativePlatform.frontPID(), hitWindowID: hitWindowID,
                                       onCurrentSpace: currentSpaceMembership(route.windowID)) {
            PointerObstruction.observe(hitWindowID: hitWindowID, route: route, at: screen, gesture: gesture)
        }
    }

    /// Input-transparent windows do not obscure a target; AppKit owns mouse hit testing.
    /// A foreground mismatch or a point outside the window is FOREGROUND_REQUIRED; another receiver inside it is WINDOW_OBSCURED.
    static func requireSystemPointerTarget(_ route: WindowRoute, at screen: CGPoint, frontPID: Int32?, hitWindowID: Int,
                                           onCurrentSpace: Bool?, obstruction: () -> PointerObstruction) throws {
        if frontPID == route.owner.pid, hitWindowID == Int(route.windowID) { return }
        let bounds = route.bounds
        let inside = screen.x >= bounds.x && screen.x < bounds.x + bounds.width && screen.y >= bounds.y && screen.y < bounds.y + bounds.height
        guard frontPID == route.owner.pid, inside else {
            let advice = foregroundAdvice(windowID: route.windowID, appInFront: frontPID == route.owner.pid, onCurrentSpace: onCurrentSpace)
            throw NativeFailure(code: "FOREGROUND_REQUIRED", message: "Pointer input requires foreground PID \(route.owner.pid) and mouse-hit window \(route.windowID); observed foreground PID \(frontPID.map(String.init) ?? "unknown") and mouse-hit window \(hitWindowID). \(advice)")
        }
        throw obstruction().failure
    }

    static func currentSpaceMembership(_ windowID: UInt32) -> Bool? {
        WindowSpaces().memberships(windowIDs: [windowID])[windowID]?.onCurrentSpace
    }

    /// Bringing a window on another Space forward switches Spaces, so that choice stays with the user.
    static func foregroundAdvice(windowID: UInt32, appInFront: Bool, onCurrentSpace: Bool?) -> String {
        if onCurrentSpace == false {
            return "Window \(windowID) is on another Space. Use a window on the current Space, or ask the user to switch to the Space of window \(windowID), then observe again"
        }
        return appInFront ? "Use performAction with an advertised AXRaise on window \(windowID), then observe again"
            : "Call app.activate(), then observe again"
    }

    /// Accessibility hover fails either because no element was resolved at the coordinate or because the resolved
    /// element and its ancestors lack alternate UI actions; a window on another Space keeps that choice with the user.
    static func hoverUnavailableMessage(windowID: UInt32, foundElement: Bool, onCurrentSpace: Bool?) -> String {
        let outcome = "No input was sent and the pointer did not move."
        if !foundElement {
            if onCurrentSpace == false {
                return "Accessibility has no element at this point because window \(windowID) is on another Space. \(outcome) Use a window on the current Space, or ask the user to switch to the Space of window \(windowID)."
            }
            return "Accessibility has no element at this point in window \(windowID), or the point is outside every window of the app on the current Space. \(outcome) If window \(windowID) is on another Space, use a window on the current Space or ask the user to switch to the Space of window \(windowID); otherwise use mouseMove with an elementId of an available control, or use click or drag."
        }
        let missingActions = "No enabled element at this target or in its ancestors offers both AXShowAlternateUI and AXShowDefaultUI."
        if onCurrentSpace == false {
            return "\(missingActions) \(outcome) Window \(windowID) is on another Space; use a window on the current Space or ask the user to switch to the Space of window \(windowID)."
        }
        return "\(missingActions) \(outcome) Use click on an available control or performAction with an action from listActions."
    }

    /// A button press at the current pointer position that passed every check made before it; `post` sends its down event.
    struct MouseDown {
        fileprivate let owner: HeldInputs.Owner
        fileprivate let route: WindowRoute
        fileprivate let button: CGMouseButton
        fileprivate let down: CGEvent
        fileprivate let up: CGEvent
    }

    /// Validate a button press at the current pointer position and prepare its events, before anything is posted.
    /// `post` checks again, under the lock that records the press, that no conflicting button is held.
    func resolveMouseDown(owner: HeldInputs.Owner, in route: WindowRoute, button: String,
                          isolation: isolated (any Actor)? = #isolation) async throws -> MouseDown {
        let selected = try Self.button(button)
        try Self.validateWindow(route)
        guard let screen = CGEvent(source: nil)?.location else {
            throw NativeFailure(code: "NATIVE_ERROR", message: "Could not read the current pointer position")
        }
        try await Self.checkSystemHit(route, at: screen, gesture: .currentPointer)
        let point = WindowPoint(x: screen.x - route.bounds.x, y: screen.y - route.bounds.y)
        let heldFlags = held.snapshot(pid: route.owner.pid, system: false).values.reduce(CGEventFlags()) { $0.union($1) }
        let pair = try mousePair(source: CGEventSource.agentInput(), route: route, screen: screen, local: point,
                                 button: selected, clickState: 1, group: Self.clickGroup(), flags: heldFlags)
        try held.requirePointerAvailable(route: route, button: selected, system: false, owner: owner)
        return MouseDown(owner: owner, route: route, button: selected, down: pair.down, up: pair.up)
    }

    /// Save the exact window release before posting the down event.
    func post(_ press: MouseDown) throws {
        try checkCancellation()
        let poster = self.poster
        let route = press.route
        try held.pointerDown(owner: press.owner, route: route, button: press.button, system: false, down: press.down, up: press.up,
                             post: { poster.post($0, to: route.owner.pid) }, prepareRelease: { event in
            guard let screen = CGEvent(source: nil)?.location else { return }
            let current: WindowInfo
            do { current = try NativePlatform.ownedWindow(route.owner.pid, route.windowID) }
            catch let error as NativeFailure where error.code == "WINDOW_UNAVAILABLE" { return }
            event.location = screen
            try poster.stampWindow(event, pid: route.owner.pid, windowID: route.windowID,
                                   point: WindowPoint(x: screen.x - current.bounds.x, y: screen.y - current.bounds.y))
        })
    }

    /// Refuses a click or drag that cannot start, before anything is posted: its first point, its button and
    /// modifiers, input that another operation holds, and for system input the window that would receive it.
    func validatePress(in route: WindowRoute, at point: WindowPoint, button: String, modifiers: [String],
                        useSystemInput: Bool, isolation: isolated (any Actor)? = #isolation) async throws {
        try Self.validate(point, in: route)
        try held.requirePointerAvailable(route: route, button: Self.button(button), system: useSystemInput)
        _ = try KeyboardInput.modifierFlags(modifiers)
        if useSystemInput { try await Self.validateSystemPress(route, at: Self.screenPoint(point, in: route)) }
    }

    /// Refuses system input that would not reach `route` at `screen`: the window changed, another window receives the
    /// pointer there, or a mouse button is physically down.
    private static func validateSystemPress(_ route: WindowRoute, at screen: CGPoint,
                                            isolation: isolated (any Actor)? = #isolation) async throws {
        try validateWindow(route)
        try await checkSystemHit(route, at: screen, gesture: .target)
        try requireReleasedButtons()
    }

    /// Post balanced mouse presses; system input also holds and releases the requested keyboard modifiers.
    func click(in route: WindowRoute, at point: WindowPoint, button: String, count: Int, modifiers: [String] = [],
               holdMs: Int? = nil, useSystemInput: Bool = false, pointerDown: (@MainActor @Sendable () -> Void)? = nil, isolation: isolated (any Actor)? = #isolation) async throws {
        try checkCancellation()
        try Self.validate(point, in: route)
        guard (button == "left" && (1...3).contains(count)) || (["right", "middle", "back", "forward"].contains(button) && count == 1) else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Unsupported mouse button or click count")
        }
        try await validatePress(in: route, at: point, button: button, modifiers: modifiers, useSystemInput: useSystemInput)
        let source = try CGEventSource.agentInput()
        let selectedButton = try Self.button(button)
        var flags = try KeyboardInput.modifierFlags(modifiers)
        if useSystemInput {
            flags.formUnion(CGEventSource.flagsState(.combinedSessionState))
        } else {
            for flag in held.snapshot(pid: route.owner.pid, system: false).values { flags.formUnion(flag) }
        }
        let group = Self.clickGroup()
        let screen = Self.screenPoint(point, in: route)
        let move = try mouseEvent(
            source: source, route: route, screen: screen, local: point,
            type: .mouseMoved, button: .left, clickState: 0, subtype: 3,
            group: group, number: button == "left" ? 2 : nil, flags: flags, useSystemInput: useSystemInput
        )
        let pairs = try (1...count).map { index in
            try mousePair(source: source, route: route, screen: screen, local: point,
                          button: selectedButton, clickState: Int64(index), group: group,
                          downNumber: button == "left" ? 3 : nil, upNumber: button == "left" ? 3 : nil,
                          flags: flags, useSystemInput: useSystemInput)
        }
        var releaseModifiers: (() -> Void)?
        defer { releaseModifiers?() }
        if useSystemInput { releaseModifiers = try systemKeyboard.pressModifiers(modifiers, check: checkCancellation) }
        func post(_ event: CGEvent) {
            if useSystemInput { held.systemEvents.post(event) }
            else { poster.post(event, to: route.owner.pid) }
        }
        try checkCancellation()
        post(move)
        try await Task.sleep(for: .milliseconds(button == "left" ? 15 : 12))
        for (index, pair) in pairs.enumerated() {
            if useSystemInput { try await Self.validateSystemPress(route, at: screen) }
            try await Self.postPair(downInterval: .milliseconds(holdMs ?? (button == "left" ? 1 : 28)),
                                    checkCancellation: checkCancellation, down: {
                                        post(pair.down)
                                        if index == 0, let pointerDown { DispatchQueue.main.async(execute: pointerDown) }
                                    }, up: { post(pair.up) })
            if index + 1 < pairs.count { try await Task.sleep(for: .milliseconds(80)) }
        }
        try checkCancellation()
    }

    /// Refuses a scroll that cannot be sent, before anything is posted: its point, unit, and deltas.
    static func validateScroll(in route: WindowRoute, at point: WindowPoint, deltaLinesX: Int32, deltaLinesY: Int32,
                               unit: String = "line") throws {
        try validate(point, in: route)
        let isPixel = unit == "pixel"
        guard unit == "line" || isPixel else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Scroll unit must be line or pixel")
        }
        let maxDelta: Int32 = isPixel ? 5000 : 100
        guard (-maxDelta...maxDelta).contains(deltaLinesX), (-maxDelta...maxDelta).contains(deltaLinesY),
              deltaLinesX != 0 || deltaLinesY != 0 else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Scroll requires nonzero deltas within -\(maxDelta)...\(maxDelta)")
        }
    }

    /// Send line-unit or smooth pixel-unit wheel events, supporting modifiers and optional system HID delivery.
    func scroll(
        in route: WindowRoute, at point: WindowPoint, deltaLinesX: Int32, deltaLinesY: Int32,
        unit: String = "line", modifiers: [String] = [], useSystemInput: Bool = false,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        try checkCancellation()
        try Self.validateScroll(in: route, at: point, deltaLinesX: deltaLinesX, deltaLinesY: deltaLinesY, unit: unit)
        let isPixel = unit == "pixel"
        let source = try CGEventSource.agentInput()
        let screen = Self.screenPoint(point, in: route)
        var flags = try KeyboardInput.modifierFlags(modifiers)
        if useSystemInput {
            flags.formUnion(CGEventSource.flagsState(.combinedSessionState))
        } else {
            for flag in held.snapshot(pid: route.owner.pid, system: false).values { flags.formUnion(flag) }
        }
        var releaseModifiers: (() -> Void)?
        defer { releaseModifiers?() }
        if useSystemInput {
            try Self.validateWindow(route)
            try await Self.checkSystemHit(route, at: screen, gesture: .target)
            releaseModifiers = try systemKeyboard.pressModifiers(modifiers, check: checkCancellation)
        }
        func post(_ event: CGEvent) {
            if useSystemInput { held.systemEvents.post(event) }
            else { poster.post(event, to: route.owner.pid) }
        }
        let move = try mouseEvent(
            source: source, route: route, screen: screen, local: point,
            type: .mouseMoved, button: .left, clickState: 0, subtype: 3, group: Self.clickGroup(),
            flags: flags, useSystemInput: useSystemInput
        )
        try checkCancellation()
        post(move)
        try await Task.sleep(for: .milliseconds(12))
        if isPixel {
            let segments = max(1, min(12, Int(max(abs(deltaLinesX), abs(deltaLinesY)) / 40) + 1))
            var sentX: Int32 = 0
            var sentY: Int32 = 0
            for index in 1...segments {
                try checkCancellation()
                let nextX = index == segments ? deltaLinesX : Int32((Double(deltaLinesX) * Double(index) / Double(segments)).rounded())
                let nextY = index == segments ? deltaLinesY : Int32((Double(deltaLinesY) * Double(index) / Double(segments)).rounded())
                let stepX = nextX - sentX
                let stepY = nextY - sentY
                sentX = nextX
                sentY = nextY
                guard let wheel = CGEvent(
                    scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: stepY, wheel2: stepX, wheel3: 0
                ) else {
                    throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create scroll event")
                }
                wheel.location = screen
                wheel.flags = flags
                wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                let phase: Int64 = index == 1 ? 1 : (index == segments ? 4 : 2) // began / changed / ended
                wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                if !useSystemInput { try poster.stampWindow(wheel, pid: route.owner.pid, windowID: route.windowID, point: point) }
                post(wheel)
                if index < segments { try await Task.sleep(for: .milliseconds(8)) }
            }
        } else {
            guard let wheel = CGEvent(
                scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                wheel1: deltaLinesY, wheel2: deltaLinesX, wheel3: 0
            ) else {
                throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create scroll event")
            }
            wheel.location = screen
            wheel.flags = flags
            if !useSystemInput { try poster.stampWindow(wheel, pid: route.owner.pid, windowID: route.windowID, point: point) }
            try checkCancellation()
            post(wheel)
        }
        try await Task.sleep(for: .milliseconds(30))
        try checkCancellation()
    }

    /// Drag along a straight or polyline path (same window, or cross-window with useSystemInput: true).
    func drag(
        in route: WindowRoute, from start: WindowPoint, to end: WindowPoint, durationMs: Int, steps: Int,
        button: String = "left", modifiers: [String] = [], useSystemInput: Bool = false,
        waypoints: [WindowPoint] = [], targetRoute: WindowRoute? = nil,
        pointerDown: (@MainActor @Sendable () -> Void)? = nil, isolation: isolated (any Actor)? = #isolation
    ) async throws {
        try checkCancellation()
        let destinationRoute = targetRoute ?? route
        if targetRoute != nil && !useSystemInput {
            throw RequestParameters.invalid("Cross-window drag requires useSystemInput: true")
        }
        try await validatePress(in: route, at: start, button: button, modifiers: modifiers, useSystemInput: useSystemInput)
        try Self.validate(end, in: destinationRoute)
        for waypoint in waypoints { try Self.validate(waypoint, in: route) }
        guard (1...5000).contains(durationMs), (1...240).contains(steps) else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Drag durationMs must be 1...5000 and steps 1...240")
        }
        let source = try CGEventSource.agentInput()
        let selected = try Self.button(button)
        var flags = try KeyboardInput.modifierFlags(modifiers)
        if useSystemInput {
            flags.formUnion(CGEventSource.flagsState(.combinedSessionState))
        } else {
            for flag in held.snapshot(pid: route.owner.pid, system: false).values { flags.formUnion(flag) }
        }
        let group = Self.clickGroup()
        let startScreen = Self.screenPoint(start, in: route)
        let endScreen = Self.screenPoint(end, in: destinationRoute)
        let screenNodes: [CGPoint] = [startScreen] + waypoints.map { Self.screenPoint($0, in: route) } + [endScreen]
        func event(_ type: CGEventType, at screen: CGPoint) throws -> CGEvent {
            if !useSystemInput {
                let local = WindowPoint(x: screen.x - route.bounds.x, y: screen.y - route.bounds.y)
                return try mouseEvent(source: source, route: route, screen: screen, local: local, type: type,
                                      button: selected, clickState: 1, subtype: 0, group: group, flags: flags)
            }
            return try SystemPointerInput.event(type, source: source, at: screen, button: selected, group: group, flags: flags)
        }
        func post(_ event: CGEvent) {
            if useSystemInput { held.systemEvents.post(event) }
            else { poster.post(event, to: route.owner.pid) }
        }
        let primer = try event(.mouseMoved, at: startScreen)
        let down = try event(Self.down(selected), at: startScreen)
        let initialRelease = try event(Self.up(selected), at: startScreen)
        let interpolated = Self.interpolatePath(nodes: screenNodes, totalSteps: steps)
        var previous = startScreen
        var path: [DragStep] = []
        for screen in interpolated {
            let movement = try event(Self.dragged(selected), at: screen)
            movement.setIntegerValueField(.mouseEventDeltaX, value: Int64(screen.x.rounded() - previous.x.rounded()))
            movement.setIntegerValueField(.mouseEventDeltaY, value: Int64(screen.y.rounded() - previous.y.rounded()))
            path.append(DragStep(movement: movement, release: try event(Self.up(selected), at: screen)))
            previous = screen
        }
        let allowedRoutes = targetRoute.map { [$0] } ?? []
        var releaseModifiers: (() -> Void)?
        defer { releaseModifiers?() }
        if useSystemInput {
            if let targetRoute { try Self.validateWindow(targetRoute) }
            try checkCancellation()
            releaseModifiers = try systemKeyboard.pressModifiers(modifiers, check: checkCancellation)
        }
        post(primer)
        try await Task.sleep(for: .milliseconds(12))
        let check = checkCancellation
        try await Self.postDrag(down: down, initialRelease: initialRelease, path: path,
                                interval: Self.dragStepInterval(durationMs: durationMs, steps: steps),
                                validate: { type, point in
            if useSystemInput {
                let isDown = type == Self.down(selected)
                try await Self.checkSystemHit(route, at: point, gesture: .target,
                                              allowedRoutes: isDown ? [] : allowedRoutes,
                                              tolerateDragPreview: !isDown)
                if isDown { try Self.requireReleasedButtons() }
            }
            try check()
        }, post: { event in
            post(event)
            if event === down, let pointerDown { DispatchQueue.main.async(execute: pointerDown) }
        })
        try checkCancellation()
    }

    /// Interpolate a polyline path evenly across `totalSteps` samples.
    static func interpolatePath(nodes: [CGPoint], totalSteps: Int) -> [CGPoint] {
        guard nodes.count >= 2, totalSteps >= 1 else { return [] }
        var lengths: [Double] = []
        var total = 0.0
        for index in 0..<(nodes.count - 1) {
            let dx = Double(nodes[index + 1].x - nodes[index].x)
            let dy = Double(nodes[index + 1].y - nodes[index].y)
            let seg = hypot(dx, dy)
            lengths.append(seg)
            total += seg
        }
        if total == 0 {
            return Array(repeating: nodes.last!, count: totalSteps)
        }
        var points: [CGPoint] = []
        points.reserveCapacity(totalSteps)
        for step in 1...totalSteps {
            if step == totalSteps { points.append(nodes.last!); continue }
            var target = total * Double(step) / Double(totalSteps)
            var chosen = nodes.last!
            for index in 0..<lengths.count {
                let seg = lengths[index]
                if target <= seg || index == lengths.count - 1 {
                    let frac = seg > 0 ? target / seg : 1.0
                    let a = nodes[index], b = nodes[index + 1]
                    chosen = CGPoint(x: a.x + (b.x - a.x) * frac, y: a.y + (b.y - a.y) * frac)
                    break
                }
                target -= seg
            }
            points.append(chosen)
        }
        return points
    }

    /// Dispatch a synthesized macOS trackpad gesture (magnify, rotate, or swipe) at a window point.
    func gesture(in route: WindowRoute, at point: WindowPoint, kind: String,
                 magnification: Double? = nil, rotation: Double? = nil, direction: String? = nil,
                 useSystemInput: Bool = false, isolation: isolated (any Actor)? = #isolation) async throws {
        try checkCancellation()
        try Self.validate(point, in: route)
        let gestureSubtype: Int64
        let totalAmount: Double
        let steps: Int
        switch kind {
        case "magnify":
            guard let mag = magnification, mag.isFinite, mag != 0, (-5.0...5.0).contains(mag) else {
                throw RequestParameters.invalid("magnify gesture requires nonzero magnification in -5...5")
            }
            gestureSubtype = 30 // kIOHIDEventTypeZoom / CGS magnify
            totalAmount = mag
            steps = 8
        case "rotate":
            guard let rot = rotation, rot.isFinite, rot != 0, (-360.0...360.0).contains(rot) else {
                throw RequestParameters.invalid("rotate gesture requires nonzero rotation degrees in -360...360")
            }
            gestureSubtype = 18 // CGS rotate
            totalAmount = rot
            steps = 8
        case "swipe":
            guard let dir = direction, ["left", "right", "up", "down"].contains(dir) else {
                throw RequestParameters.invalid("swipe gesture requires direction left, right, up, or down")
            }
            // Synthesize a smooth two-finger swipe via continuous pixel scroll with gesture phase for broad AppKit/WebKit support.
            let dx: Int32 = dir == "left" ? -180 : (dir == "right" ? 180 : 0)
            let dy: Int32 = dir == "up" ? 180 : (dir == "down" ? -180 : 0)
            try await scroll(in: route, at: point, deltaLinesX: dx, deltaLinesY: dy, unit: "pixel",
                             modifiers: [], useSystemInput: useSystemInput)
            return
        default:
            throw RequestParameters.invalid("Unsupported gesture kind: \(kind)")
        }
        // Gesture events use CGEvent type 29 (kCGEventGesture / NSEventTypeGesture) with CGS gesture subtypes.
        guard let gestureType = CGEventType(rawValue: 29) else {
            throw NativeFailure(code: "UNSUPPORTED", message: "Trackpad gestures are unsupported on this macOS version")
        }
        let source = try CGEventSource.agentInput()
        let screen = Self.screenPoint(point, in: route)
        if useSystemInput {
            try Self.validateWindow(route)
            try await Self.checkSystemHit(route, at: screen, gesture: .target)
        }
        func post(_ event: CGEvent) {
            if useSystemInput { held.systemEvents.post(event) }
            else { poster.post(event, to: route.owner.pid) }
        }
        let move = try mouseEvent(
            source: source, route: route, screen: screen, local: point,
            type: .mouseMoved, button: .left, clickState: 0, subtype: 3, group: Self.clickGroup(),
            useSystemInput: useSystemInput
        )
        post(move)
        try await Task.sleep(for: .milliseconds(12))

        // Emit began (1), changed (2) steps, and ended (4) gesture events.
        let phases: [(Int64, Double)] = [(1, 0)] + (1...steps).map { _ in (2, totalAmount / Double(steps)) } + [(4, 0)]
        for (phase, delta) in phases {
            try checkCancellation()
            guard let event = CGEvent(source: source) else {
                throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create gesture event")
            }
            event.type = gestureType
            event.location = screen
            event.setIntegerValueField(CGEventField(rawValue: 110)!, value: gestureSubtype)
            event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
            event.setDoubleValueField(CGEventField(rawValue: 113)!, value: delta)
            if !useSystemInput { try poster.stampWindow(event, pid: route.owner.pid, windowID: route.windowID, point: point) }
            post(event)
            try await Task.sleep(for: .milliseconds(10))
        }
        try checkCancellation()
    }

    static func requireReleasedButtons(except owned: [CGMouseButton] = [], isPressed: (CGMouseButton) -> Bool = {
        CGEventSource.buttonState(.combinedSessionState, button: $0)
    }) throws {
        if [CGMouseButton.left, .right, .center].contains(where: { !owned.contains($0) && isPressed($0) }) {
            throw NativeFailure(code: "INPUT_BUSY", message: "Wait for the held mouse button to be released before requesting system mouse input")
        }
    }

    /// After a press, always post one release at the last posted point, even when validation or a wait fails.
    static func postDrag(down: CGEvent, initialRelease: CGEvent, path: [DragStep], interval: TimeInterval,
                         validate: (CGEventType, CGPoint) async throws -> Void, post: (CGEvent) -> Void,
                         isolation: isolated (any Actor)? = #isolation) async throws {
        try await validate(down.type, down.location)
        post(down)
        var release = initialRelease
        var failure: (any Error)?
        do {
            try await Task.sleep(for: .milliseconds(16))
            for step in path {
                try await validate(step.movement.type, step.movement.location)
                post(step.movement)
                release = step.release
                try await Task.sleep(for: .seconds(interval))
            }
            try await Task.sleep(for: .milliseconds(50))
            try await validate(release.type, release.location)
        } catch { failure = error }
        post(release)
        // The next input request must allow time for release processing even when this request was cancelled.
        try await Task { try await Task.sleep(for: .milliseconds(100)) }.value
        if let failure { throw failure }
    }

    /// Every posted down is paired with exactly one up, including cancellation during the wait.
    static func postPair(downInterval: Duration, checkCancellation: () throws -> Void,
                         down: () -> Void, up: () -> Void, isolation: isolated (any Actor)? = #isolation) async throws {
        try checkCancellation()
        down()
        defer { up() }
        try await Task.sleep(for: downInterval)
        try checkCancellation()
    }

    private func mousePair(
        source: CGEventSource, route: WindowRoute, screen: CGPoint, local: WindowPoint,
        button: CGMouseButton, clickState: Int64, group: Int64,
        downNumber: Int64? = nil, upNumber: Int64? = nil, flags: CGEventFlags = [], useSystemInput: Bool = false
    ) throws -> MousePair {
        try MousePair(
            down: mouseEvent(
                source: source, route: route, screen: screen, local: local,
                type: Self.down(button),
                button: button, clickState: clickState, subtype: 3, group: group, number: downNumber, flags: flags, useSystemInput: useSystemInput
            ),
            up: mouseEvent(
                source: source, route: route, screen: screen, local: local,
                type: Self.up(button),
                button: button, clickState: clickState, subtype: 3, group: group, number: upNumber, flags: flags, useSystemInput: useSystemInput
            )
        )
    }

    private func mouseEvent(
        source: CGEventSource, route: WindowRoute, screen: CGPoint, local: WindowPoint,
        type: CGEventType, button: CGMouseButton, clickState: Int64, subtype: Int64,
        group: Int64?, number: Int64? = nil, flags: CGEventFlags = [], useSystemInput: Bool = false
    ) throws -> CGEvent {
        if useSystemInput {
            return try SystemPointerInput.event(type, source: source, at: screen, button: button,
                                                group: group ?? 0, flags: flags, clickState: clickState)
        }
        guard let event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: screen, mouseButton: button
        ) else {
            throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create pointer event")
        }
        event.flags = flags
        try poster.stampWindow(event, pid: route.owner.pid, windowID: route.windowID, point: local)
        let fields: [(UInt32, Int64)] = [(1, clickState), (3, Int64(button.rawValue)), (7, subtype)]
        for (field, value) in fields { try poster.stamp(event, field: field, value: value) }
        if let group { try poster.stamp(event, field: 58, value: group) }
        if let number { try poster.stamp(event, field: 0, value: number) }
        return event
    }

    static func button(_ name: String) throws -> CGMouseButton {
        switch name {
        case "left": return .left
        case "right": return .right
        case "middle": return .center
        case "back": return CGMouseButton(rawValue: 3)!
        case "forward": return CGMouseButton(rawValue: 4)!
        default: throw NativeFailure(code: "INVALID_ARGUMENT", message: "Unsupported mouse button")
        }
    }
    static func buttonName(_ button: CGMouseButton) -> String {
        switch button.rawValue {
        case CGMouseButton.left.rawValue: return "left"
        case CGMouseButton.right.rawValue: return "right"
        case CGMouseButton.center.rawValue: return "middle"
        case 3: return "back"
        case 4: return "forward"
        default: return "other"
        }
    }
    static func down(_ button: CGMouseButton) -> CGEventType {
        button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown
    }
    static func up(_ button: CGMouseButton) -> CGEventType {
        button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
    }
    static func dragged(_ button: CGMouseButton) -> CGEventType {
        button == .left ? .leftMouseDragged : button == .right ? .rightMouseDragged : .otherMouseDragged
    }

    static func validate(_ point: WindowPoint, in route: WindowRoute) throws {
        guard point.x.isFinite, point.y.isFinite, point.x >= 0, point.y >= 0,
              point.x < route.bounds.width, point.y < route.bounds.height,
              (route.bounds.x + point.x).isFinite, (route.bounds.y + point.y).isFinite else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Point is outside the selected window; use window-local macOS points")
        }
    }

    static func screenPoint(_ point: WindowPoint, in route: WindowRoute) -> CGPoint {
        CGPoint(x: CGFloat(route.bounds.x + point.x), y: CGFloat(route.bounds.y + point.y))
    }

    private static func clickGroup() -> Int64 {
        Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
    }
}
