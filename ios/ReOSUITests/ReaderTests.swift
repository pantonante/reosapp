import XCTest

/// Needs test/fake_s3.py running. One class per area, so they can run side by side.
class ReaderTestCase: XCTestCase {
    let app = XCUIApplication()

    override func setUp() { continueAfterFailure = false }

    /// Starts clean; connected to the sample library unless `connected` is false.
    func start(connected: Bool = true) {
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchEnvironment = ["REOS_TEST_RESET": "1"]
        if connected { app.launchEnvironment["REOS_TEST_ENDPOINT"] = "http://127.0.0.1:9099" }
        app.launch()
    }

    /// Quits and opens again, keeping everything on the iPad.
    func relaunch(offline: Bool = false) {
        app.terminate()
        app.launchEnvironment = offline ? ["REOS_TEST_ENDPOINT": "http://127.0.0.1:1"] : [:]
        app.launch()
    }

    func openPaper(_ title: String) {
        tap("Library")
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS '·'", title)).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15), "No card \(title)")
        card.tap()
    }

    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    func tap(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let b = app.buttons[label].firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 10), "No button \(label)", file: file, line: line)
        b.tap()
    }

    func see(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let found = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(found.waitForExistence(timeout: 15), "Not on screen: \(text)", file: file, line: line)
    }

    func fill(_ field: XCUIElement, _ text: String) { field.tap(); field.typeText(text) }

    /// How blurred red ink is: half-faded edge pixels for each solid one.
    func inkBlur() -> Double {
        let image = XCUIScreen.main.screenshot().image.cgImage!
        let (w, h) = (image.width, image.height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var solid = 0, faded = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let (r, g, b) = (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
            guard r > 200, abs(g - b) < 30, r - g > 25 else { continue }
            if g < 70 { solid += 1 } else { faded += 1 }
        }
        return Double(faded) / Double(max(1, solid))
    }

    /// Pixels on screen that look like red pen ink.
    func redPixels() -> Int {
        let image = XCUIScreen.main.screenshot().image.cgImage!
        let (w, h) = (image.width / 2, image.height / 2)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return stride(from: 0, to: data.count, by: 4).filter { data[$0] > 180 && data[$0 + 1] < 90 && data[$0 + 2] < 90 }.count
    }

    /// A line to the right, or a short one down through its middle.
    func stroke(_ y: CGFloat, across: Bool = false) {
        let canvas = app.windows.firstMatch
        if across {
            canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: y - 0.02))
                .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: y + 0.065)))
            return
        }
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y))
            .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y + 0.05)))
    }
}

final class ConnectTests: ReaderTestCase {
    func testConnectAndBrowse() {
        start(connected: false)
        // A wrong key is explained; the right one opens the library.
        fill(app.textFields["Endpoint"], "http://127.0.0.1:9099")
        fill(app.textFields["Bucket"], "reos")
        fill(app.textFields["Key ID"], "test-key")
        fill(app.secureTextFields["Application key"], "wrong\n")
        tap("Open library")
        see("The application key doesn't match the key ID.")
        shot("01-connect")
        fill(app.secureTextFields["Application key"], "test-secret\n")
        tap("Open library")
        see("LoRA: Low-Rank Adaptation")
        // iOS may offer to save the key as a password, over the app.
        let notNow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Not Now"]
        let inApp = app.buttons["Not Now"]
        for _ in 0..<8 where !notNow.exists && !inApp.exists { usleep(500_000) }
        if inApp.exists { inApp.tap() } else if notNow.exists { notNow.tap() }
        shot("02-inbox")
        tap("Queue"); see("2d overdue"); shot("03-queue")
        tap("Threads"); see("Action representations"); shot("04-threads")
        tap("Search")
        fill(app.textFields["Search papers…"], "diffusion chi\n")
        see("Zhenjia Xu")
    }
}

final class MarkdownTests: ReaderTestCase {
    func testNotesAndSummary() {
        start()
        tap("Threads")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Which design choices'")).firstMatch.tap()
        see("π₀: A Vision-Language-Action Flow Model"); shot("05-thread")
        tap("Notes"); see("flow matching"); shot("06-thread-notes")
        app.webViews.links["OpenVLA"].firstMatch.tap()
        see("Moo Jin Kim, Karl Pertsch")

        openPaper("Attention Is All You Need")
        tap("Summary"); see("Builds a translation model"); see("The model, with")
        sleep(1)
        shot("07-summary")
        app.webViews.firstMatch.swipeUp(); sleep(1); shot("07b-summary")
        XCTAssertFalse(app.webViews.staticTexts["SCRIPT RAN"].exists || app.webViews.staticTexts["HANDLER RAN"].exists)
    }
}

final class PenTests: ReaderTestCase {
    /// Strokes stay with their page and survive inverting, zooming and a relaunch.
    func testPen() {
        start()
        openPaper("Attention Is All You Need")
        XCTAssertTrue(app.staticTexts["1 / 4"].waitForExistence(timeout: 15))
        sleep(1); shot("08-pdf")
        tap("Pen"); tap("Red"); tap("Thick")
        let before = redPixels()
        stroke(0.45); stroke(0.55)
        sleep(1)
        shot("09-pen")
        XCTAssertGreaterThan(redPixels(), before + 200, "The pen drew nothing")
        tap("Pen")
        let drawn = redPixels()
        tap("Invert page colors"); sleep(2); shot("10-inverted")
        XCTAssertGreaterThan(redPixels(), drawn / 2, "Ink lost when inverting")
        tap("Invert page colors")
        tap("Next page")
        XCTAssertTrue(app.staticTexts["2 / 4"].waitForExistence(timeout: 5))
        sleep(1); shot("11-page2")

        relaunch()
        XCTAssertTrue(app.staticTexts["2 / 4"].waitForExistence(timeout: 15), "Didn't reopen where reading stopped")
        tap("Previous page"); sleep(2); shot("12-relaunched")
        XCTAssertGreaterThan(redPixels(), drawn / 2, "Ink lost after relaunch")
        tap("Full screen"); sleep(1); shot("13-fullscreen"); tap("Full screen"); sleep(1)

        // The eraser takes away the stroke it crosses, for good, and leaves the other.
        let both = redPixels()
        tap("Eraser"); sleep(1)
        stroke(0.45, across: true); sleep(1)
        shot("19-erased")
        tap("Eraser"); sleep(1)
        let one = redPixels()
        XCTAssertLessThan(one, both * 7 / 10, "Nothing was erased")
        XCTAssertGreaterThan(one, both * 3 / 10, "Too much was erased")
        relaunch()
        XCTAssertTrue(app.staticTexts["1 / 4"].waitForExistence(timeout: 15)); sleep(2)
        XCTAssertLessThan(abs(redPixels() - one), one / 5 + 20, "Erased ink came back, or more went")
    }
}

final class OfflineTests: ReaderTestCase {
    func testSettingsPortraitAndOffline() {
        start()
        tap("Settings"); tap("Whole library"); see("All downloaded")
        tap("Light"); sleep(1); shot("14-settings")
        XCUIDevice.shared.orientation = .portrait
        sleep(1)
        openPaper("Attention Is All You Need"); shot("15-portrait")
        tap("Paper details"); see("Re-read section 3.2."); sleep(1); shot("16-portrait-details")

        relaunch(offline: true)
        openPaper("Diffusion Policy")
        XCTAssertTrue(app.staticTexts["1 / 2"].waitForExistence(timeout: 15), "PDF not available offline")
        tap("Settings"); see("Couldn't sync"); shot("17-offline")
    }
}

final class RefreshTests: ReaderTestCase {
    /// Pulling down brings in a paper added on the Mac since the last sync.
    func testPullToRefresh() throws {
        start()
        tap("Threads")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Which design choices'")).firstMatch.tap()
        see("OpenVLA: An Open-Source")
        _ = try Data(contentsOf: URL(string: "http://127.0.0.1:9099/_test/add-paper")!)
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.45))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.95)))
        see("Added on the Mac just now")
        shot("18-refreshed")
    }
}

final class ZoomTests: ReaderTestCase {
    /// Ink is redrawn for the zoom level, not stretched, and stays in place.
    func testInkStaysSharp() {
        start()
        openPaper("Attention Is All You Need")
        XCTAssertTrue(app.staticTexts["1 / 4"].waitForExistence(timeout: 15))
        tap("Pen"); tap("Red"); tap("Thick")
        stroke(0.45); stroke(0.55)
        tap("Pen"); sleep(1)
        shot("20-ink-fit")
        for _ in 0..<6 { tap("Zoom in") }
        sleep(2)
        let zoomed = inkBlur()
        shot("21-ink-zoomed")

        // Writing while zoomed lands under the pen and scales like the page.
        tap("Pen"); tap("Blue"); stroke(0.6); tap("Pen"); sleep(1)
        shot("22-ink-written-zoomed")
        for _ in 0..<6 { tap("Zoom out") }
        sleep(2)
        shot("23-ink-back")
        // Normal smoothing is about 0.15 here; stretched ink was 0.75.
        XCTAssertLessThan(zoomed, 0.25, "Ink is blurred when zoomed")

        // As far in as it goes, then on to the next pages.
        for _ in 0..<10 { tap("Zoom in") }
        sleep(2)
        shot("24-ink-max")
        tap("Next page"); sleep(1); tap("Next page"); sleep(1)
        XCTAssertTrue(app.staticTexts["3 / 4"].waitForExistence(timeout: 5))
    }
}
