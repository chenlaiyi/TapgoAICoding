// Read-only WindowServer queries adapted from DSH's MIT-licensed Cua Driver integration.
import ApplicationServices
import CoreFoundation
import Darwin
import Foundation

/// A window's Space list and the active Space on its associated display.
struct WindowSpaceMembership: Sendable {
    let spaceIDs: [UInt64]?
    let currentSpaceID: UInt64?

    var onCurrentSpace: Bool? {
        guard let spaceIDs, !spaceIDs.isEmpty, let currentSpaceID, currentSpaceID != 0 else { return nil }
        return spaceIDs.contains(currentSpaceID)
    }
}

/// Process-lifetime SkyLight symbol cache; avoids repeated dlopen/dlsym/dlclose on hot paths.
private final class SkyLightSpaceSymbols: @unchecked Sendable {
    typealias ConnectionID = @convention(c) () -> UInt32
    typealias CopySpaces = @convention(c) (UInt32, Int32, CFArray) -> UnsafeMutableRawPointer?
    typealias CopyDisplay = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias CopyDisplaySpaces = @convention(c) (UInt32) -> UnsafeMutableRawPointer?
    typealias DisplaySpace = @convention(c) (UInt32, CFString) -> UInt64
    typealias OrderedIn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<Bool>) -> Int32
    typealias FrontProcess = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias ProcessPID = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus

    static let shared = SkyLightSpaceSymbols()

    private let library: UnsafeMutableRawPointer?
    let connectionID: ConnectionID?
    let copySpaces: CopySpaces?
    let copyDisplay: CopyDisplay?
    let copyDisplaySpaces: CopyDisplaySpaces?
    let displaySpace: DisplaySpace?
    let orderedIn: OrderedIn?
    let frontProcess: FrontProcess?
    let processPID: ProcessPID?

    private init() {
        let library = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        )
        self.library = library
        func load<T>(_ names: [String], as type: T.Type) -> T? {
            for name in names {
                if let library, let address = dlsym(library, name) { return unsafeBitCast(address, to: type) }
                if let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) { return unsafeBitCast(address, to: type) }
            }
            return nil
        }
        connectionID = load(["CGSMainConnectionID"], as: ConnectionID.self)
        copySpaces = load(["SLSCopySpacesForWindows", "CGSCopySpacesForWindows"], as: CopySpaces.self)
        copyDisplay = load(["SLSCopyManagedDisplayForWindow", "CGSCopyManagedDisplayForWindow"], as: CopyDisplay.self)
        copyDisplaySpaces = load(["SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"], as: CopyDisplaySpaces.self)
        displaySpace = load(["SLSManagedDisplayGetCurrentSpace", "CGSManagedDisplayGetCurrentSpace"], as: DisplaySpace.self)
        orderedIn = load(["SLSWindowIsOrderedIn", "CGSWindowIsOrderedIn"], as: OrderedIn.self)
        frontProcess = load(["_SLPSGetFrontProcess"], as: FrontProcess.self)
        // ApplicationServices/HIServices/Processes.h defines this public read-only conversion.
        processPID = load(["GetProcessPID"], as: ProcessPID.self)
    }
}

/// Read-only SPI queries backed by process-lifetime resolved symbols. No foreground or Space state is cached.
final class WindowSpaces {
    private let symbols: SkyLightSpaceSymbols

    static var isSpaceInspectionAvailable: Bool {
        let s = SkyLightSpaceSymbols.shared
        return s.connectionID != nil && s.copySpaces != nil && s.copyDisplay != nil && s.displaySpace != nil
    }

    static var isFrontProcessAvailable: Bool {
        let s = SkyLightSpaceSymbols.shared
        return s.frontProcess != nil && s.processPID != nil
    }

    init() {
        symbols = SkyLightSpaceSymbols.shared
    }

    /// Return one entry per requested ID; missing SPI, malformed results and empty lists remain unknown.
    func memberships(windowIDs: [UInt32]) -> [UInt32: WindowSpaceMembership] {
        var results: [UInt32: WindowSpaceMembership] = [:]
        guard !windowIDs.isEmpty else { return results }
        let connection = symbols.connectionID?()
        for windowID in windowIDs where results[windowID] == nil {
            guard let connection else {
                results[windowID] = WindowSpaceMembership(spaceIDs: nil, currentSpaceID: nil)
                continue
            }
            let spaces = spaces(for: windowID, connection: connection)
            let current = spaces == nil ? nil : currentSpace(for: windowID, connection: connection)
            results[windowID] = WindowSpaceMembership(spaceIDs: spaces, currentSpaceID: current)
        }
        return results
    }

    /// Whether WindowServer displays the window on its Space. Minimized, hidden and closed windows are ordered out.
    func isOrderedIn(_ windowID: UInt32) -> Bool? {
        guard let connection = symbols.connectionID?(), let orderedIn = symbols.orderedIn else { return nil }
        var ordered = false
        return orderedIn(connection, windowID, &ordered) == 0 ? ordered : nil
    }

    /// Active Space of each managed display, keyed by display identifier.
    func currentSpaces() -> [String: UInt64] {
        guard let connection = symbols.connectionID?(), let copyDisplaySpaces = symbols.copyDisplaySpaces,
              let raw = copyDisplaySpaces(connection) else { return [:] }
        let value = Unmanaged<CFArray>.fromOpaque(raw).takeRetainedValue()
        guard CFGetTypeID(value) == CFArrayGetTypeID(), let displays = value as? [[String: Any]] else { return [:] }
        var result: [String: UInt64] = [:]
        for display in displays {
            guard let id = display["Display Identifier"] as? String,
                  let current = (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? NSNumber else { continue }
            result[id] = current.uint64Value
        }
        return result
    }

    /// Read WindowServer's current front PID directly, without NSWorkspace's activation cache.
    func frontPID() -> Int32? {
        guard let frontProcess = symbols.frontProcess, let processPID = symbols.processPID else { return nil }
        var serial = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        var pid: pid_t = 0
        guard frontProcess(&serial) == 0, processPID(&serial, &pid) == 0, pid > 0 else { return nil }
        return pid
    }

    private func spaces(for windowID: UInt32, connection: UInt32) -> [UInt64]? {
        guard let copySpaces = symbols.copySpaces else { return nil }
        // This SPI returns the union for all supplied windows, so each query contains exactly one ID.
        let windows = [NSNumber(value: windowID)] as CFArray
        guard let raw = copySpaces(connection, 0x7, windows) else { return nil }
        // Copy returns +1. Swift owns that retain through this local reference.
        let values = Unmanaged<CFArray>.fromOpaque(raw).takeRetainedValue()
        guard CFGetTypeID(values) == CFArrayGetTypeID() else { return nil }
        var result: [UInt64] = []
        for index in 0..<CFArrayGetCount(values) {
            guard let pointer = CFArrayGetValueAtIndex(values, index) else { return nil }
            let value = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
            guard CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
            let number = Unmanaged<CFNumber>.fromOpaque(pointer).takeUnretainedValue()
            var spaceID: Int64 = 0
            guard CFNumberGetValue(number, .sInt64Type, &spaceID), spaceID >= 0 else { return nil }
            if spaceID != 0 { result.append(UInt64(spaceID)) }
        }
        return result.isEmpty ? nil : result
    }

    private func currentSpace(for windowID: UInt32, connection: UInt32) -> UInt64? {
        guard let copyDisplay = symbols.copyDisplay, let displaySpace = symbols.displaySpace,
              let raw = copyDisplay(connection, windowID) else { return nil }
        let display = Unmanaged<CFString>.fromOpaque(raw).takeRetainedValue()
        guard CFGetTypeID(display) == CFStringGetTypeID() else { return nil }
        let current = displaySpace(connection, display)
        return current == 0 ? nil : current
    }
}
