import XCTest

final class Flow: XCTestCase {
    #if targetEnvironment(simulator)
        @MainActor
        func testGuide() {
            let app = XCUIApplication()
            app.launchArguments = ["--guide-preview"]
            app.launch()
            continueAfterFailure = false
            app.buttons["新建项目"].tap()
            app.buttons["生成模拟采集项目"].tap()
            let hint = app.staticTexts["偏暗，增加照明后补拍"]
            XCTAssertTrue(hint.waitForExistence(timeout: 6))
            let photo = XCTAttachment(screenshot: app.screenshot())
            photo.name = "Guide"
            photo.lifetime = .keepAlways
            add(photo)
            app.buttons["辅助线"].tap()
            app.buttons["关闭"].tap()
            XCTAssertTrue(hint.waitForNonExistence(timeout: 5))
            app.buttons["辅助线"].tap()
            app.buttons["标准"].tap()
            XCTAssertTrue(hint.waitForExistence(timeout: 5))
            app.buttons["检查结构"].tap()
            XCTAssertTrue(app.staticTexts["已采集结构"].waitForExistence(timeout: 5))
            app.buttons["复位"].tap()
            let pit = XCTAttachment(screenshot: app.screenshot())
            pit.name = "Pit"
            pit.lifetime = .keepAlways
            add(pit)
            app.buttons["仅多视角清晰面"].tap()
            app.buttons["继续扫描"].tap()
            app.buttons["退出"].tap()
        }
    #endif

    @MainActor
    func testCaptureAndExport() throws {
        #if targetEnvironment(simulator)
            let app = XCUIApplication()
            app.launch()
            continueAfterFailure = false
            func photo(_ name: String) {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = name
                shot.lifetime = .keepAlways
                add(shot)
            }
            func tap(_ name: String) {
                let button = app.buttons[name].firstMatch
                XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing button \(name)")
                button.tap()
            }
            XCTAssertTrue(app.buttons["新建项目"].waitForExistence(timeout: 10))
            photo("Home")
            tap("新建项目")
            XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 4))
            photo("Setup")
            tap("生成模拟采集项目")
            XCTAssertTrue(app.buttons["导出 ZIP 到本机"].waitForExistence(timeout: 10))
            photo("Review")
            tap("查看照片与深度")
            tap("深度")
            XCTAssertTrue(app.staticTexts["越近越亮，纯黑表示没有有效深度。"].waitForExistence(timeout: 5))
            photo("Depth")
            let close = app.navigationBars["第 1 帧"].buttons["完成"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            XCTAssertTrue(close.isHittable)
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5))
            tap("导出 ZIP 到本机")
            XCTAssertTrue(app.buttons["分享 ZIP"].waitForExistence(timeout: 15))
            photo("Exported")
            tap("完成")
            XCTAssertTrue(app.buttons["新建项目"].waitForExistence(timeout: 5))
            app.terminate()
            app.launch()
            XCTAssertTrue(
                app.buttons.containing(NSPredicate(format: "label CONTAINS '模拟数据'")).firstMatch.waitForExistence(
                    timeout: 6))
            photo("Library")
            app.buttons.containing(NSPredicate(format: "label CONTAINS '模拟数据'")).firstMatch.tap()
            tap("查看三维模型")
            tap("复位")
            tap("仅多视角清晰面")
            tap("返回项目")
            photo("Project")
            tap("模拟补扫")
            XCTAssertTrue(app.staticTexts["24 帧 · 640 × 480"].waitForExistence(timeout: 15))
            tap("导出 ZIP 到本机")
            XCTAssertTrue(app.buttons["分享 ZIP"].waitForExistence(timeout: 15))
            tap("查看三维模型")
            tap("返回项目")
        #endif
    }
}
