import XCTest
import Foundation

final class MobileFileBrowserTests: XCTestCase {
    func testJoinsAndWalksPaths() {
        XCTAssertEqual(MobileFileBrowser.child("src", of: ""), "src")
        XCTAssertEqual(MobileFileBrowser.child("main.swift", of: "src/app"), "src/app/main.swift")
        XCTAssertEqual(MobileFileBrowser.parent(of: "src/app/main.swift"), "src/app")
        XCTAssertEqual(MobileFileBrowser.parent(of: "src"), "")
        XCTAssertEqual(MobileFileBrowser.parent(of: ""), "")
        XCTAssertEqual(MobileFileBrowser.display(""), "/")
        XCTAssertEqual(MobileFileBrowser.display("src"), "src")
    }

    func testSortsDirectoriesBeforeFilesByName() {
        let entries = [
            MobileDirectoryEntry(name: "zeta.txt", type: "file", size: 12),
            MobileDirectoryEntry(name: "Alpha", type: "directory", size: nil),
            MobileDirectoryEntry(name: "beta.txt", type: "file", size: nil),
            MobileDirectoryEntry(name: "beta", type: "directory", size: nil),
        ]
        XCTAssertEqual(MobileFileBrowser.sorted(entries).map(\.name),
                       ["Alpha", "beta", "beta.txt", "zeta.txt"])
    }

    func testBuildsReadableEntryLabels() {
        XCTAssertEqual(MobileFileBrowser.accessibilityLabel(for: MobileDirectoryEntry(name: "src", type: "directory", size: nil)),
                       "src，文件夹")
        XCTAssertEqual(MobileFileBrowser.accessibilityLabel(for: MobileDirectoryEntry(name: "a.txt", type: "file", size: 4_096)),
                       "a.txt，文件，\(MobileFileSize.format(4_096))")
        XCTAssertEqual(MobileFileBrowser.accessibilityLabel(for: MobileDirectoryEntry(name: "link", type: "other", size: nil)),
                       "link，其他条目")
    }

    func testFiltersByNameAndMapsHostCodes() {
        let entries = [
            MobileDirectoryEntry(name: "Sources", type: "directory", size: nil),
            MobileDirectoryEntry(name: "README.md", type: "file", size: 10),
        ]
        XCTAssertEqual(MobileFileBrowser.filtered(entries, search: " read ").map(\.name), ["README.md"])
        XCTAssertEqual(MobileFileBrowser.filtered(entries, search: "").count, 2)
        XCTAssertEqual(MobileWorkspaceError.message(code: "workspace-file/not-found", fallback: "x"), "文件或目录不存在")
        XCTAssertEqual(MobileWorkspaceError.message(code: "unknown/code", fallback: "Host 消息"), "Host 消息")
        XCTAssertEqual(MobileWorkspaceError.message(code: nil, fallback: nil), "读取失败，请重试")
    }

    func testDecodesTheHostListing() throws {
        let json = #"{"path":"src","entries":[{"name":"main.swift","type":"file","size":42},{"name":"sub","type":"directory"}],"truncated":false}"#
        let listing = try JSONDecoder().decode(MobileDirectoryListing.self, from: Data(json.utf8))
        XCTAssertEqual(listing.path, "src")
        XCTAssertEqual(listing.entries.count, 2)
        XCTAssertTrue(listing.entries[1].isDirectory)
        XCTAssertEqual(listing.entries[0].size, 42)
        XCTAssertFalse(listing.truncated)
    }

    func testBuildsBreadcrumbsAndSemanticSymbols() {
        let crumbs = MobileFileBrowser.breadcrumbs(for: "mobile/ios/Sources")
        XCTAssertEqual(crumbs.map(\.title), ["根目录", "mobile", "ios", "Sources"])
        XCTAssertEqual(crumbs.map(\.path), ["", "mobile", "mobile/ios", "mobile/ios/Sources"])
        XCTAssertEqual(MobileFileBrowser.breadcrumbs(for: "").count, 1)

        XCTAssertEqual(MobileFileBrowser.symbol(for: "RemoteChatView.swift"), "swift")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "index.ts"), "chevron.left.forwardslash.chevron.right")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "project.yml"), "curlybraces")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "README.md"), "doc.plaintext")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "shot.png"), "photo")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "run.sh"), "terminal")
        XCTAssertEqual(MobileFileBrowser.symbol(for: "Makefile"), "doc.text")
    }
}
