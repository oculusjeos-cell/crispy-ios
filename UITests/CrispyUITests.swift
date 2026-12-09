import XCTest

final class CrispyUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"] + arguments
        app.launch()
        return app
    }

    func testCameraScreenAndProControls() {
        let app = launch()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["formatMenu"].exists)
        XCTAssertTrue(app.buttons["flip"].exists)
        let pro = app.buttons["proToggle"]
        if !app.buttons["pro.iso"].exists { pro.tap() }
        XCTAssertTrue(app.buttons["pro.iso"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["pro.tint"].exists)
        app.buttons["pro.shutter"].tap()
        XCTAssertTrue(app.otherElements["ruler"].waitForExistence(timeout: 5) || app.descendants(matching: .any)["ruler"].exists)

        // Smart badge opens the look panel: Natural or Enhanced and strength.
        let smart = app.buttons["smartBadge"]
        XCTAssertTrue(smart.waitForExistence(timeout: 5))
        smart.tap()
        XCTAssertTrue(app.sliders["lookStrength"].waitForExistence(timeout: 5))
        app.buttons["Natural"].tap()
        app.buttons["Enhanced"].tap()
        let dismiss = app.otherElements["PopoverDismissRegion"]
        if dismiss.exists { dismiss.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap() }
        XCTAssertTrue(app.sliders["lookStrength"].waitForNonExistence(timeout: 5))

        // Timer cycles 3 s, 10 s, off.
        let timer = app.buttons["timer"]
        XCTAssertTrue(timer.exists)
        timer.tap(); timer.tap(); timer.tap()

        app.buttons["cameraSettings"].tap()
        XCTAssertTrue(app.switches["Smart scenes"].waitForExistence(timeout: 5))
        let restore = app.buttons["restoreBest"]
        var swipes = 0
        while !(restore.exists && restore.isHittable) && swipes < 8 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(restore.exists, "restore button reachable")
        restore.tap()
        app.buttons["Done"].tap()

        app.buttons["formatMenu"].tap()
        XCTAssertTrue(app.buttons["ProRAW"].waitForExistence(timeout: 5))
        app.buttons["ProRAW"].tap()
        app.buttons["formatMenu"].tap()
        XCTAssertTrue(app.buttons["Crispy RAW"].waitForExistence(timeout: 5))
        app.buttons["Crispy RAW"].tap()

        pro.tap()
        XCTAssertTrue(app.buttons["pro.iso"].waitForNonExistence(timeout: 5))
    }

    func testVideoMode() {
        let app = launch()
        XCTAssertTrue(app.buttons["modeVideo"].waitForExistence(timeout: 15))
        app.buttons["modeVideo"].tap()
        XCTAssertTrue(app.buttons["record"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["videoMenu"].exists)
        app.buttons["videoMenu"].tap()
        XCTAssertTrue(app.buttons["Frame rate"].waitForExistence(timeout: 5) || app.buttons["Resolution"].exists)
        app.tap()
        app.buttons["modePhoto"].tap()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 5))
    }

    func testModeSwitch() {
        let app = launch()
        XCTAssertTrue(app.buttons["modeScan"].waitForExistence(timeout: 15))
        app.buttons["modeScan"].tap()
        XCTAssertTrue(app.buttons["scan.car"].waitForExistence(timeout: 5))
        app.buttons["scan.car"].tap()
        // The simulator has no LiDAR, so it explains instead of starting a scan.
        XCTAssertTrue(app.staticTexts["3D scanning needs an iPhone with LiDAR. Try the sample coupe below."].waitForExistence(timeout: 5))
        app.buttons["modePhoto"].tap()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 5))
    }

    /// Saves a screenshot with the test results, so every screen can be looked at after a run.
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openSample(_ app: XCUIApplication) {
        let sample = app.buttons["sampleScan"]
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        shot(app, "01-scan-home")
        sample.tap()
        XCTAssertTrue(app.descendants(matching: .any)["dimensions"].waitForExistence(timeout: 20))
        sleep(1)
        shot(app, "02-editor")
    }

    func testSampleEditAndExport() {
        let app = launch(["-startInScan"])
        openSample(app)

        app.buttons["tool.paint"].tap()
        XCTAssertTrue(app.buttons["paint.Electric blue"].waitForExistence(timeout: 5))
        app.buttons["paint.Electric blue"].tap()
        XCTAssertTrue(app.buttons["finish.gloss"].waitForExistence(timeout: 5))
        app.buttons["finish.gloss"].tap()
        sleep(1)
        shot(app, "03-paint")
        app.buttons["tool.size"].tap()
        let scale = app.buttons["size.1:64"]
        if !scale.waitForExistence(timeout: 5) { print("HIERARCHY\n" + app.debugDescription) }
        XCTAssertTrue(scale.exists)
        shot(app, "04-size")
        scale.tap()
        app.buttons["size.Real"].tap()
        app.buttons["Turn"].tap()
        XCTAssertTrue(app.buttons["turn.pitch"].waitForExistence(timeout: 5))
        sleep(1)
        shot(app, "05-turn")
        app.buttons["tool.size"].tap()

        app.buttons["tool.decals"].tap()
        XCTAssertTrue(app.textFields["labelText"].waitForExistence(timeout: 5))
        shot(app, "06-decals")
        app.buttons["tool.decals"].tap()

        app.buttons["editorMenu"].tap()
        XCTAssertTrue(app.buttons["View in AR"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Rename"].exists)
        shot(app, "07-editor-menu")
        app.buttons["Rename"].tap()
        app.buttons["Cancel"].tap()

        app.buttons["shareButton"].tap()
        // STL and Redline exports are covered by unit tests; two formats keep this test fast on slower Macs.
        for format in ["glb", "usdz"] {
            let row = app.buttons["export.\(format)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(app.buttons["export.ready.\(format)"].waitForExistence(timeout: 60),
                          "\(format) export finished")
        }
        shot(app, "08-share")
        app.buttons["Done"].tap()
        app.buttons["editorBack"].tap()
        XCTAssertTrue(app.buttons["sampleScan"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["scanMenu"].firstMatch.exists, "every card has a visible menu")
    }

    private func triangles(_ app: XCUIApplication) -> String {
        let label = app.staticTexts["triangleCount"]
        return label.exists ? label.label : ""
    }

    private func waitFor(_ app: XCUIApplication, _ condition: () -> Bool, _ message: String) {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        shot(app, "FAIL-" + message)
        print("HIERARCHY for \(message)\n" + app.debugDescription)
        XCTFail(message)
    }

    func testShapeToolsAndUndo() {
        let app = launch(["-startInScan"])
        openSample(app)
        let undo = app.buttons["undo"]
        XCTAssertTrue(undo.exists)
        XCTAssertFalse(undo.isEnabled)

        // Quick fixes: more detail, then undo it.
        app.buttons["tool.fix"].tap()
        XCTAssertTrue(app.staticTexts["triangleCount"].waitForExistence(timeout: 5))
        sleep(1)
        shot(app, "10-fix")
        let start = triangles(app)
        app.buttons["clean.detail"].tap()
        waitFor(app, { let t = self.triangles(app); return !t.isEmpty && t != start }, "more detail adds triangles")
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        waitFor(app, { self.triangles(app) == start }, "undo brings the count back")
        XCTAssertTrue(app.buttons["redo"].isEnabled)

        // Sculpt: a drag across the middle of the model.
        app.buttons["tool.sculpt"].tap()
        XCTAssertTrue(app.buttons["brush.inflate"].waitForExistence(timeout: 5))
        app.buttons["brush.inflate"].tap()
        shot(app, "11-sculpt")
        let viewport = app.descendants(matching: .any)["modelViewport"].firstMatch
        let from = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.36))
        let to = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.38))
        from.press(forDuration: 0.05, thenDragTo: to)

        // Pick everything and delete it, then bring it back.
        app.buttons["tool.fix"].tap()
        XCTAssertTrue(app.buttons["Pick parts"].waitForExistence(timeout: 5))
        app.buttons["Pick parts"].tap()
        XCTAssertTrue(app.buttons["select.menu"].waitForExistence(timeout: 5))
        app.buttons["select.menu"].tap()
        XCTAssertTrue(app.buttons["Select all"].waitForExistence(timeout: 5))
        app.buttons["Select all"].tap()
        waitFor(app, { app.staticTexts["selectionCount"].exists && app.staticTexts["selectionCount"].label.contains("picked") }, "everything picked")
        sleep(1)
        shot(app, "12-pick-parts")
        app.buttons["select.delete"].tap()
        app.buttons["Quick fixes"].tap()
        waitFor(app, { self.triangles(app).hasPrefix("0 ") }, "all deleted")
        undo.tap()
        waitFor(app, { !self.triangles(app).isEmpty && !self.triangles(app).hasPrefix("0 ") }, "undo restores the model")

        // Add a shape, then copy it.
        app.buttons["tool.add"].tap()
        XCTAssertTrue(app.buttons["add.cube"].waitForExistence(timeout: 5))
        app.buttons["add.cube"].tap()
        XCTAssertTrue(app.buttons["add.copy"].waitForExistence(timeout: 20))
        sleep(1)
        shot(app, "13-add-shape")
        app.buttons["add.copy"].tap()
        app.buttons["tool.cut"].tap()
        XCTAssertTrue(app.buttons["cut.flat"].waitForExistence(timeout: 5))
        shot(app, "14-cut")
        app.buttons["cut.flat"].tap()

        app.buttons["editorBack"].tap()
        XCTAssertTrue(app.buttons["sampleScan"].waitForExistence(timeout: 5))
    }

    func testScreensForReview() {
        let app = launch()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 15))
        sleep(1)
        shot(app, "20-camera")
        app.buttons["cameraSettings"].tap()
        XCTAssertTrue(app.switches["Keep a RAW copy"].waitForExistence(timeout: 5))
        shot(app, "21-camera-settings")
        app.buttons["Done"].tap()
        if app.buttons["modeVideo"].exists {
            app.buttons["modeVideo"].tap()
            sleep(1)
            shot(app, "22-video")
        }
        app.buttons["modeScan"].tap()
        XCTAssertTrue(app.buttons["scan.car"].waitForExistence(timeout: 5))
        sleep(1)
        shot(app, "23-scan-home")
    }
}
