import XCTest
import Foundation

final class MobileDraftStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!
    private let suite = "mobile-draft-tests-\(UUID().uuidString)"

    override func setUp() {
        defaults = UserDefaults(suiteName: suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testRoundTripsFullTextModeAndAttachments() throws {
        let key = MobileDraftStore.sessionKey(computerID: "mac-a", sessionID: "s-1")
        let attachment = MobileDraftAttachment(name: "photo.jpg", data: Data([1, 2, 3]), image: true)
        let draft = MobileDraft(text: String(repeating: "字", count: 9_000), mode: .plan, attachments: [attachment])
        try save(draft, key: key)
        XCTAssertEqual(try load(key), draft)

        let attachmentOnly = MobileDraft(text: "", mode: .message, attachments: [attachment])
        try save(attachmentOnly, key: key)
        XCTAssertEqual(try load(key), attachmentOnly)
    }

    func testLegacyDraftSurvivesAndMigrates() throws {
        let key = MobileDraftStore.sessionKey(computerID: "mac", sessionID: "s-1")
        defaults.set(Data(#"{"text":"旧草稿","mode":"plan"}"#.utf8), forKey: key)
        let draft = try XCTUnwrap(load(key))
        XCTAssertEqual(draft.text, "旧草稿")
        XCTAssertEqual(draft.mode, .plan)
        try save(draft, key: key)
        XCTAssertNil(defaults.data(forKey: key))
        XCTAssertEqual(try load(key), draft)
        try save(MobileDraft(text: "", mode: .message), key: key)
        XCTAssertNil(try load(key))
    }

    func testComputersSessionsAndNewConversationsDoNotShareDrafts() throws {
        let first = MobileDraftStore.sessionKey(computerID: "mac-a", sessionID: "s-1")
        let second = MobileDraftStore.sessionKey(computerID: "mac-a", sessionID: "s-2")
        let otherComputer = MobileDraftStore.sessionKey(computerID: "mac-b", sessionID: "s-1")
        let newConversation = MobileDraftStore.newConversationKey(computerID: "mac-a")
        try save(MobileDraft(text: "A", mode: .message), key: first)
        try save(MobileDraft(text: "B", mode: .message), key: second)
        try save(MobileDraft(text: "C", mode: .message), key: otherComputer)
        XCTAssertEqual(try load(first)?.text, "A")
        XCTAssertEqual(try load(second)?.text, "B")
        XCTAssertEqual(try load(otherComputer)?.text, "C")
        XCTAssertNil(try load(newConversation))
    }

    func testPendingOriginalSurvivesWithEditedDraftAndCreatedSession() throws {
        let key = MobileDraftStore.newConversationKey(computerID: "mac")
        let first = MobileDraftAttachment(name: "notes.txt", data: Data([1, 2, 3]), image: false)
        let later = MobileDraftAttachment(name: first.name, data: Data([3, 2, 1]), image: false)
        let submission = MobilePendingSubmission(text: "原始内容", mode: .message, attachments: [first],
                                                 delivery: .steer, awaitingReceipt: true)
        let draft = MobileDraft(text: "新的草稿", mode: .plan, attachments: [first, later],
                                pending: submission, createdSessionID: "created-session", workspace: "/workspace")
        try save(draft, key: key)
        var restored = try XCTUnwrap(load(key))
        XCTAssertEqual(restored, draft)
        restored.acknowledge(try XCTUnwrap(restored.pending))
        try save(restored, key: key)
        XCTAssertEqual(try load(key), MobileDraft(text: "新的草稿", mode: .plan,
                                                  attachments: [later], workspace: "/workspace"))
    }

    func testKnownDeliveryClearsTheSubmittedDraftAndLeavesOtherDrafts() throws {
        let key = MobileDraftStore.sessionKey(computerID: "mac-a", sessionID: "s-1")
        let other = MobileDraftStore.sessionKey(computerID: "mac-b", sessionID: "s-1")
        let pending = MobilePendingSubmission(text: "重复发送同样的文字", mode: .message, attachments: [])
        var draft = MobileDraft(text: pending.text, mode: .message, pending: pending)
        try save(draft, key: key)
        try save(draft, key: other)
        draft.acknowledge(pending)
        try save(draft, key: key)
        XCTAssertNil(try load(key))
        XCTAssertEqual(try load(other)?.pending, pending)
    }

    private func save(_ draft: MobileDraft, key: String) throws {
        try MobileDraftStore.save(draft, key: key, defaults: defaults, directory: directory)
    }

    private func load(_ key: String) throws -> MobileDraft? {
        try MobileDraftStore.load(key: key, defaults: defaults, directory: directory)
    }
}
