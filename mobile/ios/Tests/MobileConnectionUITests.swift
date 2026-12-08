import XCTest

final class MobileConnectionUITests: XCTestCase {
    func testUnifiedComposerQuickMenu() {
        for appearance in ["Light", "Dark"] {
            let app = XCUIApplication()
            app.launchArguments = ["--dsh-mobile-test-url", "https://menu-\(UUID().uuidString.lowercased()).example/?token=fixture&name=Studio%20Mac",
                                   "--dsh-mobile-test-sessions", "[{\"sessionId\":\"menu\",\"cwd\":\"/work\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"Menu chat\"}}}]",
                                   "--dsh-mobile-test-messages", "[]", "-AppleInterfaceStyle", appearance]
            app.launch()
            app.buttons["新对话输入框"].tap()
            inspectQuickMenu(app, name: "new-menu-" + appearance)
            app.buttons["composerAction-plan"].tap()
            XCTAssertTrue(app.buttons["取消模式"].waitForExistence(timeout: 3))
            app.buttons["取消模式"].tap()
            app.buttons["返回远程首页"].tap()
            sessionRow(app, titled: "Menu chat").tap()
            inspectQuickMenu(app, name: "chat-menu-" + appearance)
            app.buttons["composerAction-goal"].tap()
            XCTAssertTrue(app.buttons["取消模式"].waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["发送"].isEnabled)
            app.buttons["取消模式"].tap()
            app.buttons["composerAdd"].tap()
            app.buttons["composerAction-files"].tap()
            XCTAssertFalse(app.buttons["composerAction-plan"].exists)
            let cancelPicker = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
            XCTAssertTrue(cancelPicker.waitForExistence(timeout: 10), app.debugDescription)
            keepScreenshot(app, name: "native-file-picker-" + appearance)
            cancelPicker.tap()
            app.terminate()
        }
    }

    func testReducedTransparencyKeepsFloatingControlsUsable() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://glass.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[{\"sessionId\":\"glass\",\"cwd\":\"/work\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"Glass chat\"}}}]",
                               "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-balance", "23.51",
                               "--dsh-mobile-test-reduce-transparency", "-AppleInterfaceStyle", "Dark"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        inspectQuickMenu(app, name: "new-menu-reduced-transparency")
        app.buttons["composerMenuDismiss"].tap()
        app.buttons["返回远程首页"].tap()
        sessionRow(app, titled: "Glass chat").tap()
        XCTAssertTrue(app.buttons["更多"].isHittable)
        XCTAssertTrue(app.buttons["返回"].isHittable)
        inspectQuickMenu(app, name: "chat-menu-reduced-transparency")
    }

    func testNewComposerRetainsFileAndModeAfterFailure() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://menu.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]", "--dsh-mobile-test-start", "delayed-failure",
                               "--dsh-mobile-test-attachments", "--dsh-mobile-test-many-attachments", "-AppleInterfaceStyle", "Dark",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        app.buttons["composerAdd"].tap()
        let plan = app.buttons["composerAction-plan"]
        XCTAssertTrue(plan.waitForExistence(timeout: 3))
        if !plan.isHittable { app.scrollViews.containing(.button, identifier: "composerAction-camera").firstMatch.swipeUp() }
        plan.tap()
        let input = app.descendants(matching: .any)["newConversationInput"]
        input.tap()
        input.typeText("review this file")
        app.buttons["newConversationSend"].tap()
        XCTAssertTrue(app.staticTexts["newConversationError"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["移除fixture.txt"].exists)
        XCTAssertTrue(app.buttons["取消模式"].exists)
        XCTAssertEqual(input.value as? String, "review this file")
        keepScreenshot(app, name: "composer-file-plan-error-large-text")
    }

    func testComposerAttachmentPickersAndUnavailableCamera() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://menu.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]", "--dsh-mobile-test-attachments"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        let addButton = app.buttons["composerAdd"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()
        let cameraAction = app.buttons["composerAction-camera"]
        XCTAssertTrue(cameraAction.waitForExistence(timeout: 5))
        cameraAction.tap()
        XCTAssertTrue(app.staticTexts["此设备无法使用相机，请选择照片"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["移除fixture.txt"].exists)
        app.buttons["composerAdd"].tap()
        app.buttons["composerAction-photos"].tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
        let loading = app.activityIndicators.firstMatch
        XCTAssertTrue(loading.waitForNonExistence(timeout: 15), app.debugDescription)
        keepScreenshot(app, name: "native-photo-picker")
        cancel.tap()
        XCTAssertTrue(app.buttons["移除fixture.txt"].exists)
    }

    func testNewComposerClearsDeliveredDraftWhenReturningFromChat() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://menu.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]", "--dsh-mobile-test-start", "success",
                               "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-attachments"]
        app.launch()
        XCTAssertTrue(app.staticTexts["launchBrand"].waitForNonExistence(timeout: 6))
        app.buttons["新对话输入框"].tap()
        let input = app.descendants(matching: .any)["newConversationInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("review this file")
        app.buttons["newConversationSend"].tap()
        XCTAssertTrue(app.buttons["返回"].waitForExistence(timeout: 5))
        app.buttons["返回"].tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["移除fixture.txt"].exists)
        XCTAssertNotEqual(input.value as? String, "review this file")
    }

    func testHostPlanAndGoalStateRemainManageable() throws {
        let app = XCUIApplication()
        let baseline: [String: Any] = ["asOfSeq": 2, "values": [
            "plan": ["active": true, "pending": false],
            "goal": ["goal": ["objective": "检查项目", "phase": "active"]]
        ]]
        app.launchArguments = ["--dsh-mobile-test-url", "https://menu.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[{\"sessionId\":\"state\",\"cwd\":\"/work\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"State chat\"}}}]",
                               "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-composer-projections",
                               String(decoding: try JSONSerialization.data(withJSONObject: baseline), as: UTF8.self)]
        app.launch()
        sessionRow(app, titled: "State chat").tap()
        XCTAssertTrue(app.buttons["退出方案模式"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["目标：检查项目"].exists)
        XCTAssertTrue(app.buttons["暂停目标"].exists)
        app.buttons["清除目标"].tap()
        XCTAssertTrue(app.alerts["清除当前目标？"].waitForExistence(timeout: 3))
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["目标：检查项目"].exists)
        keepScreenshot(app, name: "host-plan-goal-controls")
    }

    func testPluginMenuReportsUnavailableHostWithoutLosingDraft() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://menu.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]", "--dsh-mobile-test-attachments"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        app.buttons["composerAdd"].tap()
        app.buttons["composerAction-plugins"].tap()
        XCTAssertTrue(app.staticTexts["无法读取插件，此电脑可能不支持插件管理，请重试"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["重试"].exists)
        keepScreenshot(app, name: "native-plugin-unavailable")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["移除fixture.txt"].exists)
    }

    private func inspectQuickMenu(_ app: XCUIApplication, name: String) {
        let add = app.buttons["composerAdd"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        for action in ["camera", "photos", "files", "plugins", "plan", "goal"] {
            let row = app.buttons["composerAction-" + action]
            XCTAssertTrue(row.waitForExistence(timeout: 3))
            XCTAssertTrue(row.isHittable)
            XCTAssertGreaterThanOrEqual(row.frame.height, 44)
            XCTAssertGreaterThanOrEqual(row.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(row.frame.maxX, app.frame.maxX)
            XCTAssertLessThanOrEqual(row.frame.maxY, add.frame.minY)
        }
        keepScreenshot(app, name: name)
        app.buttons["composerMenuDismiss"].tap()
        XCTAssertTrue(app.buttons["composerAction-camera"].waitForNonExistence(timeout: 3))
        add.tap()
        XCTAssertTrue(app.buttons["composerAction-plan"].waitForExistence(timeout: 3))
    }

    func testSwitchComputerFromHomeShortcuts() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-second-computer", "--dsh-mobile-test-sessions", "[]"]
        app.launch()
        let studio = app.buttons["computerShortcut-https://studio.example"]
        let second = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                       "computerShortcut-", "Second Mac")).firstMatch
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        XCTAssertTrue(studio.isSelected)
        second.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertTrue(second.isSelected)
        XCTAssertFalse(studio.isSelected)
        studio.tap()
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        XCTAssertTrue(studio.isSelected)
        keepScreenshot(app, name: "native-home-computer-shortcuts")
    }

    func testEditAndDeletePairedComputers() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-second-computer", "--dsh-mobile-test-sessions", "[]"]
        app.launch()
        app.buttons["打开顶部菜单"].tap()
        app.buttons["设置"].tap()
        app.buttons["编辑Second Mac"].tap()
        let name = app.textFields["电脑名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(" 工作")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["Second Mac 工作"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["Studio Mac"].value as? String, "1")
        app.buttons["删除Second Mac 工作"].tap()
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["Second Mac 工作"].exists)
        app.buttons["删除Second Mac 工作"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertFalse(app.staticTexts["Second Mac 工作"].exists)
        XCTAssertEqual(app.switches["Studio Mac"].value as? String, "1")
        app.buttons["删除Studio Mac"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(app.buttons["连接电脑"].waitForExistence(timeout: 5))
    }

    func testManageComputersWhileDisconnected() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-second-computer", "--dsh-mobile-test-sessions", "[]"]
        app.launch()
        app.buttons["打开顶部菜单"].tap()
        app.buttons["设置"].tap()
        app.buttons["删除Studio Mac"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(app.buttons["连接电脑"].waitForExistence(timeout: 5))
        app.buttons["连接电脑"].tap()
        app.buttons["编辑Second Mac"].tap()
        let name = app.textFields["电脑名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(" 离线")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.buttons["删除Second Mac 离线"].waitForExistence(timeout: 5))
        app.buttons["删除Second Mac 离线"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertFalse(app.staticTexts["Second Mac 离线"].exists)
        XCTAssertTrue(app.buttons["连接"].exists)
    }

    func testBothBalancesAndModelSwitch() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://balance.example/?token=fixture&name=Balance",
                               "--dsh-mobile-test-sessions", "[{\"sessionId\":\"one\",\"cwd\":\"/work/Balance\",\"running\":false,\"updatedAt\":2,\"projections\":{\"values\":{\"title\":\"Balance chat\"}}}]",
                               "--dsh-mobile-test-balance", "23.51", "--dsh-mobile-test-api-balance", "86.77",
                               "--dsh-mobile-test-messages", "[]"]
        app.launch()
        app.buttons["打开顶部菜单"].tap()
        app.buttons["设置"].tap()
        XCTAssertTrue(app.staticTexts["账号余额 ¥23.51"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["API 余额 ¥86.77"].exists)
        app.buttons["关闭远程控制设置"].tap()
        app.buttons["新对话输入框"].tap()
        app.buttons["newConversationModel"].tap()
        XCTAssertTrue(app.buttons["V41 Flash · 账号"].exists)
        XCTAssertTrue(app.buttons["V41 Flash · API"].exists)
        app.buttons["V41 Flash · API"].tap()
        XCTAssertTrue(app.staticTexts["余额 ¥86.77"].waitForExistence(timeout: 3))
        app.buttons["newConversationModel"].tap()
        app.buttons["V41 Flash · 账号"].tap()
        XCTAssertTrue(app.staticTexts["余额 ¥23.51"].waitForExistence(timeout: 3))
        app.buttons["返回远程首页"].tap()
        sessionRow(app, titled: "Balance chat").tap()
        XCTAssertTrue(app.staticTexts["余额 ¥23.51"].waitForExistence(timeout: 3))
        app.buttons["选择模型"].tap()
        XCTAssertTrue(app.buttons["V41 Flash · 账号"].exists)
        XCTAssertTrue(app.buttons["V41 Flash · API"].exists)
        app.buttons["V41 Flash · API"].tap()
        XCTAssertTrue(app.staticTexts["余额 ¥86.77"].waitForExistence(timeout: 3))
        app.buttons["选择模型"].tap()
        app.buttons["V41 Flash · 账号"].tap()
        XCTAssertTrue(app.staticTexts["余额 ¥23.51"].waitForExistence(timeout: 3))
        app.buttons["更多"].tap()
        app.buttons["模型、权限与额度"].tap()
        XCTAssertTrue(app.buttons["V41 Flash · 账号"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["V41 Flash · API"].exists)
    }

    func testWelcomeBrandAndComputerConnection() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-welcome"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["welcomeBrand"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["组装无限可能，共探智能上限"].exists)
        XCTAssertTrue(app.buttons["连接电脑"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["在电脑应用中打开“连接手机”，扫码或粘贴链接后即可查看项目和对话"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["连接电脑"].tap()
        XCTAssertTrue(app.buttons["扫描二维码"].waitForExistence(timeout: 5))
    }

    func testProjectMenuAndAddFolderEntry() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions",
                               """
                               [{"sessionId":"one","cwd":"/work/TapgoAICoding","running":false,"updatedAt":2,"projections":{"values":{"title":"First"}}},{"sessionId":"two","cwd":"/work/Third","running":false,"updatedAt":1,"projections":{"values":{"title":"Second"}}}]
                               """]
        app.launch()
        app.buttons["新对话输入框"].tap()
        app.buttons["选择项目目录"].tap()
        XCTAssertTrue(app.buttons["不在项目中工作"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Third"].exists)
        XCTAssertTrue(app.buttons["添加新文件夹"].exists)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Third"].tap()
        XCTAssertTrue(app.staticTexts["Third"].exists)
        app.buttons["选择项目目录"].tap()
        app.buttons["添加新文件夹"].tap()
        XCTAssertTrue(app.navigationBars["添加项目"].waitForExistence(timeout: 3))
    }

    func testTopMenuSortAndManagement() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]",
                               "--dsh-mobile-test-balance", "23.51"]
        app.launch()
        app.buttons["打开顶部菜单"].tap()
        XCTAssertTrue(app.buttons["按项目"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["按时间倒序排列"].exists)
        XCTAssertTrue(app.buttons["添加连接"].exists)
        XCTAssertTrue(app.buttons["设置"].exists)
        XCTAssertTrue(app.staticTexts["¥23.51"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["按时间倒序排列"].tap()
        XCTAssertTrue(app.buttons["按时间倒序排列"].waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["添加连接"].exists)
        app.buttons["打开顶部菜单"].tap()
        let settings = app.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.staticTexts["远程控制"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Studio Mac"].exists)
        XCTAssertTrue(app.buttons["添加连接"].exists)
        XCTAssertTrue(app.switches["Studio Mac"].exists)
        let settingsScreenshot = XCTAttachment(screenshot: app.screenshot())
        settingsScreenshot.lifetime = .keepAlways
        add(settingsScreenshot)
    }

    func testNewConversationComposerLayout() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://studio.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]",
                               "--dsh-mobile-test-balance", "23.5067",
                               "--dsh-mobile-test-bonus", "5.00"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        XCTAssertTrue(app.buttons["返回远程首页"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Studio Mac"].exists)
        XCTAssertTrue(app.staticTexts["默认工作区"].exists)
        XCTAssertTrue(app.staticTexts["在这台 Mac 工作"].exists)
        XCTAssertTrue(app.textFields["newConversationInput"].exists)
        XCTAssertTrue(app.staticTexts["V41 Flash · 账号"].exists)
        XCTAssertTrue(app.staticTexts["余额 ¥28.51"].exists)
        let permission = app.buttons["访问权限"]
        let model = app.staticTexts["V41 Flash · 账号"]
        let balance = app.staticTexts["余额 ¥28.51"]
        XCTAssertGreaterThanOrEqual(permission.frame.height, 44)
        XCTAssertLessThanOrEqual(balance.frame.maxX, app.frame.maxX)
        XCTAssertLessThan(abs(model.frame.midY - balance.frame.midY), 12)
        XCTAssertLessThan(model.frame.maxX, balance.frame.minX)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["访问权限"].tap()
        XCTAssertTrue(app.buttons["完全权限"].waitForExistence(timeout: 3))
        app.buttons["完全权限"].tap()
        XCTAssertFalse(app.buttons["选择模型"].exists)
        dismissKeyboard(app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testModelAndBalanceStayInLowerToolbar() {
        for appearance in ["Light", "Dark"] {
            let app = XCUIApplication()
            app.launchArguments = ["--dsh-mobile-test-url", "https://toolbar.example/?token=fixture&name=Studio%20Mac",
                                   "--dsh-mobile-test-sessions", "[{\"sessionId\":\"toolbar\",\"cwd\":\"/work\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"Toolbar chat\"}}}]",
                                   "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-balance", "23.51",
                                   "-AppleInterfaceStyle", appearance]
            app.launch()
            app.buttons["新对话输入框"].tap()
            checkLowerToolbar(app, inputID: "newConversationInput", modelID: "newConversationModel", balanceID: "newConversationBalance")
            keepScreenshot(app, name: "new-toolbar-" + appearance)
            app.buttons["返回远程首页"].tap()
            sessionRow(app, titled: "Toolbar chat").tap()
            checkLowerToolbar(app, inputID: "chatComposerInput", modelID: "选择模型", balanceID: "availableBalance")
            keepScreenshot(app, name: "chat-toolbar-" + appearance)
        }
    }

    private func checkLowerToolbar(_ app: XCUIApplication, inputID: String, modelID: String, balanceID: String) {
        let input = app.descendants(matching: .any)[inputID]
        let model = app.buttons[modelID]
        let balance = app.staticTexts[balanceID]
        XCTAssertTrue(balance.waitForExistence(timeout: 5))
        for focused in [false, true, false] {
            if focused { input.tap() } else { dismissKeyboard(app) }
            if inputID == "chatComposerInput", app.buttons["expandChatComposer"].exists {
                XCTAssertFalse(app.keyboards.firstMatch.exists)
                app.buttons["expandChatComposer"].tap()
                XCTAssertTrue(model.waitForExistence(timeout: 3))
            }
            XCTAssertGreaterThanOrEqual(model.frame.minY, input.frame.maxY)
            XCTAssertGreaterThan(balance.frame.minY, input.frame.maxY)
            XCTAssertLessThan(abs(model.frame.midY - balance.frame.midY), 10)
            XCTAssertGreaterThanOrEqual(model.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(balance.frame.maxX, app.frame.maxX)
            XCTAssertTrue(model.isHittable)
            XCTAssertTrue(app.buttons["访问权限"].isHittable)
        }
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.firstMatch.exists else { return }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
    }

    func testChatKeyboardCanDismiss() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://keyboard.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"keyboard\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"键盘测试\"}}}]",
            "--dsh-mobile-test-events", "[]"
        ]
        app.launch()
        sessionRow(app, titled: "键盘测试").tap()
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["收起键盘"].exists)
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        dismissKeyboard(app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testReadingCompactsComposerAndRestoresDraftAfterMenu() throws {
        let messages: [[String: Any]] = (1...24).map {
            ["id": $0, "role": "assistant", "text": "阅读历史 \($0)\n\n这里有足够的正文用于真实滚动。"]
        }
        let app = try launchInteractionChat(messages: messages)
        let input = app.descendants(matching: .any)["chatComposerInput"]
        input.tap()
        input.typeText("Preserve this unsent draft")
        app.scrollViews["chatTranscript"].swipeDown()
        let expand = app.buttons["expandChatComposer"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let compactY = app.buttons["composerAdd"].frame.minY
        inspectQuickMenu(app, name: "reading-compact-menu")
        XCTAssertEqual(app.buttons["composerAdd"].frame.minY, compactY, accuracy: 2)
        app.buttons["composerMenuDismiss"].tap()
        XCTAssertTrue(expand.exists)
        keepScreenshot(app, name: "reading-compact-draft")
        expand.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Preserve this unsent draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        keepScreenshot(app, name: "reading-restored-draft")
    }

    func testReplyActionsFeedbackFilesAndFork() throws {
        let app = try launchReplyActions()
        app.buttons["复制回复"].tap()
        XCTAssertTrue(app.buttons["已复制回复"].waitForExistence(timeout: 3))
        app.buttons["赞这条回复"].tap()
        XCTAssertTrue(app.buttons["撤回赞"].waitForExistence(timeout: 3))
        app.buttons["踩这条回复"].tap()
        XCTAssertTrue(app.buttons["撤回踩"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["撤回赞"].exists)
        app.buttons["撤回踩"].tap()
        XCTAssertTrue(app.buttons["踩这条回复"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["replyTimestamp"].exists)
        keepScreenshot(app, name: "reply-actions-and-file-chip")
        app.buttons["replyFileChanges"].tap()
        app.buttons["changedFile-0"].tap()
        XCTAssertTrue(app.scrollViews["replyFileDiff"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["+new"].exists)
        XCTAssertTrue(app.staticTexts["-old"].exists)
        keepScreenshot(app, name: "reply-file-diff")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["关闭文件变更"].tap()
        app.buttons["分支新对话"].tap()
        app.buttons["从这条回复分支新对话"].tap()
        XCTAssertTrue(app.staticTexts["分支 · 原对话标题"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["测试回复正文"].exists)
        keepScreenshot(app, name: "reply-forked-chat")
    }

    func testRejectedFeedbackKeepsUnselectedRating() throws {
        let app = try launchReplyActions(mode: "feedback-rejected")
        app.buttons["赞这条回复"].tap()
        XCTAssertTrue(app.staticTexts["反馈未保存，请稍后重试"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["赞这条回复"].exists)
        XCTAssertFalse(app.buttons["撤回赞"].exists)
    }

    func testLostFeedbackResponseReadsCommittedRating() throws {
        let app = try launchReplyActions(mode: "feedback-response-lost")
        app.buttons["赞这条回复"].tap()
        XCTAssertTrue(app.buttons["撤回赞"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["提交结果未确认，已尝试刷新当前反馈"].exists)
        app.buttons["撤回赞"].tap()
        XCTAssertTrue(app.buttons["赞这条回复"].waitForExistence(timeout: 3))
    }

    func testUnconfirmedForkPreventsDuplicateCreation() throws {
        let app = try launchReplyActions(mode: "fork-response-lost")
        app.buttons["分支新对话"].tap()
        app.buttons["从这条回复分支新对话"].tap()
        XCTAssertTrue(app.staticTexts["分支创建结果未确认，请回到会话列表查看；此处不会重复创建"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["分支新对话"].isEnabled)
    }

    func testReplyActionsRemainReadableWithDarkAccessibilityText() throws {
        let app = try launchReplyActions(accessibility: true)
        let transcript = app.scrollViews["chatTranscript"]
        transcript.swipeUp()
        for label in ["复制回复", "赞这条回复", "踩这条回复", "分支新对话"] {
            let action = app.buttons[label]
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertLessThanOrEqual(action.frame.maxX, app.frame.maxX)
        }
        keepScreenshot(app, name: "reply-actions-dark-accessibility")
        app.buttons["replyFileChanges"].tap()
        XCTAssertTrue(app.buttons["changedFile-0"].waitForExistence(timeout: 5))
    }

    func testInvalidFileMetadataShowsFailureWithoutInventedChanges() throws {
        var app = try launchReplyActions(invalidMetadata: "summary")
        XCTAssertFalse(app.buttons["replyFileChanges"].exists)
        XCTAssertTrue(app.staticTexts["返回内容无法读取，请重试"].exists)
        XCTAssertTrue(app.buttons["复制回复"].isEnabled)
        app.terminate()
        app = try launchReplyActions(invalidMetadata: "diff")
        app.buttons["replyFileChanges"].tap()
        app.buttons["changedFile-0"].tap()
        XCTAssertTrue(app.staticTexts["返回内容无法读取，请重试"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.scrollViews["replyFileDiff"].exists)
    }

    func testExpiredFilePreviewsDoNotOfferIneffectiveRetries() throws {
        var app = try launchReplyActions(invalidMetadata: "expired-summary")
        XCTAssertTrue(app.staticTexts["这次文件变更的预览已不可用"].exists)
        XCTAssertFalse(app.buttons["重试"].exists)
        app.terminate()
        app = try launchReplyActions(invalidMetadata: "expired-diff")
        app.buttons["replyFileChanges"].tap()
        app.buttons["changedFile-0"].tap()
        XCTAssertTrue(app.staticTexts["这次文件变更的预览已不可用"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["重试"].exists)
    }

    private func launchReplyActions(mode: String? = nil, accessibility: Bool = false,
                                    invalidMetadata: String? = nil) throws -> XCUIApplication {
        let app = XCUIApplication()
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "time": 1_800_000_000_000, "data": ["turn": 1]],
            ["seq": 2, "type": "assistant/message", "time": 1_800_000_001_000,
             "data": ["turn": 1, "message": ["id": "reply-1", "role": "assistant",
                       "content": [["type": "text", "text": "测试回复正文"]]]]],
            ["seq": 3, "type": "turn/end", "time": 1_800_000_002_000, "data": ["turn": 1, "reason": ["kind": "completed"]]],
            ["seq": 4, "type": "workspace/changes", "data": ["turn": 1]]
        ]
        app.launchArguments = ["--dsh-mobile-test-url", "https://reply.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"reply\",\"cwd\":\"/work\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"回复操作\"}}}]",
            "--dsh-mobile-test-events", String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self),
            "--dsh-mobile-test-balance", "23.51", "--dsh-mobile-test-reply-actions",
            "--dsh-mobile-test-composer-projections", "{\"asOfSeq\":4,\"values\":{\"title\":\"原对话标题\"}}",
            "--dsh-mobile-test-change-summary", "{\"turn\":1,\"files\":[{\"path\":\"demo.txt\",\"display\":\"demo.txt\",\"added\":2,\"deleted\":1}],\"total\":1,\"added\":2,\"deleted\":1}",
            "--dsh-mobile-test-change-diff", "{\"kind\":\"text\",\"path\":\"demo.txt\",\"display\":\"demo.txt\",\"before\":true,\"after\":true,\"coarse\":false,\"hunks\":[{\"oldStart\":1,\"oldLines\":2,\"newStart\":1,\"newLines\":3,\"lines\":[\" keep\",\"-old\",\"+new\",\"+extra\"]}]}"
        ]
        if let mode { app.launchArguments.append(mode) }
        if let invalidMetadata {
            let flag = invalidMetadata.hasSuffix("summary") ? "--dsh-mobile-test-change-summary" : "--dsh-mobile-test-change-diff"
            let index = try XCTUnwrap(app.launchArguments.firstIndex(of: flag))
            app.launchArguments[index + 1] = invalidMetadata.hasPrefix("expired-") ? "__expired__" : invalidMetadata == "summary"
                ? "{\"turn\":1,\"files\":[],\"total\":1,\"added\":-1,\"deleted\":0}"
                : "{\"kind\":\"text\",\"path\":\"demo.txt\",\"display\":\"demo.txt\",\"before\":true,\"after\":true,\"coarse\":false,\"hunks\":[{\"oldStart\":1,\"oldLines\":1,\"newStart\":1,\"newLines\":1,\"lines\":[\"unprefixed\"]}]}"
        }
        if accessibility {
            app.launchArguments += ["-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        sessionRow(app, titled: "回复操作").tap()
        if invalidMetadata == "expired-summary" {
            XCTAssertTrue(app.staticTexts["这次文件变更的预览已不可用"].waitForExistence(timeout: 5))
        } else if invalidMetadata == "summary" {
            XCTAssertTrue(app.staticTexts["返回内容无法读取，请重试"].waitForExistence(timeout: 5))
        } else { XCTAssertTrue(app.buttons["replyFileChanges"].waitForExistence(timeout: 5), app.debugDescription) }
        XCTAssertTrue(app.buttons["赞这条回复"].isEnabled)
        return app
    }

    func testFixturePairingDoesNotRemainActive() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url",
                               "https://isolated-only.example/?token=fixture&name=Temporary%20Test%20Mac"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Temporary Test Mac"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertFalse(app.staticTexts["Temporary Test Mac"].exists)
    }

    func testAssistantMarkdownPresentation() throws {
        let app = XCUIApplication()
        let messages: [[String: Any]] = [
            ["id": 1, "role": "assistant", "reasoning": "先检查连接状态。", "text": ""],
            ["id": 2, "role": "assistant", "text": """
            ## 检查结果

            **服务正常**，详见 [文档](https://example.com)。

            第一行会继续
            第二行而不是硬换行。

            - 第一项
              - 子项目
            - [x] 已完成
            - [ ] 待完成

            ```bash
            printf ok
            ```

            | 项目 | 状态 |
            | --- | --- |
            | 连接 | 正常 |
            """]
        ]
        let payload = try JSONSerialization.data(withJSONObject: messages)
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://markdown.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"markdown\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"Markdown 示例\"}}}]",
            "--dsh-mobile-test-messages", String(decoding: payload, as: UTF8.self)
        ]
        app.launch()
        sessionRow(app, titled: "Markdown 示例").tap()
        XCTAssertTrue(app.staticTexts["检查结果"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "服务正常")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["printf ok"].exists)
        XCTAssertTrue(app.staticTexts["连接"].exists)
        XCTAssertTrue(app.staticTexts["第一行会继续 第二行而不是硬换行。"].exists)
        XCTAssertTrue(app.staticTexts["子项目"].exists)
        XCTAssertTrue(app.staticTexts["已完成"].exists)
        XCTAssertTrue(app.staticTexts["待完成"].exists)
        XCTAssertTrue(app.buttons["复制代码"].exists)
        XCTAssertTrue(app.buttons["思考过程"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testNativeTranscriptActivityGrouping() throws {
        let app = XCUIApplication()
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "user/message", "data": ["source": ["kind": "user"],
                "content": [["type": "text", "text": "检查项目"]]]],
            ["seq": 3, "type": "assistant/message", "data": ["message": ["content": []],
                "stream": [["type": "reasoning-chunks", "texts": ["先检查项目文件。"]]]]],
            ["seq": 31, "type": "assistant/message", "data": ["message": ["content": [
                ["type": "text", "text": "先确认本地文件状态。"]]]]],
            ["seq": 4, "type": "tool/call", "data": ["callId": "read-1", "name": "read",
                "arguments": "{\"file_path\":\"README.md\"}"]],
            ["seq": 5, "type": "tool/result", "data": ["message": ["source": ["callId": "read-1"],
                "isError": false]]],
            ["seq": 6, "type": "assistant/attempt", "data": [
                "stream": [["type": "chunk", "chunk": ["type": "reasoning-delta",
                    "text": "继续检查命令输出。"]]]]],
            ["seq": 7, "type": "tool/call", "data": ["callId": "bash-1", "name": "bash",
                "arguments": "{\"command\":\"pwd\"}"]],
            ["seq": 8, "type": "tool/result", "data": ["message": ["source": ["callId": "bash-1"],
                "isError": false]]],
            ["seq": 9, "type": "assistant/message", "data": ["message": ["content": [
                ["type": "text", "text": """
                **检查完成**，项目可以正常访问。

                ```text
                admin/tests/water-purifier/LongServiceGradeMemberInfoTest.php
                ```

                | 项目 | 同步前 | 同步后 |
                | --- | --- | --- |
                | 工作区 | 14 改 | 干净 |
                """]]]]],
            ["seq": 10, "type": "turn/end", "data": ["turn": 1]]
        ]
        let payload = try JSONSerialization.data(withJSONObject: events)
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://transcript.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"native-transcript\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"检查项目\"}}}]",
            "--dsh-mobile-test-events", String(decoding: payload, as: UTF8.self)
        ]
        app.launch()
        sessionRow(app, titled: "检查项目").tap()
        XCTAssertTrue(app.staticTexts["过程 · 2 项操作"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "过程 · 2 项操作").count, 1)
        XCTAssertFalse(app.staticTexts["README.md"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "检查完成")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["先确认本地文件状态。"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "复制回复")).count, 1)
        XCTAssertTrue(app.staticTexts["干净"].exists)
        XCTAssertFalse(app.staticTexts["工具运行完成"].exists)
        XCTAssertFalse(app.buttons["思考过程"].exists)
        let collapsed = XCTAttachment(screenshot: app.screenshot())
        collapsed.lifetime = .keepAlways
        add(collapsed)
        app.staticTexts["过程 · 2 项操作"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "先检查项目文件")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "继续检查命令输出")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["README.md"].exists)
        XCTAssertTrue(app.staticTexts["pwd"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testNativeTranscriptShowsLiveReply() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://stream.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"stream\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"实时回复\"}}}]",
            "--dsh-mobile-test-events", "[]",
            "--dsh-mobile-test-stream", "[{\"type\":\"start\"},{\"type\":\"chunk\",\"chunk\":{\"type\":\"text-delta\",\"text\":\"正在核对输出格式\"}}]"
        ]
        app.launch()
        sessionRow(app, titled: "实时回复").tap()
        XCTAssertTrue(app.staticTexts["正在核对输出格式"].waitForExistence(timeout: 5))
    }

    func testAssistantReplyGrowsAcrossChunksBeforeTurnEnds() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://chunks.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"chunks\",\"cwd\":\"/work\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"逐步回复\"}}}]",
            "--dsh-mobile-test-events", "[]",
            "--dsh-mobile-test-stream", "[{\"type\":\"start\"},{\"type\":\"chunk\",\"chunk\":{\"type\":\"text-delta\",\"text\":\"第一段\"}}]",
            "--dsh-mobile-test-append", "[\"，继续第二段\",\"，再到第三段\"]"
        ]
        app.launch()
        sessionRow(app, titled: "逐步回复").tap()
        for text in ["第一段", "第一段，继续第二段", "第一段，继续第二段，再到第三段"] {
            XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 5))
            XCTAssertTrue(app.descendants(matching: .any)["assistantReplyStreaming"].exists)
            XCTAssertTrue(app.buttons["停止运行"].exists)
            XCTAssertFalse(app.buttons["复制回复"].exists)
            if !text.hasSuffix("第三段") { app.buttons["追加测试回复"].tap() }
        }
        keepScreenshot(app, name: "assistant-reply-growing-before-completion")
    }

    func testStreamSettlementKeepsMessagesOrderedWithoutRepeatingPreamble() throws {
        let app = XCUIApplication()
        func frame(_ value: [String: Any]) -> [String: Any] { ["stream": value] }
        func event(_ value: [String: Any]) -> [String: Any] { ["event": value] }
        let preamble = "先检查第一步，再执行工具。"
        let batches: [[[String: Any]]] = [
            [frame(["type": "start", "attemptId": "a", "revision": 1, "turn": 1, "step": 1, "startedAfterSeq": 1]),
             frame(["type": "chunk", "attemptId": "a", "revision": 2, "index": 0,
                    "chunk": ["type": "text-delta", "index": 0, "text": "先检查第一步，"]])],
            [frame(["type": "chunk", "attemptId": "a", "revision": 3, "index": 1,
                    "chunk": ["type": "text-delta", "index": 0, "text": "再执行工具。"]]),
             event(["seq": 2, "type": "assistant/message", "surfaceOp": "append", "data": ["turn": 1, "step": 1,
                    "message": ["id": "preamble", "content": [["type": "text", "text": preamble]]]]])],
            [frame(["type": "end", "attemptId": "a", "revision": 4, "index": 2,
                    "outcome": ["kind": "committed", "seq": 2, "eventType": "assistant/message"]]),
             event(["seq": 3, "type": "tool/call", "data": ["turn": 1, "step": 1, "callId": "call", "name": "bash", "arguments": "{\"command\":\"echo ok\"}"]]),
             event(["seq": 4, "type": "tool/result", "data": ["message": ["source": ["callId": "call"], "content": [["type": "text", "text": "ok"]]]]])],
            [frame(["type": "start", "attemptId": "b", "revision": 5, "turn": 1, "step": 2, "startedAfterSeq": 4]),
             frame(["type": "chunk", "attemptId": "b", "revision": 6, "index": 0,
                    "chunk": ["type": "text-delta", "index": 0, "text": "最终答复第一段。"]])],
            [frame(["type": "chunk", "attemptId": "b", "revision": 7, "index": 1,
                    "chunk": ["type": "text-delta", "index": 0, "text": "\n\n第二段增量。"]]),
             event(["seq": 5, "type": "assistant/message", "surfaceOp": "append", "data": ["turn": 1, "step": 2,
                    "message": ["id": "final", "content": [["type": "text", "text": "最终答复第一段。\n\n第二段权威完整内容。"]]]]]),
             frame(["type": "end", "attemptId": "b", "revision": 8, "index": 2,
                    "outcome": ["kind": "committed", "seq": 5, "eventType": "assistant/message"]]),
             event(["seq": 6, "type": "turn/end", "data": ["turn": 1, "reason": ["kind": "completed"]]])]
        ]
        app.launchArguments = ["--dsh-mobile-test-url", "https://settlement.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"settlement\",\"cwd\":\"/work\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"流式衔接\"}}}]",
            "--dsh-mobile-test-events", "[{\"seq\":1,\"type\":\"turn/start\",\"data\":{\"turn\":1}}]",
            "--dsh-mobile-test-balance", "23.51", "--dsh-mobile-test-reply-actions",
            "--dsh-mobile-test-assistant-batches", String(decoding: try JSONSerialization.data(withJSONObject: batches), as: UTF8.self)]
        app.launch()
        sessionRow(app, titled: "流式衔接").tap()
        let advance = app.buttons["追加回复事件"]
        XCTAssertTrue(app.staticTexts["先检查第一步，"].waitForExistence(timeout: 5))
        advance.tap()
        XCTAssertTrue(app.staticTexts[preamble].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: preamble).count, 1)
        XCTAssertTrue(app.descendants(matching: .any)["assistantReplyStreaming"].exists)
        advance.tap()
        XCTAssertTrue(app.staticTexts["过程 · 1 项操作"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["复制回复"].exists)
        advance.tap()
        let first = app.staticTexts["最终答复第一段。"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let originalY = first.frame.minY
        keepScreenshot(app, name: "interleaved-live-message")
        advance.tap()
        XCTAssertTrue(app.staticTexts["第二段权威完整内容。"].waitForExistence(timeout: 5))
        XCTAssertEqual(first.frame.minY, originalY, accuracy: 3)
        XCTAssertEqual(app.staticTexts.matching(identifier: preamble).count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "复制回复").count, 1)
        XCTAssertFalse(app.descendants(matching: .any)["assistantReplyStreaming"].exists)
        keepScreenshot(app, name: "interleaved-settled-messages")
    }

    func testNumberedReplyKeepsMultiDigitMarkersOnOneLine() throws {
        let app = try launchInteractionChat(messages: [["id": 1, "role": "assistant", "text":
            "9. 第九项\n10. 第十项\n100. 第一百项"]])
        let single = app.staticTexts["9."]
        XCTAssertTrue(single.waitForExistence(timeout: 5))
        for marker in ["10.", "100."] {
            XCTAssertLessThanOrEqual(app.staticTexts[marker].frame.height, single.frame.height + 1)
        }
        XCTAssertEqual(app.staticTexts["第九项"].frame.minX, app.staticTexts["第一百项"].frame.minX, accuracy: 1)
        keepScreenshot(app, name: "multi-digit-reply-markers")
    }

    func testRunningTurnShowsProcessAndStopButton() {
        let app = XCUIApplication()
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "tool/call", "data": ["callId": "read-1", "name": "read",
                "arguments": "{\"file_path\":\"README.md\"}"]]
        ]
        let payload = try! JSONSerialization.data(withJSONObject: events)
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://running.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"running\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"运行中\"}}}]",
            "--dsh-mobile-test-events", String(decoding: payload, as: UTF8.self),
            "--dsh-mobile-test-send", "controlled-success"
        ]
        app.launch()
        sessionRow(app, titled: "运行中").tap()
        XCTAssertTrue(app.buttons["停止运行"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["README.md"].exists)
        app.staticTexts["过程 · 1 项操作"].tap()
        XCTAssertTrue(app.staticTexts["README.md"].exists)
        app.buttons["查看完整过程"].tap()
        XCTAssertTrue(app.buttons["关闭过程详情"].waitForExistence(timeout: 5))
        app.buttons["关闭过程详情"].tap()
        app.buttons["收起过程"].tap()
        XCTAssertFalse(app.staticTexts["README.md"].exists)
        XCTAssertTrue(app.buttons["停止运行"].exists)
        XCTAssertFalse(app.buttons["发送"].exists)
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        composer.typeText("Also check the mobile layout")
        XCTAssertTrue(app.buttons["发送"].isEnabled)
        XCTAssertFalse(app.buttons["停止运行"].exists)
        app.buttons["发送"].press(forDuration: 1)
        XCTAssertTrue(app.buttons["停止当前任务"].waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertEqual(composer.value as? String, "Also check the mobile layout")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["完成测试发送"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["停止运行"].exists)
        app.buttons["完成测试发送"].tap()
        XCTAssertTrue(app.buttons["停止运行"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["发送"].exists)
        keepScreenshot(app, name: "running-mobile-polymorphic-primary")
    }

    func testLongRunningProcessCanCollapseWithoutWaitingForCompletion() throws {
        var events: [[String: Any]] = [["seq": 1, "type": "turn/start", "data": ["turn": 1]]]
        for index in 1...40 {
            events.append(["seq": index + 1, "type": "tool/call", "data": [
                "callId": "read-\(index)", "name": "read",
                "arguments": "{\"file_path\":\"file-\(index).md\"}"]])
        }
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://process.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"long-process\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"长过程测试\"}}}]",
            "--dsh-mobile-test-events", String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)]
        app.launchArguments += ["-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        sessionRow(app, titled: "长过程测试").tap()
        let summary = app.staticTexts["过程 · 40 项操作"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        summary.tap()
        XCTAssertFalse(app.staticTexts["file-1.md"].exists)
        XCTAssertTrue(app.staticTexts["file-40.md"].isHittable)
        XCTAssertTrue(app.buttons["收起过程"].isHittable)
        keepScreenshot(app, name: "bounded-running-process-dark-large")
        app.buttons["查看完整过程"].tap()
        XCTAssertTrue(app.staticTexts["file-1.md"].waitForExistence(timeout: 5))
        app.buttons["关闭过程详情"].tap()
        app.buttons["收起过程"].tap()
        XCTAssertFalse(app.staticTexts["file-40.md"].exists)
        XCTAssertTrue(app.buttons["停止运行"].exists)
    }

    func testNextPromptSuggestionsFillDraftWithoutSending() throws {
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "turn/end", "data": ["turn": 1]],
            ["seq": 3, "type": "session/next-prompts-result", "data": ["turn": 1, "status": "ready",
                "prompts": ["解释实现步骤", "补充手机端自动化测试，覆盖任务执行中发送补充提示词、保留已有草稿和照片，以及断线恢复后再次显示推荐提示词"]]]
        ]
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://suggestions-\(UUID().uuidString.lowercased()).example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"suggestions\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"推荐测试\"}}}]",
            "--dsh-mobile-test-events", String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self),
            "--dsh-mobile-test-send", "controlled-success"]
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "推荐测试")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let acceptPill = app.buttons["nextPromptSuggestion"].firstMatch
        XCTAssertTrue(acceptPill.waitForExistence(timeout: 5))
        keepScreenshot(app, name: "native-next-prompt-inline")
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        XCTAssertEqual(composer.value as? String ?? "", "")
        XCTAssertFalse(app.buttons["发送"].isEnabled)
        // Typing directly replaces the grey inline suggestion without concatenating it.
        composer.tap()
        composer.typeText("自有草稿")
        XCTAssertEqual(composer.value as? String, "自有草稿")
        XCTAssertFalse(acceptPill.exists)
        app.buttons["清空输入"].tap()
        XCTAssertTrue(acceptPill.waitForExistence(timeout: 3))
        // Tapping the inline accept pill fills the editable draft without auto-sending.
        acceptPill.tap()
        XCTAssertEqual(composer.value as? String, "解释实现步骤")
        XCTAssertFalse(acceptPill.exists)
        XCTAssertFalse(app.buttons["完成测试发送"].exists)
        XCTAssertTrue(app.buttons["发送"].isEnabled)
        keepScreenshot(app, name: "native-next-prompt-draft")
    }

    func testRemoteProjectsAndSearch() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url",
            "https://studio.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            """
            [{"sessionId":"pin-one","cwd":"/work/TapgoAICoding","running":false,"updatedAt":4,"projections":{"values":{"title":"本项目最新代码应该是在 jkmacmini"}}},{"sessionId":"pin-two","cwd":"/work/Third","running":false,"updatedAt":3,"projections":{"values":{"title":"检查服务模块开发情况"}}},{"sessionId":"one","cwd":"/work/TapgoAICoding","running":false,"updatedAt":2,"projections":{"values":{"title":"修复手机布局"}}},{"sessionId":"two","cwd":"/work/Third","running":true,"updatedAt":1,"projections":{"values":{"title":"检查服务器"}}}]
            """,
            "--dsh-mobile-test-pins", "pin-one,pin-two",
            "--dsh-mobile-test-balance", "23.5067",
            "--dsh-mobile-test-bonus", "5.00",
            "--dsh-mobile-test-messages",
            "[{\"id\":1,\"role\":\"user\",\"text\":\"检查服务器状态\"},{\"id\":2,\"role\":\"assistant\",\"text\":\"服务运行正常。接下来检查三个 Mac 的连接入口与会话同步。\"},{\"id\":3,\"role\":\"tool\",\"text\":\"已运行 8 条命令\"},{\"id\":4,\"role\":\"assistant\",\"text\":\"三台 Mac 的 HTTPS 入口均已返回预期结果。现在核对手机端会话列表和电脑名称。\"},{\"id\":5,\"role\":\"tool\",\"text\":\"正在读取会话列表\"},{\"id\":6,\"role\":\"assistant\",\"text\":\"电脑名称可以在 Mac 设置里自定义，手机连接后自动显示，也允许在手机上单独改名。\"},{\"id\":7,\"role\":\"user\",\"text\":\"继续检查 iOS 界面与远程连接\"}]"
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["远程"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Studio Mac"].exists)
        XCTAssertTrue(app.staticTexts["置顶"].exists)
        XCTAssertTrue(app.staticTexts["TapgoAICoding"].exists)
        XCTAssertTrue(sessionRow(app, titled: "修复手机布局").exists)
        XCTAssertTrue(app.staticTexts["Third"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["搜索"].tap()
        let search = app.textFields["搜索项目或对话"]
        search.tap()
        search.typeText("服务器")
        XCTAssertTrue(sessionRow(app, titled: "检查服务器").exists)
        XCTAssertFalse(sessionRow(app, titled: "修复手机布局").exists)
        sessionRow(app, titled: "检查服务器").tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "服务运行正常")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["发送"].exists)
        XCTAssertTrue(app.staticTexts["余额 ¥28.51"].waitForExistence(timeout: 3))
        app.buttons["添加与会话设置"].tap()
        XCTAssertTrue(app.buttons["选择模型与权限"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["添加图片"].exists)
        app.buttons["选择模型与权限"].tap()
        XCTAssertTrue(app.staticTexts["访问权限"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["模型额度"].exists)
        XCTAssertTrue(app.staticTexts["充值余额 ¥23.51"].exists)
        XCTAssertTrue(app.staticTexts["赠金余额 ¥5.00"].exists)
        app.buttons["完成"].tap()
        XCTAssertTrue(app.staticTexts["V41 Flash · 账号"].exists)
        app.buttons["选择模型"].tap()
        XCTAssertTrue(app.staticTexts["选择模型"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["V41 Flash · 账号"].exists)
        app.buttons["完成"].tap()
        let chatScreenshot = XCTAttachment(screenshot: app.screenshot())
        chatScreenshot.lifetime = .keepAlways
        add(chatScreenshot)
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["访问权限"].exists)
        XCTAssertTrue(app.staticTexts["余额 ¥28.51"].exists)
        app.buttons["选择模型"].tap()
        XCTAssertTrue(app.staticTexts["选择模型"].waitForExistence(timeout: 3))
        app.buttons["完成"].tap()
        composer.tap()
        app.buttons["访问权限"].tap()
        XCTAssertTrue(app.buttons["仅可查看"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["工作区内修改"].exists)
        XCTAssertTrue(app.buttons["完全权限"].exists)
        let permissionScreenshot = XCTAttachment(screenshot: app.screenshot())
        permissionScreenshot.lifetime = .keepAlways
        add(permissionScreenshot)
        app.buttons["完全权限"].tap()
        let keyboardScreenshot = XCTAttachment(screenshot: app.screenshot())
        keyboardScreenshot.lifetime = .keepAlways
        add(keyboardScreenshot)
        dismissKeyboard(app)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testApprovalPromptAnswersOnPhone() throws {
        let app = XCUIApplication()
        let approval: [String: Any] = ["eventId": "approval-1", "agentId": "background-task", "toolName": "bash",
                                       "reason": "该命令会修改工作区之外的文件"]
        let payload = try JSONSerialization.data(withJSONObject: approval)
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://approval.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"approval\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"需要确认的任务\"}}}]",
            "--dsh-mobile-test-events", "[]",
            "--dsh-mobile-test-global-approval", String(decoding: payload, as: UTF8.self)
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["需要你的确认"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["bash"].exists)
        XCTAssertTrue(app.staticTexts["该命令会修改工作区之外的文件"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["允许一次"].tap()
        XCTAssertTrue(app.staticTexts["需要你的确认"].waitForNonExistence(timeout: 3))
    }

    func testQuestionPromptAnswersOnPhone() throws {
        let app = XCUIApplication()
        let question: [String: Any] = [
            "eventId": "question-1", "agentId": "question",
            "questions": [[
                "id": "q1", "header": "确认范围",
                "question": "本次改动要覆盖哪些平台？",
                "multiSelect": true,
                "options": [["label": "iOS"], ["label": "macOS"], ["label": "Windows"]]
            ]]
        ]
        let payload = try JSONSerialization.data(withJSONObject: question)
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://question.example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"question\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"需要选择的改动\"}}}]",
            "--dsh-mobile-test-events", "[]",
            "--dsh-mobile-test-global-question", String(decoding: payload, as: UTF8.self)
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["需要你的回答"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["本次改动要覆盖哪些平台？"].exists)
        XCTAssertFalse(app.buttons["questionSubmit"].isEnabled)
        app.buttons["iOS"].tap()
        app.buttons["macOS"].tap()
        XCTAssertTrue(app.buttons["questionSubmit"].isEnabled)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["questionSubmit"].tap()
        XCTAssertTrue(app.staticTexts["需要你的回答"].waitForNonExistence(timeout: 3))
    }

    func testCurrentMacAndSavedList() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url",
            "https://mac-mini.tail.example:8443/?token=fixture&name=Studio%20Mac"
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["远程"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Studio Mac"].exists)

        app.buttons["打开顶部菜单"].tap()
        app.buttons["设置"].tap()
        XCTAssertTrue(app.staticTexts["远程控制"].exists)
        XCTAssertTrue(app.staticTexts["Studio Mac"].exists)
        app.buttons["编辑Studio Mac"].tap()
        let rename = app.textFields["电脑名称"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.tap()
        rename.typeText(" 工作")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["Studio Mac 工作"].exists)

        app.buttons["关闭远程控制设置"].tap()
        app.buttons["远程, Studio Mac 工作"].tap()
        XCTAssertTrue(app.staticTexts["已配对的电脑"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Studio Mac 工作"].exists)
        XCTAssertFalse(app.buttons["重命名当前电脑"].exists)
        XCTAssertFalse(app.buttons["连接其他 Mac"].exists)
        app.buttons["完成"].tap()
        app.buttons["打开顶部菜单"].tap()
        app.buttons["添加连接"].tap()
        XCTAssertTrue(app.buttons["从剪贴板粘贴"].exists)

        let link = app.textFields["https://… 或 http://192.168.x.x:19389/?token=…"]
        link.tap()
        link.typeText("https://macbook-pro.tail.example:8443/?token=fixture2&name=MacBook%20Pro")
        app.buttons["连接"].tap()
        XCTAssertTrue(app.staticTexts["MacBook Pro"].waitForExistence(timeout: 5))

        app.buttons["远程, MacBook Pro"].tap()
        XCTAssertTrue(app.staticTexts["Studio Mac 工作"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["MacBook Pro"].exists)
        XCTAssertFalse(app.buttons["重命名当前电脑"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let studioRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Studio Mac 工作"))
            .allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(studioRow)
        studioRow?.tap()
        XCTAssertTrue(app.staticTexts["远程"].waitForExistence(timeout: 5))
    }

    func testReadingHistorySurvivesLiveReplyAndCanReturnToLatest() throws {
        let messages: [[String: Any]] = (1...24).map {
            ["id": $0, "role": "assistant", "text": "历史消息 \($0)\n\n这是用于验证阅读位置的完整回复。"]
        }
        let reply = (1...18).map { "流式段落 \($0)" }.joined(separator: "\n\n") + "\n\n实时回复末尾"
        let app = try launchInteractionChat(messages: messages, append: reply)
        let transcript = app.scrollViews["chatTranscript"]
        XCTAssertTrue(app.staticTexts["历史消息 24"].waitForExistence(timeout: 5))
        for _ in 0..<3 { transcript.swipeDown() }
        let visibleHistory = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "历史消息 "))
            .allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(visibleHistory)
        let label = try XCTUnwrap(visibleHistory?.label)
        let originalY = try XCTUnwrap(visibleHistory?.frame.midY)
        app.buttons["追加测试回复"].tap()
        XCTAssertTrue(app.buttons["chatJumpToLatest"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[label].isHittable)
        XCTAssertEqual(app.staticTexts[label].frame.midY, originalY, accuracy: 12)
        app.buttons["chatJumpToLatest"].tap()
        let tail = app.staticTexts["实时回复末尾"]
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: tail)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        keepScreenshot(app, name: "latest-stream-reply")
    }

    func testLiveReplyFollowsItsActualEnd() throws {
        let app = try launchInteractionChat(messages: [["id": 1, "role": "assistant", "text": "初始回复"]],
                                            append: (1...18).map { "实时内容 \($0)" }.joined(separator: "\n\n")
                                                + "\n\n长回复最后一段")
        app.buttons["追加测试回复"].tap()
        let tail = app.staticTexts["长回复最后一段"]
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: tail)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["chatJumpToLatest"].exists)
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(tail.isHittable)
        XCTAssertLessThan(tail.frame.maxY, composer.frame.minY)
        keepScreenshot(app, name: "live-reply-above-keyboard")
    }

    func testSendingKeepsEditsMadeWhileAwaitingResponse() throws {
        let app = try launchInteractionChat(append: "服务端已开始回复", send: "controlled-success")
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        composer.typeText("first message")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["正在发送"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["正在发送"].isEnabled)
        app.buttons["追加测试回复"].tap()
        XCTAssertFalse(app.buttons["正在发送"].isEnabled)
        composer.typeText(" next draft")
        app.buttons["完成测试发送"].tap()
        XCTAssertTrue(app.buttons["发送"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "next draft")
        XCTAssertFalse(app.buttons["停止运行"].exists)
        XCTAssertTrue(app.buttons["发送"].isEnabled)
        keepScreenshot(app, name: "preserved-draft-after-send")
    }

    func testSendResponseDoesNotInterruptLaterHistoryReading() throws {
        let messages: [[String: Any]] = (1...24).map {
            ["id": $0, "role": "assistant", "text": "历史消息 \($0)\n\n这是用于验证阅读位置的完整回复。"]
        }
        let app = try launchInteractionChat(messages: messages, send: "controlled-success")
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        composer.typeText("send while reading")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["完成测试发送"].waitForExistence(timeout: 5))
        dismissKeyboard(app)
        let transcript = app.scrollViews["chatTranscript"]
        transcript.swipeDown()
        let history = try XCTUnwrap(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "历史消息 "))
            .allElementsBoundByIndex.first { $0.isHittable })
        let label = history.label
        let originalY = history.frame.midY
        app.buttons["完成测试发送"].tap()
        XCTAssertTrue(app.buttons["发送"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[label].isHittable)
        XCTAssertEqual(app.staticTexts[label].frame.midY, originalY, accuracy: 12)
        XCTAssertTrue(app.buttons["chatJumpToLatest"].exists)
    }

    func testFailedSendKeepsDraftAndAllowsAnotherAttempt() throws {
        let app = try launchInteractionChat(send: "controlled-failure")
        let composer = app.descendants(matching: .any)["chatComposerInput"]
        composer.tap()
        composer.typeText("retry this message")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["完成测试发送"].waitForExistence(timeout: 5))
        app.buttons["完成测试发送"].tap()
        XCTAssertTrue(app.staticTexts["发送失败，草稿已保留，请再次发送"].waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "retry this message")
        XCTAssertTrue(app.buttons["发送"].isEnabled)
        XCTAssertFalse(app.buttons["重试"].exists)
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["正在发送"].waitForExistence(timeout: 5))
        app.buttons["完成测试发送"].tap()
    }

    func testTimeoutRetrySurvivesRelaunchAndKeepsNewDraft() {
        let app = XCUIApplication()
        let fixture = "https://retry-\(UUID().uuidString.lowercased()).example/?token=fixture&name=Studio"
        app.launchArguments = [
            "--dsh-mobile-test-url", fixture, "--dsh-mobile-test-send", "controlled-timeout",
            "--dsh-mobile-test-sessions",
            #"[{"sessionId":"retry","cwd":"/work/Retry","running":false,"updatedAt":1,"projections":{"values":{"title":"重试验收"}}}]"#,
            "--dsh-mobile-test-messages", #"[{"id":1,"role":"user","text":"repeat this text"}]"#,
            "--dsh-mobile-test-attachments"
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["launchBrand"].waitForNonExistence(timeout: 6))
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "重试验收")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let input = app.descendants(matching: .any)["chatComposerInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("repeat this text")
        app.buttons["发送"].tap()
        let complete = app.buttons["完成测试发送"]
        XCTAssertTrue(complete.waitForExistence(timeout: 5))
        complete.tap()
        let retry = app.buttons["retryOriginalMessage"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        keepScreenshot(app, name: "original-message-unconfirmed")
        app.terminate()
        app.launchArguments = app.launchArguments.filter { $0 != "--dsh-mobile-test-attachments" }
        app.launch()
        XCTAssertTrue(app.staticTexts["launchBrand"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "repeat this text")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "fixture.txt")).firstMatch.exists)
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        input.typeText(" with new edits")
        XCTAssertEqual(input.value as? String, "repeat this text with new edits")
        retry.tap()
        XCTAssertTrue(complete.waitForExistence(timeout: 5))
        complete.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        let expand = app.buttons["expandChatComposer"]
        if expand.exists { expand.tap() }
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "with new edits")
        XCTAssertFalse(app.buttons["移除fixture.txt"].exists)
    }

    func testApprovalNotificationSwitchesToItsSourceMacAndOpensSession() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://notification.example/?token=fixture&name=First%20Mac",
            "--dsh-mobile-test-second-computer",
            "--dsh-mobile-test-sessions", "[]",
            "--dsh-mobile-test-notification",
            #"{"computerId":"https://second.example","sessionId":"target-session","requestId":"approval-2"}"#,
            "--dsh-mobile-test-messages",
            #"[{"id":1,"role":"user","text":"审批通知来源会话"}]"#,
            "--dsh-mobile-test-global-approval",
            #"{"eventId":"approval-2","agentId":"target-session","toolName":"bash","reason":"来自来源电脑"}"#
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["launchBrand"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["来自 Second Mac 的开发确认"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["来自来源电脑"].exists)
        keepScreenshot(app, name: "notification-source-approval")
        app.buttons["允许一次"].tap()
        let transcript = app.scrollViews["chatTranscript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["审批通知来源会话"].waitForExistence(timeout: 5))
        keepScreenshot(app, name: "notification-target-transcript")
    }

    func testNewConversationFailureAndAdaptiveDarkComposer() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://creation.example/?token=fixture&name=Studio%20Mac",
                               "--dsh-mobile-test-sessions", "[]", "--dsh-mobile-test-balance", "23.51",
                               "--dsh-mobile-test-start", "delayed-failure",
                               "-AppleInterfaceStyle", "Dark",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        app.buttons["新对话输入框"].tap()
        let input = app.descendants(matching: .any)["newConversationInput"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("create a conversation")
        let send = app.buttons["newConversationSend"]
        XCTAssertGreaterThanOrEqual(send.frame.height, 44)
        XCTAssertLessThanOrEqual(send.frame.maxX, app.frame.maxX)
        XCTAssertTrue(send.isHittable)
        send.tap()
        XCTAssertTrue(app.staticTexts["newConversationProgress"].waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        XCTAssertTrue(app.staticTexts["newConversationError"].waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "create a conversation")
        XCTAssertTrue(app.buttons["newConversationRetry"].isHittable)
        keepScreenshot(app, name: "new-conversation-error-dark-large-text")
        app.buttons["newConversationRetry"].tap()
        XCTAssertTrue(app.staticTexts["newConversationProgress"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["newConversationError"].waitForExistence(timeout: 5))
    }

    func testToolDetailsPrioritizeCommandAndOutputOverReasoning() throws {
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "assistant/attempt", "data": ["stream": [
                ["type": "reasoning-chunks", "texts": [String(repeating: "详细思考记录。", count: 100)]]]]],
            ["seq": 3, "type": "tool/call", "data": ["callId": "bash", "name": "bash",
                "arguments": "{\"command\":\"printf progress; printf DONE\",\"description\":\"检查命令输出\"}"]],
            ["seq": 4, "type": "tool/result", "data": ["message": ["toolCallId": "bash",
                "content": [["type": "text", "text": "progress\nDONE"]]]]],
            ["seq": 5, "type": "turn/end", "data": ["turn": 1, "reason": ["kind": "completed"]]]
        ]
        let app = try launchProcessChat(events)
        app.staticTexts["过程 · 1 项操作"].tap()
        app.buttons["查看完整过程"].tap()
        XCTAssertTrue(app.staticTexts["printf progress; printf DONE"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["progress\nDONE"].isHittable)
        XCTAssertTrue(app.buttons["复制输出"].isHittable)
        XCTAssertTrue(app.staticTexts["已完成"].exists)
        XCTAssertFalse(app.staticTexts["processFullReasoning"].exists)
        keepScreenshot(app, name: "native-command-and-output")
        app.buttons["思考过程"].tap()
        XCTAssertTrue(app.staticTexts["processFullReasoning"].waitForExistence(timeout: 3))
        app.buttons["关闭过程详情"].tap()
        XCTAssertTrue(app.buttons["收起过程"].isHittable)
    }

    func testStoppedTurnIsNotPresentedAsToolFailure() throws {
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "time": 1000, "data": ["turn": 1]],
            ["seq": 2, "type": "tool/call", "data": ["callId": "bash", "name": "bash", "arguments": "{\"command\":\"sleep 90\"}"]],
            ["seq": 3, "type": "tool/result", "data": ["message": ["toolCallId": "bash", "isError": true,
                "content": [["type": "text", "text": "Error: tool call aborted"]]], "error": ["code": "ABORTED"]]],
            ["seq": 4, "type": "turn/end", "time": 6000, "data": ["turn": 1, "reason": ["kind": "aborted"]]]
        ]
        let app = try launchProcessChat(events)
        XCTAssertTrue(app.staticTexts["已停止 · 用时 5 秒"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["过程 · 1 项操作"].exists)
        XCTAssertFalse(app.staticTexts["过程 · 1 项操作，1 项失败"].exists)
        XCTAssertTrue(app.buttons["发送"].exists)
        XCTAssertFalse(app.buttons["停止运行"].exists)
        keepScreenshot(app, name: "native-stopped-turn")
    }

    func testModelSelectionWaitsForConfirmation() throws {
        try checkModelSelection(success: true)
    }

    func testRejectedModelSelectionKeepsPickerAndCurrentModel() throws {
        try checkModelSelection(success: false)
    }

    private func checkModelSelection(success: Bool) throws {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://model.example/?token=fixture&name=Studio",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"model\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"模型验收\"}}}]",
            "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-balance", "23.51", "--dsh-mobile-test-api-balance", "86.77",
            "--dsh-mobile-test-model-selection", success ? "model-success" : "model-failure"]
        app.launch()
        sessionRow(app, titled: "模型验收").tap()
        app.buttons["选择模型"].tap()
        let api = app.buttons["V41 Flash · API"]
        XCTAssertTrue(api.waitForExistence(timeout: 3))
        api.tap()
        XCTAssertTrue(app.buttons["完成测试模型切换"].waitForExistence(timeout: 3))
        XCTAssertFalse(api.isEnabled)
        XCTAssertFalse(app.buttons["V41 Flash · 账号"].isEnabled)
        app.buttons["完成测试模型切换"].tap()
        if success {
            XCTAssertTrue(app.staticTexts["余额 ¥86.77"].waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["完成"].exists)
        } else {
            XCTAssertTrue(app.staticTexts["模型切换被拒绝，请重试"].waitForExistence(timeout: 3))
            XCTAssertTrue(api.isEnabled)
            keepScreenshot(app, name: "native-model-selection-rejected")
            app.buttons["完成"].tap()
            XCTAssertTrue(app.staticTexts["余额 ¥23.51"].exists)
        }
    }

    private func launchProcessChat(_ events: [[String: Any]]) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://process.example/?token=fixture&name=Studio",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"process\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"过程验收\"}}}]",
            "--dsh-mobile-test-events", String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self),
            "--dsh-mobile-test-balance", "23.51"]
        app.launch()
        sessionRow(app, titled: "过程验收").tap()
        return app
    }

    func testHeaderUsesHostTitleProjection() {
        let app = XCUIApplication()
        app.launchArguments = ["--dsh-mobile-test-url", "https://title.example/?token=fixture&name=Studio",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"title\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"列表中的旧标题\"}}}]",
            "--dsh-mobile-test-messages", "[]", "--dsh-mobile-test-balance", "23.51",
            "--dsh-mobile-test-composer-projections", "{\"asOfSeq\":8,\"values\":{\"title\":\"Host 更新的任务标题\"}}"]
        app.launch()
        sessionRow(app, titled: "列表中的旧标题").tap()
        XCTAssertTrue(app.staticTexts["Host 更新的任务标题"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["列表中的旧标题"].exists)
    }

    func testNonzeroShellExitIsVisibleInProcessDetails() throws {
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "tool/call", "data": ["callId": "bash", "name": "bash", "arguments": "{\"command\":\"python3 -c invalid\"}"]],
            ["seq": 3, "type": "tool/result", "data": ["message": ["toolCallId": "bash", "isError": false,
                "content": [["type": "text", "text": "SyntaxError\n[exit code: 1]"]]]]],
            ["seq": 4, "type": "turn/end", "data": ["turn": 1, "reason": ["kind": "completed"]]]
        ]
        let app = try launchProcessChat(events)
        app.staticTexts["过程 · 1 项操作，1 项失败"].tap()
        app.buttons["查看完整过程"].tap()
        XCTAssertTrue(app.staticTexts["退出码 1"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["SyntaxError\n[exit code: 1]"].isHittable)
        keepScreenshot(app, name: "native-shell-nonzero-exit")
        app.buttons["关闭过程详情"].tap()
    }

    func testLiveOutputStaysBoundedAndDoesNotReopenCollapsedDetails() throws {
        try checkLiveOutput(largeText: false)
    }

    func testLiveOutputWithDarkAppearanceAndAccessibilityText() throws {
        try checkLiveOutput(largeText: true)
    }

    private func checkLiveOutput(largeText: Bool) throws {
        let app = XCUIApplication()
        let events: [[String: Any]] = [
            ["seq": 1, "type": "turn/start", "data": ["turn": 1]],
            ["seq": 2, "type": "tool/call", "data": ["callId": "shell", "name": "bash", "arguments": "{\"command\":\"python3 progress.py\",\"description\":\"Streaming command\"}"]],
            ["seq": 3, "type": "job/registered", "data": ["jobId": "job", "owner": "live-output", "toolCall": ["callId": "shell", "rootCallId": "shell"]]]
        ]
        let batches: [[[String: Any]]] = [
            [["jobId": "job", "frame": ["type": "opened", "from": 0, "job": ["id": "job", "owner": "live-output"]]],
             ["jobId": "job", "frame": ["type": "output", "chunks": [["at": 0, "text": "line one\n"]], "next": 9]]],
            [["jobId": "job", "frame": ["type": "output", "chunks": [["at": 9, "text": "line two\n"]], "next": 18]]],
            [["jobId": "job", "frame": ["type": "output", "chunks": [["at": 18, "text": "line three\n"]], "next": 29]]],
            [["jobId": "job", "frame": ["type": "status", "job": ["id": "job", "status": "killed"]]]]
        ]
        app.launchArguments = ["--dsh-mobile-test-url", "https://live.example/?token=fixture&name=Studio",
            "--dsh-mobile-test-sessions", "[{\"sessionId\":\"live-output\",\"cwd\":\"/work/TapgoAICoding\",\"running\":true,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"实时输出验收\"}}}]",
            "--dsh-mobile-test-events", String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self),
            "--dsh-mobile-test-tool-output", String(decoding: try JSONSerialization.data(withJSONObject: batches), as: UTF8.self),
            "--dsh-mobile-test-balance", "23.51"]
        if largeText { app.launchArguments += ["-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        sessionRow(app, titled: "实时输出验收").tap()
        app.staticTexts["过程 · 1 项操作"].tap()
        XCTAssertTrue(app.staticTexts["liveToolPreview"].waitForExistence(timeout: 3))
        app.buttons["查看完整过程"].tap()
        let output = app.staticTexts["liveToolOutputText"]
        XCTAssertTrue(output.waitForExistence(timeout: 3))
        XCTAssertEqual(output.label, "line one\n")
        app.buttons["暂停跟随"].tap()
        app.buttons["advanceDetailOutput"].tap()
        XCTAssertTrue(output.label.contains("line two"))
        XCTAssertTrue(app.buttons["回到最新"].exists)
        app.buttons["全部收起"].tap()
        app.buttons["advanceDetailOutput"].tap()
        XCTAssertFalse(output.exists)
        app.staticTexts["toolDetailTitle-shell"].tap()
        XCTAssertTrue(output.waitForExistence(timeout: 3))
        XCTAssertTrue(output.label.contains("line three"))
        app.buttons["advanceDetailOutput"].tap()
        XCTAssertTrue(app.staticTexts["已停止 · 保留部分输出"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["关闭过程详情"].isHittable)
        XCTAssertTrue(app.buttons["全部收起"].isHittable)
        keepScreenshot(app, name: largeText ? "live-output-dark-large" : "live-output-stopped-partial")
        app.buttons["关闭过程详情"].tap()
        app.buttons["收起过程"].tap()
        XCTAssertFalse(app.staticTexts["liveToolPreview"].exists)
        XCTAssertTrue(app.buttons["停止运行"].exists)
    }

    private func launchInteractionChat(messages: [[String: Any]] = [], append: String? = nil,
                                       send: String? = nil) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--dsh-mobile-test-url", "https://interaction-\(UUID().uuidString.lowercased()).example/?token=fixture&name=Studio%20Mac",
            "--dsh-mobile-test-sessions",
            "[{\"sessionId\":\"interaction\",\"cwd\":\"/work/TapgoAICoding\",\"running\":false,\"updatedAt\":1,\"projections\":{\"values\":{\"title\":\"交互测试\"}}}]",
            "--dsh-mobile-test-messages", String(decoding: try JSONSerialization.data(withJSONObject: messages), as: UTF8.self),
            "--dsh-mobile-test-balance", "23.51"
        ]
        if let append {
            app.launchArguments += ["--dsh-mobile-test-append",
                                    String(decoding: try JSONSerialization.data(withJSONObject: [append]), as: UTF8.self)]
        }
        if let send { app.launchArguments += ["--dsh-mobile-test-send", send] }
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "交互测试")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chatComposerInput"].waitForExistence(timeout: 5))
        return app
    }

    private func sessionRow(_ app: XCUIApplication, titled title: String) -> XCUIElement {
        let row = app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, "\(title)，")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        return row
    }

    private func keepScreenshot(_ app: XCUIApplication, name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

}
