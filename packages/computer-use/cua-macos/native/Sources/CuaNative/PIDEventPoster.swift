// PID routing follows DSH's MIT-licensed Cua Driver adaptation.
// Swift SPI signatures reference Peekaboo's BackgroundInputDriver and WindowRoutedPointerDriver.
import CoreGraphics
import Darwin
import Dispatch

/// Process-lifetime SkyLight event-posting symbol cache.
private final class SkyLightEventSymbols: @unchecked Sendable {
    typealias PostToPID = @convention(c) (pid_t, CGEvent) -> Void
    typealias SetWindowLocation = @convention(c) (CGEvent, CGFloat, CGFloat) -> Void
    typealias SetIntegerField = @convention(c) (CGEvent, UInt32, Int64) -> Void

    static let shared = SkyLightEventSymbols()

    private let library: UnsafeMutableRawPointer?
    let postToPID: PostToPID?
    let setWindowLocation: SetWindowLocation?
    let setIntegerField: SetIntegerField?

    private init() {
        let library = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY | RTLD_LOCAL
        )
        self.library = library
        func symbol(_ name: String) -> UnsafeMutableRawPointer? {
            if let library, let address = dlsym(library, name) { return address }
            return dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
        }
        postToPID = symbol("SLEventPostToPid").map { unsafeBitCast($0, to: PostToPID.self) }
        setWindowLocation = symbol("CGEventSetWindowLocation").map { unsafeBitCast($0, to: SetWindowLocation.self) }
        setIntegerField = symbol("SLEventSetIntegerValueField").map { unsafeBitCast($0, to: SetIntegerField.self) }
    }
}

/// Event delivery owned by one serial input worker. Posting does not verify application receipt.
final class PIDEventPoster {
    private let symbols: SkyLightEventSymbols

    static var isBackgroundPointerRoutingAvailable: Bool {
        let s = SkyLightEventSymbols.shared
        return s.setWindowLocation != nil && s.setIntegerField != nil
    }

    static var isPrivatePostAvailable: Bool {
        SkyLightEventSymbols.shared.postToPID != nil
    }

    init() {
        symbols = SkyLightEventSymbols.shared
    }

    /// Send one event once, using public PID delivery only when the private posting symbol is absent.
    func post(_ event: CGEvent, to pid: Int32) {
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        if let postToPID = symbols.postToPID {
            postToPID(pid, event)
        } else {
            event.postToPid(pid)
        }
    }

    /// Set the destination window and local point before any part of its gesture is posted.
    func stampWindow(_ event: CGEvent, pid: Int32, windowID: UInt32, point: WindowPoint) throws {
        guard let setWindowLocation = symbols.setWindowLocation,
              let setIntegerField = symbols.setIntegerField else {
            throw NativeFailure(
                code: "NATIVE_ERROR",
                message: "Window-local input routing is unavailable on this macOS version"
            )
        }
        setWindowLocation(event, CGFloat(point.x), CGFloat(point.y))
        setIntegerField(event, 40, Int64(pid))
        let windowFields: [UInt32] = [51, 91, 92]
        for field in windowFields {
            setIntegerField(event, field, Int64(windowID))
        }
    }

    /// Write the event fields used by the window-directed pointer protocol.
    func stamp(_ event: CGEvent, field: UInt32, value: Int64) throws {
        guard let setIntegerField = symbols.setIntegerField else {
            throw NativeFailure(code: "NATIVE_ERROR", message: "Pointer event field routing is unavailable")
        }
        setIntegerField(event, field, value)
    }
}
