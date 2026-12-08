import Foundation

/// Shared preference keys and migrations used by both Home settings and Chat settings.
enum MobilePreferences {
    /// Storage key for whether prompts sent during a running turn queue or steer.
    static let followUpDeliveryKey = "mobile.followUp.delivery"
    /// Legacy boolean key written by older Home settings builds (`true` = queue, `false` = immediate/steer).
    static let legacyFollowUpQueueKey = "mobile.followUpQueue"
    /// Storage key for showing the compact context-window usage pill inside conversations.
    static let showContextUsageKey = "mobile.showContextUsage"
    /// Legacy unused toggle key removed from settings.
    static let legacyOpenRemoteOnLaunchKey = "mobile.openRemoteOnLaunch"
    /// Storage key for the Home session list sort mode.
    static let homeSortModeKey = "mobile.home.sortMode"
    /// Storage key for ordering project groups by newest session first.
    static let homeRecentFirstKey = "mobile.home.recentFirst"
    /// Storage key for the preferred speech-to-text engine (`auto`, `host`, or `onDevice`).
    static let voiceEngineKey = "mobile.voice.engine"

    /// Migrates legacy settings keys once without overwriting an explicit newer value.
    /// - Parameter defaults: defaults store to migrate; tests pass an isolated suite.
    static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: followUpDeliveryKey) == nil,
           let legacyQueue = defaults.object(forKey: legacyFollowUpQueueKey) as? Bool {
            let delivery: MobilePromptDelivery = legacyQueue ? .queue : .steer
            defaults.set(delivery.rawValue, forKey: followUpDeliveryKey)
        }
        if defaults.object(forKey: legacyFollowUpQueueKey) != nil {
            defaults.removeObject(forKey: legacyFollowUpQueueKey)
        }
        if defaults.object(forKey: legacyOpenRemoteOnLaunchKey) != nil {
            defaults.removeObject(forKey: legacyOpenRemoteOnLaunchKey)
        }
    }

    /// Resolves the stored follow-up delivery mode, falling back safely to `.queue`.
    /// - Parameter rawValue: stored string from `followUpDeliveryKey`.
    /// - Returns: `.steer` only when explicitly selected, otherwise `.queue`.
    static func delivery(from rawValue: String?) -> MobilePromptDelivery {
        guard let rawValue, let value = MobilePromptDelivery(rawValue: rawValue) else { return .queue }
        return value
    }

    /// Whether a submission during a turn should steer instead of queue.
    /// - Parameters:
    ///   - running: whether the Session currently has an active turn.
    ///   - delivery: user-configured follow-up preference.
    /// - Returns: `true` only when a turn is running and the preference is `.steer`.
    static func shouldSteer(running: Bool, delivery: MobilePromptDelivery) -> Bool {
        running && delivery == .steer
    }

    /// Resolves the stored voice dictation engine preference, falling back safely to `.auto`.
    /// - Parameter rawValue: stored string from `voiceEngineKey`.
    /// - Returns: configured engine preference.
    static func voiceEngine(from rawValue: String?) -> MobileVoiceEngine {
        guard let rawValue, let value = MobileVoiceEngine(rawValue: rawValue) else { return .auto }
        return value
    }
}
