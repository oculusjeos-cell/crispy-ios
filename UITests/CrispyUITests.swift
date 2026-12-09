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

    func testSampleEditAndExport() {
        let app = launch(["-startInScan"])
        let sample = app.buttons["sampleScan"]
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        sample.tap()
        XCTAssertTrue(app.descendants(matching: .any)["dimensions"].waitForExistence(timeout: 20))

        app.buttons["group.style"].tap()
        XCTAssertTrue(app.buttons["tool.paint"].waitForExistence(timeout: 5))
        app.buttons["tool.paint"].tap()
        XCTAssertTrue(app.buttons["paint.Electric blue"].waitForExistence(timeout: 5))
        app.buttons["paint.Electric blue"].tap()
        app.buttons["tool.finish"].tap()
        XCTAssertTrue(app.buttons["finish.gloss"].waitForExistence(timeout: 5))
        app.buttons["finish.gloss"].tap()
        app.buttons["group.shape"].tap()
        XCTAssertTrue(app.buttons["tool.size"].waitForExistence(timeout: 5))
        app.buttons["tool.size"].tap()
        let scale = app.buttons["size.1:64"]
        if !scale.waitForExistence(timeout: 5) { print("HIERARCHY\n" + app.debugDescription) }
        XCTAssertTrue(scale.exists)
        scale.tap()
        app.buttons["tool.size"].tap()

        app.buttons["shareButton"].tap()
        for format in ["glb", "redline", "stl", "usdz"] {
            let row = app.buttons["export.\(format)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(app.buttons["export.ready.\(format)"].waitForExistence(timeout: 30),
                          "\(format) export finished")
        }
        app.buttons["Done"].tap()
        app.buttons["editorBack"].tap()
        XCTAssertTrue(app.buttons["sampleScan"].waitForExistence(timeout: 5))
    }

    private func triangles(_ app: XCUIApplication) -> String {
        app.staticTexts["triangleCount"].label
    }

    func testShapeToolsAndUndo() {
        let app = launch(["-startInScan"])
        let sample = app.buttons["sampleScan"]
        XCTAssertTrue(sample.waitForExistence(timeout: 15))
        sample.tap()
        XCTAssertTrue(app.descendants(matching: .any)["dimensions"].waitForExistence(timeout: 20))
        let undo = app.buttons["undo"]
        XCTAssertTrue(undo.exists)
        XCTAssertFalse(undo.isEnabled)

        // Clean up: more detail, then undo it.
        app.buttons["tool.clean"].tap()
        XCTAssertTrue(app.staticTexts["triangleCount"].waitForExistence(timeout: 5))
        let start = triangles(app)
        app.buttons["clean.detail"].tap()
        let changed = NSPredicate { _, _ in self.triangles(app) != start }
        expectation(for: changed, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        XCTAssertTrue(undo.isEnabled)
        undo.tap()
        let restored = NSPredicate { _, _ in self.triangles(app) == start }
        expectation(for: restored, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        XCTAssertTrue(app.buttons["redo"].isEnabled)

        // Sculpt: a drag across the middle of the model.
        app.buttons["tool.sculpt"].tap()
        XCTAssertTrue(app.buttons["brush.inflate"].waitForExistence(timeout: 5))
        app.buttons["brush.inflate"].tap()
        let viewport = app.descendants(matching: .any)["modelViewport"].firstMatch
        let from = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.36))
        let to = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.58, dy: 0.38))
        from.press(forDuration: 0.05, thenDragTo: to)

        // Select everything and delete it, then bring it back.
        app.buttons["tool.select"].tap()
        XCTAssertTrue(app.buttons["select.all"].waitForExistence(timeout: 5))
        app.buttons["select.all"].tap()
        XCTAssertTrue(app.staticTexts["selectionCount"].label.contains("selected"))
        app.buttons["select.delete"].tap()
        app.buttons["tool.clean"].tap()
        let empty = NSPredicate { _, _ in self.triangles(app).hasPrefix("0 ") }
        expectation(for: empty, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        undo.tap()
        let back = NSPredicate { _, _ in !self.triangles(app).hasPrefix("0 ") }
        expectation(for: back, evaluatedWith: nil)
        waitForExpectations(timeout: 20)

        // Move handles show with the turn controls.
        app.buttons["tool.transform"].tap()
        XCTAssertTrue(app.buttons["turn.pitch"].waitForExistence(timeout: 5))
        app.buttons["turn.pitch"].tap()
        app.buttons["turn.level"].tap()

        app.buttons["editorBack"].tap()
        XCTAssertTrue(app.buttons["sampleScan"].waitForExistence(timeout: 5))
    }
}
