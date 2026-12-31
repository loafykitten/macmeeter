import XCTest

/// Taps through a made-up mixer on a simulated watch.
final class WatchTests: XCTestCase {
    /// The list once stayed empty the first time, because it was made before the app knew which output it was for.
    @MainActor
    func testSourcesShowTheFirstTime() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "busy"]
        app.launch()
        app.buttons["Sources in Headphones"].tap()
        let music = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Music")).firstMatch
        XCTAssert(music.waitForExistence(timeout: 5))
        music.tap()
        XCTAssert(app.buttons["Stop sending Music to Headphones"].waitForExistence(timeout: 5))
    }
}
