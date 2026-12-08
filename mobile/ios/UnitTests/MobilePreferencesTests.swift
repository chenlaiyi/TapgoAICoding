import Foundation
import XCTest

final class MobilePreferencesTests: XCTestCase {
    private let suiteName = "com.devtools.terminalSimple.tests.preferences"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testMigratesLegacyFollowUpFalseToSteerAndRemovesDeadKeys() {
        defaults.set(false, forKey: MobilePreferences.legacyFollowUpQueueKey)
        defaults.set(true, forKey: MobilePreferences.legacyOpenRemoteOnLaunchKey)

        MobilePreferences.migrateIfNeeded(defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: MobilePreferences.followUpDeliveryKey),
                       MobilePromptDelivery.steer.rawValue)
        XCTAssertNil(defaults.object(forKey: MobilePreferences.legacyFollowUpQueueKey))
        XCTAssertNil(defaults.object(forKey: MobilePreferences.legacyOpenRemoteOnLaunchKey))
    }

    func testMigrationDoesNotOverwriteExplicitNewerDeliveryPreference() {
        defaults.set(MobilePromptDelivery.queue.rawValue, forKey: MobilePreferences.followUpDeliveryKey)
        defaults.set(false, forKey: MobilePreferences.legacyFollowUpQueueKey)

        MobilePreferences.migrateIfNeeded(defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: MobilePreferences.followUpDeliveryKey),
                       MobilePromptDelivery.queue.rawValue)
        XCTAssertNil(defaults.object(forKey: MobilePreferences.legacyFollowUpQueueKey))
    }

    func testShouldSteerRequiresBothRunningTurnAndSteerPreference() {
        XCTAssertEqual(MobilePreferences.delivery(from: nil), .queue)
        XCTAssertEqual(MobilePreferences.delivery(from: "invalid"), .queue)
        XCTAssertEqual(MobilePreferences.delivery(from: "steer"), .steer)
        XCTAssertFalse(MobilePreferences.shouldSteer(running: false, delivery: .steer))
        XCTAssertFalse(MobilePreferences.shouldSteer(running: true, delivery: .queue))
        XCTAssertTrue(MobilePreferences.shouldSteer(running: true, delivery: .steer))
    }

    func testVoiceEngineDefaultsToAutoAndParsesStoredValues() {
        XCTAssertEqual(MobilePreferences.voiceEngine(from: nil), .auto)
        XCTAssertEqual(MobilePreferences.voiceEngine(from: "bogus"), .auto)
        XCTAssertEqual(MobilePreferences.voiceEngine(from: "host"), .host)
        XCTAssertEqual(MobilePreferences.voiceEngine(from: "onDevice"), .onDevice)
    }
}
