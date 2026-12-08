import UIKit

/// Lightweight native haptic feedback for key mobile events and actions.
@MainActor
enum MobileHaptics {
    /// Fires a notification haptic for turn outcomes or incoming approvals.
    /// - Parameter type: semantic notification outcome (`.success`, `.warning`, `.error`).
    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }

    /// Fires a subtle impact haptic for tactile user controls (copy, send, voice toggle).
    /// - Parameter style: impact strength.
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    /// Fires a light selection tick for picker and chip toggles.
    static func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.prepare()
        generator.selectionChanged()
    }
}
