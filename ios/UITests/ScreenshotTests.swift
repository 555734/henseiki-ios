import XCTest

/// Takes the store screenshots in the simulator. The app fills its screens with sample content (debug builds only,
/// env DEMO_SCENE); nothing is generated. Output directory: env SCREENSHOT_DIR (default /tmp/shots).
final class ScreenshotTests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private func shot(_ name: String) {
        let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"] ?? "/tmp/shots"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    private func launch(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication()
        // the device the screenshots stand for (iPhone 16 Pro Max class: 8 GB, 6 CPU cores)
        app.launchEnvironment = ["DEMO_SCENE": scene, "DEMO_MEMORY": "8000000000", "DEMO_CPUS": "6"]
        app.launch()
        sleep(2)
        return app
    }

    func test1Lyrics() {
        _ = launch("lyrics")
        sleep(1)
        shot("01-lyrics")
    }

    func test2Home() {
        _ = launch("home")
        shot("02-home")
    }

    func test3Player() {
        let app = launch("player")
        let open = app.staticTexts["できた音声を聞く"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        sleep(2)
        if app.buttons["一時停止"].exists { app.buttons["一時停止"].tap(); sleep(1) }
        shot("03-player")
    }

    func test4Voice() {
        let app = launch("home")
        let button = app.buttons["声を追加・管理する"]
        app.swipeUp()
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        sleep(2)
        shot("04-voice")
    }

    func test5Settings() {
        let app = launch("home")
        XCTAssertTrue(app.buttons["設定"].waitForExistence(timeout: 5))
        app.buttons["設定"].tap()
        sleep(2)
        shot("05-settings")
    }

    func test6Terms() {
        let app = XCUIApplication()
        app.launchEnvironment = ["DEMO_SCENE": "terms"]
        app.launch()
        sleep(2)
        shot("06-terms")
    }
}
