import XCTest

final class MobileTranscriptSearchTests: XCTestCase {
    func testMatchesCaseInsensitivelyAndIgnoresBlankQuery() {
        let entries = [
            MobileTranscriptSearch.Entry(id: "u1", text: "Fix iOS build"),
            MobileTranscriptSearch.Entry(id: "a1", text: "Updated RemoteChatView.swift"),
            MobileTranscriptSearch.Entry(id: "a2", text: "Verified ios layout"),
        ]
        XCTAssertEqual(MobileTranscriptSearch.matchIDs(in: entries, query: "   "), [])
        XCTAssertEqual(MobileTranscriptSearch.matchIDs(in: entries, query: "IOS"), ["u1", "a2"])
        XCTAssertEqual(MobileTranscriptSearch.matchIDs(in: entries, query: "remotechat"), ["a1"])
    }

    func testStepsWithWrapAroundAndFormatsCounter() {
        XCTAssertEqual(MobileTranscriptSearch.steppedIndex(current: 0, delta: 1, count: 3), 1)
        XCTAssertEqual(MobileTranscriptSearch.steppedIndex(current: 2, delta: 1, count: 3), 0)
        XCTAssertEqual(MobileTranscriptSearch.steppedIndex(current: 0, delta: -1, count: 3), 2)
        XCTAssertEqual(MobileTranscriptSearch.steppedIndex(current: 0, delta: 1, count: 0), 0)
        XCTAssertEqual(MobileTranscriptSearch.counterText(index: 1, count: 5), "2 / 5")
        XCTAssertEqual(MobileTranscriptSearch.counterText(index: 0, count: 0), "无匹配")
    }
}
