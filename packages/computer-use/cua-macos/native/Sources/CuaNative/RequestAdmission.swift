// Strict model/native request admission; defaults match the existing JSONL operations.
import Foundation

struct RequestParameters: Sendable {
    static let fields = NativeProtocol.fields
    let values: [String: JSONValue]
    let usesAppKeyboard: Bool
    init(_ request: NativeRequest) throws {
        guard let values = request.params.object else { throw Self.invalid("params must be an object") }
        try self.init(method: request.method, values: values)
    }

    init(method: String, values: [String: JSONValue]) throws {
        guard let allowed = Self.fields[method] else { throw NativeFailure(code: "UNSUPPORTED", message: "Unsupported native operation: \(method)") }
        usesAppKeyboard = ["typeText", "pressKey", "sendKeyEvent", "paste"].contains(method)
        if usesAppKeyboard, values["windowId"] != nil {
            throw Self.invalid("macOS keyboard input follows application focus; use the App object")
        }
        guard Set(values.keys).isSubset(of: allowed) else { throw Self.invalid("Unknown operation parameter") }
        for (field, allowed) in NativeProtocol.stringEnums[method] ?? [:] {
            guard let value = values[field] else { continue }
            switch value {
            case .string(let text):
                guard allowed.contains(text) else { throw Self.invalid("Unsupported value for \(field)") }
            case .array(let items):
                guard items.allSatisfy({ $0.string.map(allowed.contains) ?? false }) else { throw Self.invalid("Unsupported value for \(field)") }
            default: throw Self.invalid("Invalid enum value for \(field)")
            }
        }
        self.values = values
        if contains("windowId") { _ = try windowID() }
        if contains("targetWindowId") { _ = try windowID("targetWindowId") }
    }
    static func invalid(_ message: String) -> NativeFailure { NativeFailure(code: "INVALID_ARGUMENT", message: message) }
    func contains(_ key: String) -> Bool { values[key] != nil }
    func string(_ key: String) throws -> String {
        guard let value = values[key]?.string else { throw Self.invalid("\(key) must be a string") }
        return value
    }
    func strings(_ key: String) throws -> [String] {
        guard let raw = values[key], case .array(let items) = raw else { throw Self.invalid("\(key) must be a string array") }
        return try items.map { value in
            guard let path = value.string, !path.isEmpty else { throw Self.invalid("\(key) must contain nonempty strings") }
            return path
        }
    }
    func optionalStrings(_ key: String) throws -> [String]? {
        guard contains(key) else { return nil }
        return try strings(key)
    }
    func optionalString(_ key: String) throws -> String? { contains(key) ? try string(key) : nil }
    func optionalBoolean(_ key: String) throws -> Bool? {
        guard let raw = values[key] else { return nil }
        guard case .bool(let value) = raw else { throw Self.invalid("\(key) must be a boolean") }
        return value
    }
    func number(_ key: String) throws -> Double {
        guard let value = values[key]?.number, value.isFinite else { throw Self.invalid("\(key) must be finite") }
        return value
    }
    func optionalNumber(_ key: String) throws -> Double? { contains(key) ? try number(key) : nil }
    func integer(_ key: String, in bounds: ClosedRange<Int> = Int(Int32.min)...Int(Int32.max)) throws -> Int {
        let value = try number(key)
        guard value.rounded(.towardZero) == value, value >= Double(bounds.lowerBound), value <= Double(bounds.upperBound),
              let integer = Int(exactly: value), bounds.contains(integer) else {
            throw Self.invalid("\(key) must be an integer in \(bounds)")
        }
        return integer
    }
    func optionalInteger(_ key: String, in bounds: ClosedRange<Int> = Int(Int32.min)...Int(Int32.max)) throws -> Int? {
        contains(key) ? try integer(key, in: bounds) : nil
    }
    func windowID(_ key: String = "windowId") throws -> UInt32 {
        let text = try string(key)
        guard let id = UInt32(text), id > 0, String(id) == text else {
            throw Self.invalid("\(key) must be a canonical decimal string in 1...\(UInt32.max)")
        }
        return id
    }
    func optionalWindowID(_ key: String = "windowId") throws -> UInt32? { contains(key) ? try windowID(key) : nil }
    /// Element ids are opaque strings on the wire; this helper accepts its decimal form and returns the snapshot index.
    func elementIdIndex(_ key: String = "elementId") throws -> Int {
        let text = try string(key)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isWholeNumber }), let index = Int(text) else {
            throw Self.invalid("\(key) must be a decimal element id")
        }
        return index
    }
    func optionalRect(_ key: String = "rect") throws -> WindowBounds? {
        guard let raw = values[key] else { return nil }
        guard let object = raw.object,
              let x = object["x"]?.number, x.isFinite,
              let y = object["y"]?.number, y.isFinite,
              let width = object["width"]?.number, width.isFinite, width > 0,
              let height = object["height"]?.number, height.isFinite, height > 0 else {
            throw Self.invalid("\(key) must be a finite rectangle with positive width and height")
        }
        return WindowBounds(x: x, y: y, width: width, height: height)
    }
    func optionalWaypoints(_ key: String = "waypoints") throws -> [WindowPoint] {
        guard let raw = values[key] else { return [] }
        guard case .array(let items) = raw else { throw Self.invalid("\(key) must be an array of points") }
        guard items.count <= 32 else { throw Self.invalid("\(key) cannot exceed 32 waypoints") }
        return try items.map { item in
            guard let object = item.object,
                  let x = object["x"]?.number, x.isFinite,
                  let y = object["y"]?.number, y.isFinite else {
                throw Self.invalid("\(key) entries must contain finite x and y coordinates")
            }
            return WindowPoint(x: x, y: y)
        }
    }
    func array(_ key: String) throws -> [JSONValue] {
        guard let raw = values[key], case .array(let items) = raw else { throw Self.invalid("\(key) must be an array") }
        return items
    }
    func modifiers() throws -> [String] {
        guard let value = values["modifiers"] else { return [] }
        guard case .array(let items) = value else { throw Self.invalid("modifiers must be an array") }
        return try items.map { item in
            guard let name = item.string else { throw Self.invalid("Unsupported key modifier") }
            return name
        }
    }
    func point(_ x: String = "x", _ y: String = "y") throws -> WindowPoint { WindowPoint(x: try number(x), y: try number(y)) }
}
