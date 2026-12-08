import Foundation

struct SavedComputer: Codable, Equatable, Identifiable {
    /// Preferred origin, which also stays the stable identity for preferences and the list.
    let id: String
    var name: String
    /// Preferred pairing URL, normally the plain-HTTP LAN link.
    var url: String
    var sourceName: String? = nil
    var customName: String? = nil
    /// HTTPS relay link the same token also authenticates, when the pairing provided one.
    var fallbackURL: String? = nil
    /// Pairing URL currently dialed; nil keeps the preferred route.
    var activeURL: String? = nil

    /// The pairing URL the app dials now.
    var connectionURL: String { activeURL ?? url }

    /// Origin matching `connectionURL`, or the preferred origin when it cannot be parsed.
    var origin: String {
        guard let parsed = URL(string: connectionURL), let scheme = parsed.scheme,
              let host = parsed.host else { return id }
        return "\(scheme)://\(host)\(parsed.port.map { ":\($0)" } ?? "")"
    }

    /// Whether the app is dialing the fallback route instead of the preferred one.
    var usingFallback: Bool { activeURL != nil }
}

/// Persisted computer list tracking both the currently viewed computer and every connected computer.
struct SavedComputersState: Codable, Equatable {
    var items: [SavedComputer]
    var activeID: String?
    /// Connected computer ids; `nil` in legacy Keychain payloads migrates only `activeID` as connected.
    var connectedIDs: [String]?

    /// Valid connected ids in stable list order; always includes `activeID` when present in `items`.
    var effectiveConnectedIDs: [String] {
        let valid = Set(items.map(\.id))
        var result: [String]
        if let connectedIDs {
            result = connectedIDs.filter { valid.contains($0) }
        } else {
            result = activeID.flatMap { valid.contains($0) ? [$0] : nil } ?? []
        }
        if let activeID, valid.contains(activeID), !result.contains(activeID) {
            result.append(activeID)
        }
        return result
    }

    /// Computers currently enabled/connected in Settings, in saved order.
    var connectedComputers: [SavedComputer] {
        let enabled = Set(effectiveConnectedIDs)
        return items.filter { enabled.contains($0.id) }
    }

    /// Whether the Remote home should display the horizontal computer shortcut bar.
    var showsHomeShortcutBar: Bool {
        connectedComputers.count > 1
    }

    /// Adds or replaces one computer, marks it connected, and selects it as active.
    mutating func connect(_ computer: SavedComputer) {
        let existing = effectiveConnectedIDs
        items = items.filter { $0.id != computer.id } + [computer]
        var next = existing.filter { $0 != computer.id }
        next.append(computer.id)
        connectedIDs = next
        activeID = computer.id
    }

    /// Marks an existing saved computer connected and selects it as active.
    mutating func select(_ id: String) {
        guard items.contains(where: { $0.id == id }) else { return }
        var next = effectiveConnectedIDs
        if !next.contains(id) { next.append(id) }
        connectedIDs = next
        activeID = id
    }

    /// Enables or disables one saved computer's connection in Settings.
    mutating func setConnected(_ id: String, enabled: Bool) {
        guard items.contains(where: { $0.id == id }) else { return }
        var next = effectiveConnectedIDs
        if enabled {
            if !next.contains(id) { next.append(id) }
            connectedIDs = next
            activeID = id
        } else {
            next.removeAll { $0 == id }
            connectedIDs = next
            if activeID == id {
                activeID = items.first(where: { next.contains($0.id) })?.id
            }
        }
    }

    /// Disconnects every paired computer and clears the active selection.
    mutating func leaveAll() {
        connectedIDs = []
        activeID = nil
    }

    /// Disconnects the expired active computer and returns to the landing screen.
    mutating func expireActive() {
        var next = effectiveConnectedIDs
        if let activeID { next.removeAll { $0 == activeID } }
        connectedIDs = next
        activeID = nil
    }

    /// Removes a paired computer; deleting the active computer returns to the connection screen.
    mutating func remove(_ id: String) {
        var next = effectiveConnectedIDs
        next.removeAll { $0 == id }
        items.removeAll { $0.id == id }
        connectedIDs = next
        if activeID == id { activeID = nil }
    }
}
