import Foundation
import XCTest

final class MobileSubagentContextTests: XCTestCase {
    func testBuildsContinuableAndReadOnlyContextsAndRejectsExternalRuns() throws {
        let continuableEntry = MobileSubagentEntry(
            id: "child-1", name: "researcher", label: "调研代码", mode: "continuable", createdAt: 100)
        let continuable = try XCTUnwrap(MobileSubagentContext.from(entry: continuableEntry, parentSessionId: "parent-1"))
        XCTAssertTrue(continuable.isContinuable)
        XCTAssertFalse(continuable.isReadOnly)
        XCTAssertTrue(continuable.isLocalOpenable)
        XCTAssertEqual(continuable.headerBadge, "子智能体 · 可续接")

        let oneShotEntry = MobileSubagentEntry(
            id: "child-2", name: nil, label: "单次检查", mode: "one-shot", createdAt: 200)
        let oneShot = try XCTUnwrap(MobileSubagentContext.from(entry: oneShotEntry, parentSessionId: "parent-1"))
        XCTAssertFalse(oneShot.isContinuable)
        XCTAssertTrue(oneShot.isReadOnly)
        XCTAssertEqual(oneShot.headerBadge, "子智能体 · 单次任务")
        XCTAssertTrue(oneShot.readOnlyNotice.contains("仅支持查看"))

        let externalEntry = MobileSubagentEntry(
            id: "ext-1", name: "claude", label: nil, mode: "external", createdAt: 300)
        XCTAssertNil(MobileSubagentContext.from(entry: externalEntry, parentSessionId: "parent-1"))
        XCTAssertEqual(MobileSubagentContext.localizedMode("external"), "外部执行")
        XCTAssertEqual(MobileSubagentContext.localizedMode("unknown"), "未知模式")
    }

    func testBuildsSubagentPromptInterruptAndModelSelectionWireArguments() throws {
        let promptArgs = MobileSubagentContext.promptArguments(
            childSessionId: "child-1",
            requestId: "req-1",
            delivery: .steer,
            content: [["type": "text", "text": "继续检查"]],
            timeZoneIdentifier: "Asia/Shanghai")
        let req = try XCTUnwrap(promptArgs["request"] as? [String: Any])
        XCTAssertEqual(req["childSessionId"] as? String, "child-1")
        XCTAssertEqual(req["requestId"] as? String, "req-1")
        XCTAssertEqual(req["delivery"] as? String, "steer")
        XCTAssertEqual(req["clientTimeZone"] as? String, "Asia/Shanghai")

        let interruptArgs = MobileSubagentContext.interruptArguments(childSessionId: "child-1")
        XCTAssertEqual(interruptArgs["childSessionId"] as? String, "child-1")

        let modelArgs = MobileSubagentContext.selectModelArguments(
            childSessionId: "child-1", provider: "deepseek-account", model: "deepseek-v41-flash", reasoningEffort: "high")
        let modelReq = try XCTUnwrap(modelArgs["request"] as? [String: Any])
        XCTAssertEqual(modelReq["childSessionId"] as? String, "child-1")
        XCTAssertEqual(modelReq["provider"] as? String, "deepseek-account")
        XCTAssertEqual(modelReq["model"] as? String, "deepseek-v41-flash")
        XCTAssertEqual(modelReq["reasoningEffort"] as? String, "high")
    }
}
