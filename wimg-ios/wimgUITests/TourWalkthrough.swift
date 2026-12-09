import XCTest

/// Walks the "Zeig's mir" tour on iOS like a user (simulator, its own database
/// file, English) and saves a screenshot per step to $TOUR_SHOTS (if set).
/// Also checks that a tap outside the marked spot does nothing.
final class TourWalkthrough: XCTestCase {
    func testUncategorizedTour() throws {
        let app = XCUIApplication()
        app.launchEnvironment["WIMG_DB_FILE"] = "tour-walkthrough.db"
        // The hint shows once per tour: forget earlier answers for this launch.
        app.launchArguments += ["-wimg_locale", "en", "-wimg_locale_choice", "en", "-wimg_lock_enabled", "NO",
                                "-wimg_tours_offered", "()"]
        app.launch()
        let shots = ProcessInfo.processInfo.environment["TOUR_SHOTS"]
        var n = 0
        func shot(_ name: String) {
            n += 1
            guard let dir = shots else { return }
            try? XCUIScreen.main.screenshot().pngRepresentation
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d-%@.png", n, name)))
        }
        func el(_ label: String) -> XCUIElement {
            let exact = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
            if exact.waitForExistence(timeout: 2) { return exact }
            return app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] %@", label)).firstMatch
        }
        func tap(_ label: String, timeout: TimeInterval = 8) {
            let e = el(label)
            XCTAssertTrue(e.waitForExistence(timeout: timeout), "missing: \(label)")
            e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        func pause(_ s: TimeInterval = 1.5) { Thread.sleep(forTimeInterval: s) }
        /// A button in the app (not the tip's text, which can carry the same words).
        func press(_ prefix: String) {
            let b = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix)).firstMatch
            XCTAssertTrue(b.waitForExistence(timeout: 8), "no button: \(prefix)")
            b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }

        pause(2)
        // The welcome screens, unless an earlier run already went through them.
        if el("Let’s go").waitForExistence(timeout: 4) {
            tap("Let’s go"); pause()
            tap("Start empty"); pause(1.2)
            tap("Next"); pause(2)
        }

        // The one-time hint in the bar starts the tour (also in Mehr › Einstellungen).
        XCTAssertTrue(el("New: Show me").waitForExistence(timeout: 8), "no tour hint in the bar")
        shot("hint")
        let start = app.buttons["Show me"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        start.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(4)
        shot("step1")
        XCTAssertTrue(el("1 / 4").exists, "tour did not start")

        // Outside the marked spot: nothing happens.
        if el("Housing").exists { el("Housing").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); pause() }
        XCTAssertTrue(el("1 / 4").exists, "a tap outside the marked spot left step 1")

        press("Uncategorised"); pause(2.5)
        shot("step2")
        XCTAssertTrue(el("2 / 4").exists, "step 2 missing")
        press("KIOSK AM BAHNHOF"); pause(2.5)
        shot("step3")
        XCTAssertTrue(el("3 / 4").exists, "step 3 missing")
        press("Dining"); pause(2.5)
        if app.buttons["Apply"].exists { press("Apply"); pause(2.5) }
        shot("step4")
        XCTAssertTrue(el("4 / 4").exists, "step 4 missing")
        press("Undo"); pause(2.5)
        shot("end")
        XCTAssertTrue(el("Find it at").exists, "end card missing")
        press("Done"); pause(3)
        shot("back-in-app")
        // Back on the real (empty) database.
        XCTAssertFalse(el("KIOSK AM BAHNHOF").exists, "practice data still showing")
    }
}
