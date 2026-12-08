import XCTest

final class MobileLiveActivityTests: XCTestCase {
    @available(iOS 16.1, *)
    func testDecodesLegacyHostApnsContentStateWithoutOptionalFields() throws {
        let json = #"{"startedAt":1700000100,"detail":"正在运行命令 · git status","running":true}"#
        let state = try JSONDecoder().decode(DshTaskActivityAttributes.ContentState.self,
                                             from: Data(json.utf8))
        XCTAssertEqual(state.startedAt, 1_700_000_100)
        XCTAssertEqual(state.detail, "正在运行命令 · git status")
        XCTAssertTrue(state.running)
        XCTAssertNil(state.sessionTitle)
        XCTAssertNil(state.activeTaskCount)
        XCTAssertNil(state.recentTasks)
    }

    @available(iOS 16.1, *)
    func testCodexStyleMultiTaskStateRoundTripsUnderPayloadBudget() throws {
        let sessions = [
            MobileLiveActivityFormatting.SessionEntry(
                sessionId: "s-active", title: "/goal 全面排查整个管理后台", project: "Tapgo",
                running: true, updatedAt: 1_700_000_300_000),
            MobileLiveActivityFormatting.SessionEntry(
                sessionId: "s-done-1", title: "之前一直对净水器滤芯数据、累计制水做统计", project: "Tapgo",
                running: false, updatedAt: 1_700_000_200_000),
            MobileLiveActivityFormatting.SessionEntry(
                sessionId: "s-done-2", title: "九曲酒店现在使用的前台酒店管理系统", project: "Hotel",
                running: false, updatedAt: 1_700_000_150_000),
            MobileLiveActivityFormatting.SessionEntry(
                sessionId: "s-other-running", title: "后台并发检查接口", project: "API",
                running: true, updatedAt: 1_700_000_100_000),
        ]

        let rows = MobileLiveActivityFormatting.secondaryRows(
            from: sessions, excludingSessionId: "s-active", limit: 2)
        XCTAssertEqual(rows.count, 2)
        // Other running sessions are prioritized ahead of completed sessions.
        XCTAssertEqual(rows[0].title, "后台并发检查接口")
        XCTAssertTrue(rows[0].running)
        XCTAssertEqual(rows[0].startedAt, 1_700_000_100)
        XCTAssertEqual(rows[1].title, "之前一直对净水器滤芯数据、累计制水做统计")
        XCTAssertFalse(rows[1].running)
        XCTAssertNil(rows[1].startedAt)

        let state = DshTaskActivityAttributes.ContentState(
            startedAt: 1_700_000_300,
            detail: "浏览器已验证两条恢复路径",
            running: true,
            sessionTitle: "/goal 全面排查整个管理后台",
            activeTaskCount: 2,
            recentTasks: rows)
        let encoded = try JSONEncoder().encode(state)
        XCTAssertLessThan(encoded.count, 1024)
        let decoded = try JSONDecoder().decode(DshTaskActivityAttributes.ContentState.self, from: encoded)
        XCTAssertEqual(decoded, state)
    }

    func testLiveDetailPrioritizesActiveToolThenCleanStreamingText() {
        XCTAssertEqual(
            MobileLiveActivityFormatting.liveDetail(
                activeToolLine: "正在运行命令 · pnpm test",
                liveAssistantText: "**已经完成验证**",
                liveReasoning: "先查日志",
                lastToolLine: "已读取文件"),
            "正在运行命令 · pnpm test")

        XCTAssertEqual(
            MobileLiveActivityFormatting.liveDetail(
                activeToolLine: nil,
                liveAssistantText: "### 进度汇报\n- **浏览器已验证两条恢复路径**：`粉丝同步` 正常",
                liveReasoning: "先查日志",
                lastToolLine: "已读取文件"),
            "浏览器已验证两条恢复路径：粉丝同步 正常")

        XCTAssertEqual(
            MobileLiveActivityFormatting.liveDetail(
                activeToolLine: nil,
                liveAssistantText: "",
                liveReasoning: "正在核对数据库字段\n准备发起第二次重试",
                lastToolLine: "已读取文件"),
            "准备发起第二次重试")
    }
}
