import XCTest

final class MobileDiffLinesTests: XCTestCase {
    func testAssignsOldAndNewLineNumbersAcrossMixedChanges() {
        let rows = MobileDiffLines.rows(
            oldStart: 10,
            newStart: 20,
            lines: [" keep", "-old", "+new1", "+new2", "\\ No newline at end of file", " tail"]
        )
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows[0], .init(oldLine: 10, newLine: 20, kind: .context, text: " keep"))
        XCTAssertEqual(rows[1], .init(oldLine: 11, newLine: nil, kind: .deleted, text: "-old"))
        XCTAssertEqual(rows[2], .init(oldLine: nil, newLine: 21, kind: .added, text: "+new1"))
        XCTAssertEqual(rows[3], .init(oldLine: nil, newLine: 22, kind: .added, text: "+new2"))
        XCTAssertEqual(rows[4], .init(oldLine: nil, newLine: nil, kind: .meta, text: "\\ No newline at end of file"))
        XCTAssertEqual(rows[5], .init(oldLine: 12, newLine: 23, kind: .context, text: " tail"))
    }

    func testFormatsGutterCellsAndWidths() {
        XCTAssertEqual(MobileDiffLines.gutterWidth(maxLine: 8), 2)
        XCTAssertEqual(MobileDiffLines.gutterWidth(maxLine: 120), 3)
        XCTAssertEqual(MobileDiffLines.gutterText(7, width: 3), "  7")
        XCTAssertEqual(MobileDiffLines.gutterText(nil, width: 3), "   ")
    }
}
