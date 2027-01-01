import XCTest

/// Mobile performance benchmarks. Run on a simulator in Release:
///
///     TEST_RUNNER_BENCHMARK=1 xcodebuild test -project Mobile/MacMeeter.xcodeproj -scheme MacMeeter \
///         -configuration Release -destination "id=<SIM_UDID>" \
///         -only-testing:MacMeeterUITests/PerformanceTests
final class PerformanceTests: XCTestCase {
    @MainActor private lazy var app = XCUIApplication()

    private static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["BENCHMARK"] != nil
    }

    @MainActor
    override func setUp() async throws {
        try XCTSkipUnless(Self.isEnabled, "Set TEST_RUNNER_BENCHMARK=1 to run performance tests.")
        continueAfterFailure = false
    }

    @MainActor
    private func slider(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND value ENDSWITH 'percent'", name))
            .firstMatch
    }

    private func options(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = iterations
        return options
    }

    /// CPU while 9 sources and 5 outputs animate live meters on screen.
    @MainActor
    func testMetersMovingBusy() {
        app.launchArguments = ["-demo", "busy"]
        app.launch()
        XCTAssert(slider("Music to Headphones").waitForExistence(timeout: 10))
        sleep(1)
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options()) {
            sleep(4)
        }
    }

    /// CPU while 21 sources and 5 outputs animate live meters on screen.
    @MainActor
    func testMetersMovingCrowd() {
        app.launchArguments = ["-demo", "crowd"]
        app.launch()
        XCTAssert(slider("Music to Headphones").waitForExistence(timeout: 10))
        sleep(1)
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options()) {
            sleep(4)
        }
    }

    /// CPU while 21 sources and 5 outputs stand quiet and receive silent 15 Hz meter frames.
    @MainActor
    func testMetersQuietCrowd() {
        app.launchArguments = ["-demo", "crowdQuiet"]
        app.launch()
        XCTAssert(app.buttons["Start mixing"].waitForExistence(timeout: 10))
        sleep(1)
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options()) {
            sleep(4)
        }
    }

    /// Scrolling a 21-source, 5-output mixer down and back up.
    @MainActor
    func testScrollCrowd() {
        app.launchArguments = ["-demo", "crowd"]
        app.launch()
        XCTAssert(slider("Music to Headphones").waitForExistence(timeout: 10))
        let scroll = app.scrollViews.firstMatch
        measure(metrics: [XCTCPUMetric(application: app), XCTClockMetric()], options: options()) {
            scroll.swipeUp(velocity: .fast)
            scroll.swipeUp(velocity: .fast)
            scroll.swipeDown(velocity: .fast)
            scroll.swipeDown(velocity: .fast)
        }
    }

    /// Switching across all five outputs on iPhone with 21 sources.
    @MainActor
    func testSwitchOutputsPhone() {
        app.launchArguments = ["-demo", "crowd"]
        app.launch()
        XCTAssert(slider("Music to Headphones").waitForExistence(timeout: 10))
        let names = ["Desk Speakers", "Living Room TV", "Stream Mic", "Interview Mic", "Headphones"]
        measure(metrics: [XCTCPUMetric(application: app), XCTClockMetric()], options: options()) {
            for name in names {
                let button = app.buttons[name].firstMatch
                if button.exists {
                    button.tap()
                    XCTAssert(app.buttons["\(name) settings"].waitForExistence(timeout: 3))
                }
            }
        }
    }

    /// Dragging a slider back and forth on iPhone with 21 sources.
    @MainActor
    func testSliderDragPhone() {
        app.launchArguments = ["-demo", "crowd"]
        app.launch()
        let music = slider("Music to Headphones")
        XCTAssert(music.waitForExistence(timeout: 10))
        measure(metrics: [XCTCPUMetric(application: app), XCTClockMetric()], options: options()) {
            let left = music.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
            let right = music.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
            left.press(forDuration: 0.05, thenDragTo: right)
            right.press(forDuration: 0.05, thenDragTo: left)
        }
    }

    /// Launching straight into a 21-source, 5-output mixer.
    @MainActor
    func testLaunchCrowd() {
        app.launchArguments = ["-demo", "crowd"]
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(application: app)], options: options()) {
            app.launch()
            XCTAssert(slider("Music to Headphones").waitForExistence(timeout: 10))
            app.terminate()
        }
    }
}
