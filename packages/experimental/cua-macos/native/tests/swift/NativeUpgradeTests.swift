// Offline Swift unit tests for Batches 1–3 native macOS CUA upgrades.
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import CuaNative

private func unicodeString(from event: CGEvent) -> String {
    var length = 0
    event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
    guard length > 0 else { return "" }
    var units = [UniChar](repeating: 0, count: length)
    event.keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &units)
    return String(utf16CodeUnits: units, count: length)
}

@Test func typeTextWhileKeyAIsHeldDoesNotConflictWithVirtualKeyCodeZero() throws {
    let held = HeldInputs()
    let system = SystemKeyboardInput(
        post: { _ in },
        keyState: { code in code == CGKeyCode(0) }, // Physical 'a' key (keyCode 0) held!
        foreground: { 42 }
    )
    var events: [CGEvent] = []
    let input = KeyboardInput(
        post: { event, _ in events.append(event) },
        textEventInterval: 0,
        held: held,
        system: system
    )
    try input.typeText("hi", to: 42, useSystemInput: false)
    #expect(!events.isEmpty)
    // System-input Unicode typing must also ignore CGKeyCode(0) ('a') being held.
    var sysEvents: [CGEvent] = []
    let sysKeyboard = SystemKeyboardInput(
        post: { sysEvents.append($0) },
        keyState: { code in code == CGKeyCode(0) },
        foreground: { 42 }
    )
    let sysInput = KeyboardInput(post: { _, _ in }, textEventInterval: 0, held: held, system: sysKeyboard)
    try sysInput.typeText("ok", to: 42, useSystemInput: true)
    #expect(sysEvents.count == 4)
    #expect(unicodeString(from: sysEvents[0]) == "o")
    #expect(unicodeString(from: sysEvents[2]) == "k")
}

@Test func typeTextChunksByGraphemeClustersAndHandlesLineEndings() async throws {
    var events: [CGEvent] = []
    let input = KeyboardInput(post: { event, _ in events.append(event) }, textEventInterval: 0)
    let family = "👨‍👩‍👧‍👦" // 11 UTF-16 code units in one grapheme cluster
    let payload = "A\(family)\(family)\r\n\tB"
    try await input.typeTextAsync(payload, to: 42)
    let downs = events.filter { $0.type == .keyDown }
    // One event per grapheme cluster (never splitting ZWJ emoji), plus Return (36) and Tab (48).
    #expect(downs.count == 6)
    #expect(unicodeString(from: downs[0]) == "A")
    #expect(unicodeString(from: downs[1]) == family)
    #expect(unicodeString(from: downs[2]) == family)
    #expect(downs[3].getIntegerValueField(.keyboardEventKeycode) == 36)
    #expect(downs[4].getIntegerValueField(.keyboardEventKeycode) == 48)
    #expect(unicodeString(from: downs[5]) == "B")
}

@Test func pressKeyAsyncSupportsRepeatExtendedKeysRightModifiersAndMediaKeys() async throws {
    var events: [CGEvent] = []
    let input = KeyboardInput(post: { event, _ in events.append(event) }, textEventInterval: 0)
    try await input.pressKeyAsync("F13", modifiers: [], to: 42, repeatCount: 3)
    #expect(events.count == 6)
    #expect(events.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 105 })

    events.removeAll()
    try await input.pressKeyAsync("F20", modifiers: ["cmd"], to: 42)
    #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [55, 90, 90, 55])

    events.removeAll()
    try await input.pressKeyAsync("right_shift", modifiers: [], to: 42)
    #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [60, 60])
    #expect(events.map(\.type) == [.flagsChanged, .flagsChanged])

    for badRepeat in [0, 51] {
        do {
            try await input.pressKeyAsync("a", modifiers: [], to: 42, repeatCount: badRepeat)
            Issue.record("Invalid repeat \(badRepeat) was accepted")
        } catch let failure as NativeFailure {
            #expect(failure.code == "INVALID_ARGUMENT")
        }
    }

    #expect(KeyboardInput.isMediaKey("volume_up"))
    #expect(KeyboardInput.isMediaKey("PLAY_PAUSE"))
    #expect(!KeyboardInput.isMediaKey("Return"))

    do {
        try await input.pressKeyAsync("mute", modifiers: ["shift"], to: 42)
        Issue.record("Media key with modifiers was accepted")
    } catch let failure as NativeFailure {
        #expect(failure.code == "INVALID_ARGUMENT")
    }
}

@Test func keyboardLayoutLookupIsThreadSafeBeforeRefresh() {
    // Reading before any @MainActor TIS refresh is safe and returns nil cleanly.
    let layout = KeyboardLayout()
    #expect(layout.stroke(for: "a") == nil)
}

@Test @MainActor func clipboardReadWriteMarkersAndConcealedProtection() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let clipboard = ClipboardPaste(pasteboard: board)

    // Empty clipboard returns null data and empty availableTypes.
    let empty = try clipboard.read(format: "text", maxBytes: 1024)
    #expect(empty["format"] == .string("text"))
    #expect(empty["data"] == .null)
    #expect(empty["availableTypes"] == .array([]))

    // Text, HTML, RTF, and PNG write + read round-trip.
    try clipboard.write(text: "hello clipboard", format: "text", maxBytes: 1024)
    let textRead = try clipboard.read(format: "text", maxBytes: 1024)
    #expect(textRead["data"] == .string("hello clipboard"))

    let truncatedRead = try clipboard.read(format: "text", maxBytes: 5)
    #expect(truncatedRead["data"] == .string("hello"))
    #expect(truncatedRead["truncated"] == .bool(true))

    try clipboard.write(text: "<b>rich</b>", format: "html", maxBytes: 1024)
    #expect(try clipboard.read(format: "html", maxBytes: 1024)["data"] == .string("<b>rich</b>"))

    try clipboard.write(text: "{\\rtf1 hi}", format: "rtf", maxBytes: 1024)
    #expect(try clipboard.read(format: "rtf", maxBytes: 1024)["data"] == .string("{\\rtf1 hi}"))

    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let pngBase64 = pngBytes.base64EncodedString()
    try clipboard.write(text: pngBase64, format: "png", maxBytes: 1024)
    #expect(try clipboard.read(format: "png", maxBytes: 1024)["data"] == .string(pngBase64))
    do {
        _ = try clipboard.read(format: "png", maxBytes: 4)
        Issue.record("Oversized PNG read succeeded")
    } catch let failure as NativeFailure {
        #expect(failure.code == "CLIPBOARD_LIMIT")
    }

    // Transient & AutoGenerated markers are published during temporary paste.
    var sawTransient = false
    var sawAutoGenerated = false
    try await clipboard.perform(text: "transient", format: "text", maxBytes: 1024, readTimeout: .seconds(1)) { current in
        try current()
        let types = Set((board.pasteboardItems ?? []).flatMap(\.types).map(\.rawValue))
        sawTransient = types.contains("org.nspasteboard.TransientType")
        sawAutoGenerated = types.contains("org.nspasteboard.AutoGeneratedType")
        _ = board.string(forType: .string)
    }
    #expect(sawTransient)
    #expect(sawAutoGenerated)

    // Concealed clipboard entries are refused with CLIPBOARD_CONCEALED.
    for concealedType in ["org.nspasteboard.ConcealedType", "com.agilebits.onepassword"] {
        let secret = NSPasteboardItem()
        #expect(secret.setString("s3cr3t", forType: .string))
        #expect(secret.setData(Data(), forType: NSPasteboard.PasteboardType(concealedType)))
        board.clearContents()
        #expect(board.writeObjects([secret]))
        do {
            _ = try clipboard.read(format: "text", maxBytes: 1024)
            Issue.record("Concealed clipboard (\(concealedType)) was read")
        } catch let failure as NativeFailure {
            #expect(failure.code == "CLIPBOARD_CONCEALED")
        }
    }
}

@Test func clickPointFallsBackToVisibleIntersectionForClippedElements() {
    let window = WindowBounds(x: 100, y: 200, width: 400, height: 300)
    // Fully inside: exact element center in window-local coordinates.
    let inside = AXWorker.clickPoint(elementBounds: WindowBounds(x: 150, y: 250, width: 100, height: 60), windowBounds: window)
    #expect(inside.x == 100 && inside.y == 80)

    // Partially clipped on the right edge (element x=[450..650], center at local 450 >= 400).
    // Visible intersection is x=[450..500] -> local center x=375.
    let clipped = AXWorker.clickPoint(elementBounds: WindowBounds(x: 450, y: 240, width: 200, height: 40), windowBounds: window)
    #expect(clipped.x == 375 && clipped.y == 60)

    // Completely outside: preserves raw center so validate() rejects cleanly.
    let outside = AXWorker.clickPoint(elementBounds: WindowBounds(x: 700, y: 240, width: 40, height: 40), windowBounds: window)
    #expect(outside.x == 620 && outside.y == 60)
}

@Test func pointerHelpersCoverPolylineWaypointsExtendedButtonsAndGestureValidation() async throws {
    let points = WindowPointerInput.interpolatePath(
        nodes: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)],
        totalSteps: 4
    )
    #expect(points.count == 4)
    #expect(points[0] == CGPoint(x: 50, y: 0))
    #expect(points[1] == CGPoint(x: 100, y: 0))
    #expect(points[2] == CGPoint(x: 100, y: 50))
    #expect(points[3] == CGPoint(x: 100, y: 100))

    #expect(try WindowPointerInput.button("left") == .left)
    #expect(try WindowPointerInput.button("right") == .right)
    #expect(try WindowPointerInput.button("middle") == .center)
    #expect(try WindowPointerInput.button("back") == CGMouseButton(rawValue: 3))
    #expect(try WindowPointerInput.button("forward") == CGMouseButton(rawValue: 4))

    let route = WindowRoute(owner: ProcessIdentity(pid: 999999, startedSeconds: 1, startedMicroseconds: 0),
                            windowID: 10, bounds: WindowBounds(x: 0, y: 0, width: 200, height: 200))
    let otherRoute = WindowRoute(owner: route.owner, windowID: 20, bounds: WindowBounds(x: 300, y: 0, width: 200, height: 200))
    let pointer = WindowPointerInput(poster: PIDEventPoster())
    do {
        try await pointer.drag(in: route, from: WindowPoint(x: 10, y: 10), to: WindowPoint(x: 20, y: 20),
                               durationMs: 100, steps: 5, useSystemInput: false, targetRoute: otherRoute)
        Issue.record("Cross-window drag without useSystemInput succeeded")
    } catch let failure as NativeFailure {
        #expect(failure.code == "INVALID_ARGUMENT")
    }

    // Gesture parameter validation fails before posting any events.
    for (kind, mag, rot, dir) in [
        ("magnify", Optional(0.0), nil, nil),
        ("rotate", nil, Optional(400.0), nil),
        ("swipe", nil, nil, Optional("diagonal")),
        ("pinch", Optional(1.0), nil, nil),
    ] as [(String, Double?, Double?, String?)] {
        do {
            try await pointer.gesture(in: route, at: WindowPoint(x: 50, y: 50), kind: kind,
                                      magnification: mag, rotation: rot, direction: dir)
            Issue.record("Invalid gesture \(kind) was accepted")
        } catch let failure as NativeFailure {
            #expect(failure.code == "INVALID_ARGUMENT")
        }
    }
}

@Test func axTreeFilterMaxValueCharsAndOmittedElementsWorkCorrectly() throws {
    let longValue = String(repeating: "a", count: 50)
    #expect(AXTextFormatter.truncate(longValue, maxChars: 10) == "aaaaaaaaaa... [truncated 40 chars]")
    #expect(AXTextFormatter.truncate("short", maxChars: 10) == "short")

    var button = AXTextNode(index: 1, role: "AXButton", title: "Submit Form", value: longValue, description: nil,
                            actions: ["AXPress"], enabled: true, valueWritable: nil, selectionWritable: nil,
                            selected: nil, selectedRange: nil, selectedText: nil)
    let label = AXTextNode(index: nil, role: "AXStaticText", title: "Caption", value: "Note", description: nil,
                           actions: [], enabled: true, valueWritable: nil, selectionWritable: nil,
                           selected: nil, selectedRange: nil, selectedText: nil)
    let line = AXTextFormatter.line(button, level: 0, maxValueChars: 12)
    #expect(line.contains("... [truncated 38 chars]"))

    let interactiveFilter = AXTreeFilter(interactiveOnly: true, query: nil, roles: nil)
    #expect(interactiveFilter.matches(button))
    #expect(!interactiveFilter.matches(label))

    let roleAndQueryFilter = AXTreeFilter(interactiveOnly: false, query: "submit", roles: ["Button"])
    #expect(roleAndQueryFilter.matches(button))
    button.role = "AXCheckBox"
    #expect(!roleAndQueryFilter.matches(button))

    // Project with includeElements: false omits elements JSON while keeping indexed references & tree lines.
    let root = AXUIElementCreateApplication(100)
    let child = AXUIElementCreateApplication(101)
    let projection = try AXTreeProjection.project(
        roots: AXObservedChildren(entries: [root], parentIncomplete: false, elementLimitReached: false),
        focusedWindowID: nil, windowScoped: false, maxElements: 100, maxDepth: 10,
        includeMenus: false, details: false, numbered: false, includeElements: false, maxValueChars: 12,
        filter: .none, subtreeRootLabel: "5", checkCancellation: {}
    ) { element in
        if element == root {
            return AXReadNode(
                text: AXTextNode(index: nil, role: "AXWindow", title: "Main", value: nil, description: nil, actions: [],
                                 enabled: true, valueWritable: nil, selectionWritable: nil, selected: nil,
                                 selectedRange: nil, selectedText: nil),
                children: AXObservedChildren(entries: [child], parentIncomplete: false, elementLimitReached: false)
            )
        }
        return AXReadNode(
            text: AXTextNode(index: nil, role: "AXTextField", title: "Input", value: longValue, description: nil,
                             actions: ["AXPress"], enabled: true, valueWritable: true, selectionWritable: nil,
                             selected: nil, selectedRange: nil, selectedText: nil),
            children: AXObservedChildren(entries: [], parentIncomplete: false, elementLimitReached: false)
        )
    }
    #expect(projection.elements.isEmpty)
    #expect(projection.indexed.count == 1)
    #expect(projection.tree.contains("root=5"))
    #expect(projection.tree.contains("... [truncated 38 chars]"))
}

@Test func waitObserverMappingsAndInputProtectionCoverAllNewModes() throws {
    for event in AXWaitObserver.supportedEvents {
        #expect(!AXWaitObserver.notifications(for: event).isEmpty)
    }
    #expect(AXWaitObserver.notifications(for: "unknownEvent").isEmpty)

    // SystemInputEvents postGrace absorbs HID delivery jitter after an agent post.
    var clock = 100.0
    var lastEventTime = 90.0
    let events = SystemInputEvents(
        now: { clock },
        idleSeconds: { _, _ in clock - lastEventTime },
        deliver: { _ in lastEventTime = clock + 0.008 }, // Delivered 8ms after post() returns
        postGrace: 0.015
    )
    let keyEvent = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
    events.post(keyEvent)
    clock = 100.010 // Still inside postGrace cushion -> should keep previous user input time (90.0 -> 10.01s idle)
    #expect((events.idleTime(.all) ?? 0) > 9.0)
    lastEventTime = 100.050 // Genuine user input after postGrace
    clock = 100.060
    #expect((events.idleTime(.all) ?? 999) < 0.02)

    // DesktopInputActivity.protection routes cross-window drags, media keys, and system batch steps to .system.
    let crossDrag = try RequestParameters(method: "drag", values: [
        "appHandle": .string("app-1"), "windowId": .string("1"),
        "fromX": .number(1), "fromY": .number(1), "toX": .number(2), "toY": .number(2),
        "durationMs": .number(100), "steps": .number(5), "targetWindowId": .string("2"),
    ])
    #expect(DesktopInputActivity.protection("drag", params: crossDrag) == .system)

    let mediaPress = try RequestParameters(method: "pressKey", values: [
        "appHandle": .string("app-1"), "key": .string("volume_up"),
    ])
    #expect(DesktopInputActivity.protection("pressKey", params: mediaPress) == .system)

    let batchSystem = try RequestParameters(method: "batch", values: [
        "appHandle": .string("app-1"),
        "steps": .array([.object(["op": .string("pressKey"), "key": .string("mute")])]),
    ])
    #expect(DesktopInputActivity.protection("batch", params: batchSystem) == .system)

    let batchBg = try RequestParameters(method: "batch", values: [
        "appHandle": .string("app-1"),
        "steps": .array([.object(["op": .string("pressKey"), "key": .string("Return")])]),
    ])
    #expect(DesktopInputActivity.protection("batch", params: batchBg) == .background)

    // DisplayInfo & enriched WindowInfo JSON serialization.
    let display = DisplayInfo(
        displayID: 1, isMain: true,
        bounds: WindowBounds(x: 0, y: 0, width: 1728, height: 1117),
        visibleBounds: WindowBounds(x: 0, y: 37, width: 1728, height: 1080),
        scaleFactor: 2.0
    )
    #expect(display.json["displayId"] == .string("1"))
    #expect(display.json["isMain"] == .bool(true))
    #expect(display.json["scaleFactor"] == .number(2.0))

    let win = WindowInfo(
        windowID: 42, pid: 10, appName: "Finder", title: "Desktop",
        bounds: WindowBounds(x: 0, y: 0, width: 800, height: 600),
        isOnScreen: true, onCurrentSpace: true, layer: 0, displayID: 1, scaleFactor: 2.0
    )
    #expect(win.json["layer"] == .number(0))
    #expect(win.json["displayId"] == .string("1"))
    #expect(win.json["scaleFactor"] == .number(2.0))
}
