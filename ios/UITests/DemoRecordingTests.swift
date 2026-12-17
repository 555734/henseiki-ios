import XCTest

/// Walks through the real app once on a simulator, for the App Review screen recording.
/// Nothing is staged: the model is downloaded, a voice is registered from an audio file in Files,
/// and speech is generated on the device. Runs only when env DEMO_RECORDING=1 (it downloads about 1.1 GB).
/// The workflow puts "demo-voice.m4a" into Files (On My iPhone) before the test starts.
final class DemoRecordingTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DEMO_RECORDING"] == "1", "only for the review recording")
        continueAfterFailure = true
        addUIInterruptionMonitor(withDescription: "system alerts") { alert in
            for label in ["許可しない", "Don’t Allow", "Don't Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap(); return true
            }
            return false
        }
    }

    private func log(_ message: String) { print("DEMO \(Date()) \(message)") }

    /// A still of the current screen, so a stalled step can be seen without the video.
    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: "/tmp/demo-shots", withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/demo-shots/\(name).png"))
    }

    private func element(_ label: String) -> XCUIElement {
        let button = app.buttons[label]
        if button.exists { return button }
        let text = app.staticTexts[label]
        if text.exists { return text }
        return app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    @discardableResult
    private func waitFor(_ label: String, _ timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element(label).exists { return true }
            sleep(2)
        }
        log("not found: \(label)")
        shot("missing-\(label)")
        return false
    }

    /// Opens the voice screen from the home screen. Run 5 tapped the link once and the screen never changed, so this
    /// records what the test saw (element tree, frame, hittable) and tries again, also by coordinate.
    private func openVoiceScreen() -> Bool {
        guard waitFor("声を登録する", 15) else { return false }
        let link = element("声を登録する")
        log("register link type=\(link.elementType.rawValue) hittable=\(link.isHittable) frame=\(link.frame)")
        try? app.debugDescription.write(toFile: "/tmp/demo-shots/tree-home.txt", atomically: true, encoding: .utf8)
        for attempt in 1...3 {
            log("tap 声を登録する (attempt \(attempt))")
            if attempt == 2 { link.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            else if attempt == 3 { app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "声を登録")).firstMatch.tap() }
            else { link.tap() }
            if waitFor("音声ファイルを選ぶ", 10) { return true }
            try? app.debugDescription.write(toFile: "/tmp/demo-shots/tree-after-\(attempt).txt", atomically: true, encoding: .utf8)
        }
        return false
    }

    private func tap(_ label: String, wait timeout: TimeInterval = 15) {
        guard waitFor(label, timeout) else { return }
        log("tap \(label)")
        element(label).tap()
        sleep(2)
    }

    private func tapContaining(_ text: String, wait timeout: TimeInterval = 15) -> Bool {
        let query = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let match = query.firstMatch
            if match.exists && match.isHittable { log("tap ~\(text)"); match.tap(); sleep(2); return true }
            sleep(1)
        }
        log("not found: ~\(text)")
        return false
    }

    /// Picks a file in the system document picker: Browse, On My iPhone, then the file.
    /// The file picker. Run 6 showed it opens on Recents and that app.buttons did not find its Browse tab, so this
    /// looks for elements by any type, also in the picker's own process, falls back to the tab's position, and keeps
    /// element trees and stills of each step. Returns false when the file was not picked.
    private func pickFile(_ name: String) -> Bool {
        sleep(4)
        shot("picker-open")
        try? app.debugDescription.write(toFile: "/tmp/demo-shots/tree-picker.txt", atomically: true, encoding: .utf8)
        var roots: [XCUIApplication] = [app]
        for id in ["com.apple.DocumentManagerUICore.Service", "com.apple.DocumentsApp"] {
            let other = XCUIApplication(bundleIdentifier: id)
            log("picker candidate \(id) state=\(other.state.rawValue)")
            if other.state != .notRunning && other.state != .unknown {
                roots.append(other)
                try? other.debugDescription.write(toFile: "/tmp/demo-shots/tree-\(id).txt", atomically: true, encoding: .utf8)
            }
        }
        func find(_ text: String) -> XCUIElement? {
            for root in roots {
                let match = root.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
                if match.exists && match.isHittable { return match }
            }
            return nil
        }
        func tapFirst(_ texts: [String], wait: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                for text in texts { if let match = find(text) { log("tap ~\(text)"); match.tap(); sleep(2); return true } }
                sleep(1)
            }
            log("not found: \(texts)")
            return false
        }
        if !tapFirst(["ブラウズ", "Browse"], wait: 4) {
            log("tap Browse by position")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.71, dy: 0.94)).tap()
            sleep(3)
        }
        shot("picker-browse")
        try? app.debugDescription.write(toFile: "/tmp/demo-shots/tree-picker-browse.txt", atomically: true, encoding: .utf8)
        _ = tapFirst(["このiPhone内", "On My iPhone"], wait: 6)
        shot("picker-location")
        // Run 7: a tap on the file's name opened it (its date changed) but the picker stayed. Check that the picker
        // closes; otherwise try the cell, then the icon, and keep a still of each try.
        func pickerOpen() -> Bool { roots.contains { $0.staticTexts["On My iPhone"].exists || $0.staticTexts["このiPhone内"].exists } }
        guard tapFirst([name], wait: 15) else { shot("picker-file"); return false }
        for attempt in 1...3 {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline && pickerOpen() { sleep(1) }
            shot("picker-file-\(attempt)")
            if !pickerOpen() { log("picker closed after try \(attempt)"); return true }
            log("picker still open after try \(attempt)")
            try? app.debugDescription.write(toFile: "/tmp/demo-shots/tree-picker-file-\(attempt).txt", atomically: true, encoding: .utf8)
            let cell = roots.lazy.map { $0.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@ OR label BEGINSWITH %@", name, name)).firstMatch }.first { $0.exists }
            if attempt == 1, let cell { log("tap cell"); cell.tap() }
            else if let cell { log("tap icon"); cell.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap() }
        }
        return false
    }


    func testReviewWalkthrough() {
        app.launch()
        sleep(3)

        // Terms
        tap("規約・ポリシーを読む")
        sleep(4)
        app.swipeUp(); sleep(2)
        tap("閉じる")
        tap("同意して始める")
        app.tap()

        // First-time model download (about 1.1 GB)
        tap("モデルの準備を始める")
        tap("始める")
        log("downloading the model")
        shot("download-start")
        // The runner's network sometimes times out; the app then shows its own retry button.
        var ready = false
        for attempt in 1...4 where !ready {
            let deadline = Date().addingTimeInterval(600)
            while Date() < deadline {
                if app.staticTexts["あなたの声を登録します"].exists { ready = true; break }
                let retry = app.buttons["もう一度試す"]
                if retry.exists && retry.isHittable {
                    log("download error shown, retry \(attempt)")
                    shot("download-error-\(attempt)")
                    retry.tap()
                    break
                }
                sleep(2)
            }
        }
        XCTAssertTrue(ready, "model setup did not finish")
        sleep(3)

        // Register a voice from an audio file
        guard openVoiceScreen() else { XCTFail("the voice screen did not open"); shot("end"); return }
        tap("音声ファイルを選ぶ")
        tap("はい、使います")
        tap("音声ファイルを選ぶ")
        guard pickFile("demo-voice") else { XCTFail("the audio file was not picked"); shot("end"); return }
        XCTAssertTrue(waitFor("この音声で声を登録する", 120), "audio import did not finish")
        sleep(3)
        tap("この音声で声を登録する")
        shot("import-done")
        log("registering the voice")
        XCTAssertTrue(waitFor("登録した声", 420), "voice registration did not finish")
        sleep(4)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(3)

        // Read a text aloud
        let editor = app.textViews["読ませる文章"]
        if editor.waitForExistence(timeout: 20) {
            editor.tap(); sleep(1)
            editor.typeText("こんにちは。これは音声合成の動作確認です。")
            sleep(2)
            app.staticTexts["読ませる文章"].firstMatch.tap()
            sleep(2)
        }
        tap("この声で読み上げる")
        log("generating speech")
        sleep(20); shot("generating")
        XCTAssertTrue(waitFor("できた音声を聞く", 420), "speech generation did not finish")
        sleep(3)
        tap("できた音声を聞く")
        sleep(10)
        if app.buttons["一時停止"].exists { app.buttons["一時停止"].tap(); sleep(2) }
        tap("10秒戻る", wait: 3)
        tap("保存", wait: 5)
        sleep(4)
        for label in ["キャンセル", "Cancel"] where app.buttons[label].exists { app.buttons[label].tap(); sleep(2); break }
        tap("共有", wait: 5)
        sleep(4)
        for label in ["閉じる", "Close"] where app.buttons[label].exists { app.buttons[label].tap(); sleep(2); break }
        if app.otherElements["ActivityListView"].exists { app.swipeDown(); sleep(2) }
        tap("閉じる", wait: 5)

        // Manage voices and settings
        app.swipeUp(); sleep(2)
        tap("声を追加・管理する")
        sleep(4)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(2)
        app.swipeDown(); sleep(1)
        tap("設定")
        sleep(3)
        app.swipeUp(); sleep(3)
        tap("ライセンス・出典", wait: 5)
        sleep(4)
        shot("end")
        log("done")
    }
}
