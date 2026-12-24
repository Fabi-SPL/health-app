import XCTest

// Runs the real app against the real door program with a made up database behind it (partner/stand.mjs).
// Every code opens one situation. Pictures go to /tmp/shots.
final class ScreensTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() { continueAfterFailure = true; app = XCUIApplication() }

    private func launch(_ args: [String: String]) {
        app.launchArguments = args.flatMap { ["-" + $0.key, $0.value] }
        app.launch()
    }
    private func shot(_ name: String) {
        let dir = "/tmp/shots/" + (ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "phone").replacingOccurrences(of: " ", with: "-")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    private func signIn(_ code: String, _ more: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line) {
        launch(["fresh": "YES"].merging(more) { $1 })
        let f = codeField(file: file, line: line)
        f.tap(); f.typeText(code)
        // a machine that just started can swallow letters: look at the field before Open, type once more if some are missing
        let want = code.prefix(5) + " " + code.suffix(5), full = NSPredicate(format: "value == %@", String(want))
        if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: full, object: f)], timeout: 20) != .completed {
            let held = f.value as? String ?? ""; print("CODE FIELD held '\(held)' instead of '\(want)'")
            f.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + code)
        }
        f.typeText("\n"); getIn()
    }
    // the way for a link that does not open the app: the field is one tap behind the first screen
    private func codeField(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let b = app.buttons["by-hand"], f = app.textFields["code"]
        XCTAssertTrue(b.waitForExistence(timeout: 45), file: file, line: line); b.tap()
        XCTAssertTrue(f.waitForExistence(timeout: 45), file: file, line: line)
        return f
    }
    private func getIn() {
        // a stalled test machine took a minute here once: wait for whichever page comes, not for one of them
        let ask = app.buttons["not-now"], end = Date().addingTimeInterval(120)
        while Date() < end, !ask.exists, !app.buttons["heart"].exists, !app.buttons["new-code"].exists { Thread.sleep(forTimeInterval: 0.5) }
        if ask.exists { ask.tap() } else if app.textFields["code"].exists { print("STILL AT THE CODE: field '\(app.textFields["code"].value ?? "")', note '\(app.staticTexts["code-note"].label)'") }
    }
    private func reads(_ id: String, _ text: String, _ wait: Double = 45, file: StaticString = #filePath, line: UInt = #line) {
        let e = app.descendants(matching: .any).matching(identifier: id).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(e.waitForExistence(timeout: wait), "\(id) does not say \(text)", file: file, line: line)
    }

    // the buzz line stands for 8 seconds, a stalled machine can look later. "No tap back yet" comes only after a buzz
    private func buzzed(file: StaticString = #filePath, line: UInt = #line) {
        let e = app.descendants(matching: .any).matching(identifier: "felt").matching(NSPredicate(format: "label CONTAINS 'His wrist buzzed' OR label CONTAINS 'No tap back yet'")).firstMatch
        XCTAssertTrue(e.waitForExistence(timeout: 45), "felt does not say that his wrist buzzed", file: file, line: line)
    }

    // a phone whose clock is ten minutes off signs with the wrong time: the door says so and the app gets in all the same
    func testWrongClock() {
        signIn("GOODDAY001", ["wrongclock": "600"])
        XCTAssertTrue(app.buttons["heart"].waitForExistence(timeout: 45))
        reads("line", "Up since"); shot("wrongclock-now")
    }

    // ---------- the sample days, every tab, top and bottom
    func testSampleDays() {
        for d in ["good", "short", "night", "off"] {
            for t in ["now", "sleep", "day"] {
                for s in t == "now" ? ["", "mid", "end"] : ["", "end"] {
                    launch(s.isEmpty ? ["sample": d, "tab": t] : ["sample": d, "tab": t, "scroll": s])
                    XCTAssertTrue(app.buttons["tab-Now"].waitForExistence(timeout: 45))
                    Thread.sleep(forTimeInterval: s.isEmpty ? 0.6 : 1.2)
                    shot("\(d)-\(t)\(s.isEmpty ? "" : "-" + s)")
                    if s.isEmpty { XCTAssertTrue(t == "now" ? app.buttons["heart"].isHittable : app.staticTexts["title-" + t].isHittable, "opens on \(t)") }
                }
            }
        }
        for s in ["", "end"] {
            launch(s.isEmpty ? ["sample": "good", "settings": "YES"] : ["sample": "good", "settings": "YES", "scroll": s])
            XCTAssertTrue(app.buttons["done"].waitForExistence(timeout: 45)); Thread.sleep(forTimeInterval: 1.4); shot("settings\(s)")
        }
    }
    func testSampleTap() {
        launch(["sample": "good"])
        XCTAssertTrue(app.buttons["heart"].waitForExistence(timeout: 45))
        app.buttons["buzz-beat"].tap(); app.buttons["heart"].tap()
        Thread.sleep(forTimeInterval: 0.45); shot("tap-1-out")
        reads("felt", "He tapped back", 45); shot("tap-2-back")
        app.buttons["tab-Sleep"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("tab-tapped")
        XCTAssertTrue(app.staticTexts["Sleep"].firstMatch.isHittable)
        app.swipeRight(); Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(app.buttons["heart"].isHittable, "swiping goes back to Now")
        launch(["sample": "night"]); XCTAssertTrue(app.buttons["heart"].waitForExistence(timeout: 45)); app.buttons["heart"].tap(); reads("felt", "He gets it when he's up"); shot("tap-asleep")
    }

    // ---------- the door
    // her way in: she taps his link and is in, no typing. The same link a second time says so and lets nobody in
    func testLink() {
        launch(["fresh": "YES"]); XCTAssertTrue(app.staticTexts["tap-link"].waitForExistence(timeout: 45)); XCTAssertFalse(app.textFields["code"].exists, "no field to type in"); shot("welcome")
        launch(["fresh": "YES", "link": "fabinow://code/GOODDAY001"]); getIn(); reads("line", "Up since"); shot("link-in")
        launch(["fresh": "YES", "link": "fabinow://code/USEDUP0001"]); reads("code-note", "used up"); shot("link-used")
        XCTAssertFalse(app.buttons["tab-Now"].exists)
    }
    func testWholeWay() {
        signIn("GOODDAY001")
        reads("line", "Up since"); reads("clock", "His time"); reads("ring-Sleep", "7:29", 45); shot("live-now")
        app.buttons["heart"].tap()
        buzzed(); shot("live-buzzed")
        reads("felt", "He tapped back", 70); shot("live-back")
        // the note stands for 4 seconds, a slow simulator can look too late once
        let soon = app.descendants(matching: .any).matching(identifier: "felt").matching(NSPredicate(format: "label CONTAINS 'Give it a moment'")).firstMatch
        for _ in 0..<4 { app.buttons["heart"].tap(); if soon.waitForExistence(timeout: 8) { break } }
        XCTAssertTrue(soon.exists, "a second tap right after is held back")
        app.buttons["settings"].firstMatch.tap()
        XCTAssertTrue(app.switches["ping-rough"].waitForExistence(timeout: 45))
        app.buttons["seg-420"].tap(); app.buttons["seg-0"].tap(); Thread.sleep(forTimeInterval: 1.5); shot("live-settings")
        app.buttons["done"].tap()
        // what she set is on the server: a new start of the app still shows it, without a new link
        app.launchArguments = []; app.launch()
        reads("line", "Up since", 45)
        app.buttons["settings"].firstMatch.tap(); XCTAssertTrue(app.buttons["seg-420"].waitForExistence(timeout: 45)); Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(app.buttons["seg-420"].isSelected, "7 hours is kept"); XCTAssertTrue(app.buttons["seg-0"].isSelected, "when he gets up is kept")
        app.swipeUp(); app.swipeUp(); app.buttons["sign-out"].tap(); shot("sign-out")
        app.sheets.buttons["Sign out"].firstMatch.exists ? app.sheets.buttons["Sign out"].firstMatch.tap() : app.buttons.matching(identifier: "Sign out").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["tap-link"].waitForExistence(timeout: 45), "signed out")
        app.launch(); XCTAssertTrue(app.staticTexts["tap-link"].waitForExistence(timeout: 45), "stays signed out")
    }
    func testWrongCode() {
        launch(["fresh": "YES"]); let f = codeField(); shot("welcome-by-hand")
        f.tap(); f.typeText("abc\n"); reads("code-note", "10 letters")
        f.tap(); f.typeText("defghj2\n"); reads("code-note", "used up"); shot("welcome-wrong")
        XCTAssertFalse(app.buttons["tab-Now"].exists)
    }
    // the server takes her code and says nothing, twice: the wheel has to end in a clear line, and the next try gets in
    func testSignInHangs() {
        launch(["fresh": "YES", "link": "fabinow://code/HANGING001"])
        Thread.sleep(forTimeInterval: 3); shot("welcome-waiting")
        reads("code-note", "No answer right now", 120); shot("welcome-no-answer")
        XCTAssertTrue(app.buttons["open"].isEnabled, "she can try again"); app.buttons["open"].tap(); getIn()
        reads("line", "Up since")
    }
    func testAskPings() {
        launch(["fresh": "YES"]); let f = codeField(); f.tap(); f.typeText("GOODDAY002\n")
        let yes = app.buttons["allow"]
        guard yes.waitForExistence(timeout: 20) else { return }   // already answered on this simulator
        shot("ask-pings"); yes.tap()
        let ok = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if ok.waitForExistence(timeout: 20) { ok.tap() }
        XCTAssertTrue(app.buttons["heart"].waitForExistence(timeout: 45))
    }
    // the first answer never arrives: the app asks again by itself and she is in
    func testLostAnswer() { signIn("LOSTANS001"); reads("line", "Up since"); shot("lost-answer") }
    func testStopped() {
        signIn("STOPPED001"); reads("line", "Up since"); shot("before-stop")
        XCTAssertTrue(app.buttons["new-code"].waitForExistence(timeout: 50)); shot("stopped")
        XCTAssertFalse(app.buttons["heart"].exists)
    }
    func testSignedOutElsewhere() { signIn("SIGNOUT001"); reads("code-note", "signed out", 50); shot("signed-out") }
    func testServerDown() { signIn("DOWN000001"); reads("line", "Up since"); reads("line", "No answer right now", 60); shot("down"); app.buttons["heart"].tap(); reads("felt", "That did not go out"); shot("down-tap") }
    func testNothingYet() { signIn("NONIGHT001"); reads("line", "Awake"); reads("ring-Sleep", "Not in yet"); shot("no-night-now"); app.buttons["tab-Sleep"].tap(); XCTAssertTrue(app.descendants(matching: .any)["no-night"].waitForExistence(timeout: 45)); shot("no-night-sleep"); app.buttons["tab-Day"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("no-night-day") }
    func testEarlyNight() { signIn("NIGHT00001"); reads("line", "Asleep since"); app.buttons["tab-Sleep"].tap(); XCTAssertTrue(app.staticTexts["Stages come later in the night."].waitForExistence(timeout: 45)); shot("early-night") }
    func testBandOff() { signIn("GONE000001"); reads("line", "Last seen"); app.buttons["heart"].tap(); reads("felt", "He gets it when he's back"); shot("gone") }
    // he switched numbers off for her: every place says so, the heart still goes out
    func testAllPrivate() {
        signIn("HIDDEN0001"); reads("line", "Awake"); reads("ring-Sleep", "Private"); reads("ring-Strain", "Private"); reads("felt", "Tap his heart"); shot("private-now")
        app.buttons["heart"].tap(); buzzed()
        app.buttons["tab-Sleep"].tap(); XCTAssertTrue(app.descendants(matching: .any)["empty"].waitForExistence(timeout: 45)); shot("private-sleep"); app.buttons["tab-Day"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("private-day")
    }
    func testSomePrivate() {
        signIn("HIDDEN0002"); reads("ring-Sleep", "7:29", 45); reads("ring-Strain", "Private"); app.swipeUp(); Thread.sleep(forTimeInterval: 0.8); shot("some-now")
        app.buttons["tab-Sleep"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("some-sleep"); app.buttons["tab-Day"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("some-day")
    }
    func testTimesPrivate() {
        signIn("HIDDEN0003"); reads("line", "Asleep"); reads("ring-Sleep", "Asleep now", 45); XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Asleep since'")).firstMatch.exists); shot("times-now")
        app.buttons["tab-Sleep"].tap(); XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "no-night").matching(NSPredicate(format: "label CONTAINS 'Asleep now'")).firstMatch.waitForExistence(timeout: 45)); shot("times-sleep")
        app.buttons["tab-Day"].tap(); Thread.sleep(forTimeInterval: 0.8); shot("times-day")
    }
    func testPulseComingBack() { signIn("COMING0001"); reads("felt", "His pulse is coming back"); shot("coming-back") }
}
