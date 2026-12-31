import XCTest

/// The phone's mixer as a person uses it, on a made-up mix.
final class MixerTests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()

    @MainActor
    override func setUp() async throws {
        continueAfterFailure = false
        app.launchArguments = ["-demo", "yes"]
    }

    @MainActor
    private func slider(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value ENDSWITH 'percent'", name))
            .firstMatch
    }

    @MainActor
    private func level(_ name: String) -> Int {
        Int((slider(name).value as? String)?.split(separator: " ").first ?? "") ?? -1
    }

    /// Touching a slider anywhere must not change it. Dragging moves it by as much as the finger moves.
    @MainActor
    func testSliderMovesWithTheFingerAndNeverJumps() {
        app.launch()
        let music = slider("Music to Headphones")
        XCTAssert(music.waitForExistence(timeout: 10))
        XCTAssertEqual(level("Music to Headphones"), 65)
        music.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        XCTAssertEqual(level("Music to Headphones"), 65)

        // From far left of the knob, a fifth of the way to the left.
        let start = music.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: music.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)))
        let after = level("Music to Headphones")
        XCTAssert((38 ... 52).contains(after), "\(after)")
        XCTAssertEqual(level("Voice Chat to Headphones"), 90)
    }

    @MainActor
    func testScrollingOverSlidersLeavesThemAlone() {
        app.launchArguments = ["-demo", "busy"]
        app.launch()
        let music = slider("Music to Headphones")
        XCTAssert(music.waitForExistence(timeout: 10))
        slider("Browser to Headphones").swipeUp()
        app.swipeDown()
        XCTAssertEqual(level("Music to Headphones"), 65)
        XCTAssertEqual(level("Browser to Headphones"), 40)
    }

    @MainActor
    func testMutingAndSwitchingASendAreSeparate() {
        app.launch()
        XCTAssert(app.buttons["Mute Music in this mix"].waitForExistence(timeout: 10))
        app.buttons["Mute Music in this mix"].tap()
        XCTAssert(app.buttons["Unmute Music in this mix"].waitForExistence(timeout: 2))
        XCTAssert(app.buttons["Stop sending Music to Headphones"].exists)
        app.buttons["Stop sending Music to Headphones"].tap()
        XCTAssert(app.buttons["Send Music to Headphones"].waitForExistence(timeout: 2))
        app.buttons["Send Music to Headphones"].tap()
        XCTAssertEqual(level("Music to Headphones"), 65)
    }

    /// Columns that don't fit have to be reachable, also where the headings make way for rows.
    @MainActor
    func testEveryOutputCanBeReachedSideways() {
        app.launchArguments = ["-demo", "busy"]
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        XCTAssert(app.buttons["Headphones settings"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Interview Mic settings"].exists)
        app.buttons["Next output"].firstMatch.tap()
        XCTAssert(app.buttons["Living Room TV settings"].waitForExistence(timeout: 2))
        app.buttons["Virtual output 1 of 2"].tap()
        app.buttons["Interview Mic"].tap()
        XCTAssert(app.buttons["Interview Mic settings"].waitForExistence(timeout: 2))
    }

    /// Hearing a microphone through headphones or speakers can feed back.
    @MainActor
    func testMonitoringAnInputAsksFirst() {
        app.launch()
        let send = app.buttons["Send Microphone to Headphones"]
        XCTAssert(send.waitForExistence(timeout: 10))
        send.tap()
        XCTAssert(app.buttons["Enable monitoring"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["Stop sending Microphone to Headphones"].exists)
        app.buttons["Enable monitoring"].tap()
        XCTAssert(app.buttons["Stop sending Microphone to Headphones"].waitForExistence(timeout: 2))
    }

    @MainActor
    func testStoppingAsksAndIsPlain() {
        app.launch()
        XCTAssert(app.buttons["Stop mixing"].waitForExistence(timeout: 10))
        app.buttons["Stop mixing"].tap()
        let confirm = app.sheets.buttons["Stop mixing"]
        XCTAssert(confirm.waitForExistence(timeout: 2))
        confirm.tap()
        XCTAssert(app.staticTexts["Added apps play at their own volume."].waitForExistence(timeout: 2))
        // Until the question has gone, a tap only closes it.
        XCTAssert(confirm.waitForNonExistence(timeout: 3))
        app.buttons.matching(identifier: "Start mixing").firstMatch.tap()
        XCTAssert(app.buttons["Stop mixing"].waitForExistence(timeout: 2))
    }

    /// Needs a made-up mixer to talk to: `REMOTE_HOST=600 swift test --filter hostsAMixer`. It keeps its own pairings
    /// and touches nothing else, so it can't reach a real one.
    @MainActor
    func testPairsWithAMacAndControlsIt() throws {
        app.launchArguments = ["-pairings", "tests"]
        app.launch()
        let host = app.buttons["MacMeeter test"].firstMatch
        if !app.buttons["Stop mixing"].waitForExistence(timeout: 3) {
            // One it knew before may be gone.
            let another = app.buttons["Choose another Mac"]
            if another.waitForExistence(timeout: 6) { another.tap() }
            guard host.waitForExistence(timeout: 5) else { throw XCTSkip("No mixer is offered for tests.") }
            host.tap()
        }
        XCTAssert(app.buttons["Stop mixing"].waitForExistence(timeout: 15))
        let music = slider("Music to Headphones")
        XCTAssert(music.waitForExistence(timeout: 5))
        let before = level("Music to Headphones")
        let left = music.coordinate(withNormalizedOffset: CGVector(dx: before > 50 ? 0.6 : 0.3, dy: 0.5))
        left.press(
            forDuration: 0.05,
            thenDragTo: music.coordinate(withNormalizedOffset: CGVector(dx: before > 50 ? 0.3 : 0.6, dy: 0.5))
        )
        XCTAssertNotEqual(level("Music to Headphones"), before)
        // Once the Mac has answered, it still says the same.
        let dragged = level("Music to Headphones")
        sleep(1)
        XCTAssertEqual(level("Music to Headphones"), dragged)
        app.buttons["Mute Music in this mix"].tap()
        XCTAssert(app.buttons["Unmute Music in this mix"].waitForExistence(timeout: 2))
        app.buttons["Unmute Music in this mix"].tap()
        // The host keeps moving this one, and the slider follows.
        var seen: Set<Int> = []
        for _ in 0 ..< 12 where seen.count < 2 {
            seen.insert(level("Voice Chat to Headphones"))
            usleep(400_000)
        }
        XCTAssertEqual(seen, [20, 80])
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
