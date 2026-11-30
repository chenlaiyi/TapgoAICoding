import XCTest

final class MobileNotificationTextTests: XCTestCase {
    func testPreviewCollapsesWhitespaceAndTruncates() {
        XCTAssertEqual(MobileNotificationText.preview("a\n\nb   c"), "a b c")
        let long = String(repeating: "字", count: 200)
        XCTAssertEqual(MobileNotificationText.preview(long).count, 121)
        XCTAssertTrue(MobileNotificationText.preview(long).hasSuffix("…"))
    }

    func testCompletedUsesReplyOrFallback() {
        XCTAssertEqual(MobileNotificationText.completed(sessionTitle: "修复", reply: "已完成"),
                       "修复 · 已完成")
        XCTAssertEqual(MobileNotificationText.completed(sessionTitle: "修复", reply: "   "),
                       "修复 · 回合完成")
    }

    func testFailedAndApprovalHaveContext() {
        XCTAssertEqual(MobileNotificationText.failed(sessionTitle: "修复", reason: nil), "修复 · 运行出错")
        XCTAssertEqual(MobileNotificationText.failed(sessionTitle: "修复", reason: "error"), "修复 · error")
        XCTAssertEqual(MobileNotificationText.approval(sessionTitle: "修复", toolName: "bash"),
                       "修复 · 等待批准：bash")
    }
    func testApprovalSelectsSourceComputerWithDuplicateSessionIDs() throws {
        let current = SavedComputer(id: "https://desk-a.example", name: "A",
                                    url: "https://desk-a.example/?token=one")
        let source = SavedComputer(id: "http://desk-b.example", name: "B",
                                   url: "http://desk-b.example/?token=two",
                                   fallbackURL: "https://relay.example/?token=two",
                                   activeURL: "https://relay.example/?token=two")
        let posted = MobileNotificationDestination(computerID: source.id, sessionID: "same-session", requestID: "approval")
        let tapped = try XCTUnwrap(MobileNotificationDestination(userInfo: posted.userInfo))
        XCTAssertEqual(tapped, posted)
        XCTAssertEqual(tapped.resolve(in: [current, source]), source)
        XCTAssertEqual(posted.userInfo, ["computerId": source.id, "sessionId": "same-session", "requestId": "approval"])
        XCTAssertNil(tapped.resolve(in: [current]))
    }

    func testLegacyOrMalformedNotificationDoesNotGuessTheSource() throws {
        let legacy = try XCTUnwrap(MobileNotificationDestination(userInfo: ["sessionId": "session"]))
        XCTAssertNil(legacy.computerID)
        XCTAssertNil(legacy.resolve(in: [SavedComputer(id: "mac", name: "Mac", url: "https://mac.example")]))
        XCTAssertNil(MobileNotificationDestination(userInfo: ["computerId": "mac"]))
    }
}
