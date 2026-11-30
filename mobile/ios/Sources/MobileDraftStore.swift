import CryptoKit
import Foundation

/// Restorable composer contents and any submission awaiting a delivery receipt.
struct MobileDraft: Codable, Equatable {
    var text: String
    var mode: MobileComposerMode
    var attachments: [MobileDraftAttachment]? = nil
    var pending: MobilePendingSubmission? = nil
    var createdSessionID: String? = nil
    var workspace: String? = nil

    var isEmpty: Bool {
        text.isEmpty && mode == .message && attachments?.isEmpty != false
            && pending == nil && createdSessionID == nil
    }

    /// Retains edits and attachments added while the confirmed submission was in flight.
    mutating func acknowledge(_ submission: MobilePendingSubmission) {
        if text == submission.text {
            text = ""
        } else if !submission.text.isEmpty, text.hasPrefix(submission.text) {
            text = String(text.dropFirst(submission.text.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let delivered = Set(submission.attachments.map(\.id))
        attachments?.removeAll { delivered.contains($0.id) }
        if mode == submission.mode { mode = .message }
        pending = nil
        createdSessionID = nil
    }
}

/// Atomically stores drafts in private, non-backed-up files; legacy text drafts remain readable.
enum MobileDraftStore {
    /// Storage key for one conversation's draft.
    static func sessionKey(computerID: String, sessionID: String) -> String {
        "mobile.draft.\(computerID).\(sessionID)"
    }

    /// Storage key for one computer's new-conversation draft.
    static func newConversationKey(computerID: String) -> String {
        "mobile.draft.\(computerID).new"
    }

    /// Reads an atomic draft file or the previous defaults entry, and reports unreadable state.
    static func load(key: String, defaults: UserDefaults = .standard,
                     directory: URL? = nil) throws -> MobileDraft? {
        let file = try fileURL(key: key, directory: directory)
        do {
            return try PropertyListDecoder().decode(MobileDraft.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard let legacy = defaults.data(forKey: key) else { return nil }
            return try JSONDecoder().decode(MobileDraft.self, from: legacy)
        }
    }

    /// Replaces the entire draft and pending submission together, or leaves the previous file on failure.
    static func save(_ draft: MobileDraft, key: String, defaults: UserDefaults = .standard,
                     directory: URL? = nil) throws {
        let file = try fileURL(key: key, directory: directory)
        if draft.isEmpty {
            defaults.removeObject(forKey: key)
            do {
                try FileManager.default.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
            return
        }
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(draft)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
        defaults.removeObject(forKey: key)
    }

    private static func fileURL(key: String, directory: URL?) throws -> URL {
        let folder = try directory ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false).appendingPathComponent("ComposerDrafts")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name)
    }
}
