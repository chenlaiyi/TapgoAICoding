import XCTest

final class MobileSyntaxTokenizerTests: XCTestCase {
    func testTokenizesSwiftKeywordsTypesStringsNumbersAndComments() {
        let code = "let count: Int = 42 // answer\nlet msg = \"hi \\\"ok\\\"\""
        let tokens = MobileSyntaxTokenizer.tokenize(code, language: "swift")
        XCTAssertEqual(tokens.map(\.text).joined(), code)
        XCTAssertTrue(tokens.contains(.init(kind: .keyword, text: "let")))
        XCTAssertTrue(tokens.contains(.init(kind: .type, text: "Int")))
        XCTAssertTrue(tokens.contains(.init(kind: .number, text: "42")))
        XCTAssertTrue(tokens.contains(.init(kind: .comment, text: "// answer")))
        XCTAssertTrue(tokens.contains(.init(kind: .string, text: "\"hi \\\"ok\\\"\"")))
    }

    func testRespectsLanguageSpecificComments() {
        let py = "def greet(): # hello\n    return True"
        let pyTokens = MobileSyntaxTokenizer.tokenize(py, language: "python")
        XCTAssertEqual(pyTokens.map(\.text).joined(), py)
        XCTAssertTrue(pyTokens.contains(.init(kind: .keyword, text: "def")))
        XCTAssertTrue(pyTokens.contains(.init(kind: .comment, text: "# hello")))
        XCTAssertTrue(pyTokens.contains(.init(kind: .keyword, text: "True")))

        let sql = "SELECT id FROM users -- active"
        let sqlTokens = MobileSyntaxTokenizer.tokenize(sql, language: "sql")
        XCTAssertEqual(sqlTokens.map(\.text).joined(), sql)
        XCTAssertTrue(sqlTokens.contains(.init(kind: .keyword, text: "SELECT")))
        XCTAssertTrue(sqlTokens.contains(.init(kind: .comment, text: "-- active")))
    }

    func testEmptyInputProducesNoTokens() {
        XCTAssertTrue(MobileSyntaxTokenizer.tokenize("", language: "ts").isEmpty)
    }
}
