#if targetEnvironment(simulator) && CAFFEINATE_ICON_PREVIEW
import XCTest

/// Run only on a disposable simulator. The icon appearance setting belongs to
/// the entire Home Screen, independently of the app's own interface style.
@MainActor
final class HomePreview: XCTestCase {
    private let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    func testIcons() throws {
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(name.hasPrefix("Caffeinate-Appearance-"), "Requires an isolated icon preview iPhone")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CAFFEINATE_UI_TEST_LOOPBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Caffeinate"].waitForExistence(timeout: 10))
        XCUIDevice.shared.press(.home)
        let icon = home.icons["Caffeinate"].firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 6))

        // Leave room above the search field and below the rows of built-in apps.
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.54, dy: 0.70)).press(forDuration: 1.5)
        button(["Edit", "编辑", "編輯"]).tap()
        button(["Customize", "自定义", "自定", "自訂"]).tap()
        let styles = [
            ("Default", ["Default", "默认", "預設"]),
            ("Dark", ["Dark", "深色"]),
            ("Clear", ["Clear", "透明"]),
            ("Tinted", ["Tinted", "色调", "色調", "着色", "著色"])
        ]
        for (key, labels) in styles {
            let style = button(labels)
            style.tap()
            XCTAssertTrue(style.wait(for: \.isSelected, toEqual: true, timeout: 5))
            if key == "Tinted" {
                moveSlider(["渐变滑块", "漸層滑桿", "Gradient Slider", "Hue Slider"], from: 0.05, to: 0.60)
                moveSlider(["亮度滑块", "亮度滑桿", "Brightness Slider", "Intensity Slider"], from: 0.95, to: 0.32)
            }
            // SpringBoard updates the icon asynchronously after selecting the control.
            Thread.sleep(forTimeInterval: 1.5)
            save(XCUIScreen.main.screenshot(), as: "Screen-" + key)
            save(icon.screenshot(), as: "Icon-" + key)
        }
    }

    private func button(_ labels: [String]) -> XCUIElement {
        let item = home.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Missing Home Screen control " + labels[0])
        return item
    }

    private func moveSlider(_ labels: [String], from: CGFloat, to: CGFloat) {
        let slider = home.otherElements.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "Missing Home Screen control " + labels[0])
        let before = slider.value as? String
        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5))
        let end = slider.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5))
        start.press(forDuration: 0.2, thenDragTo: end)
        XCTAssertNotEqual(before, slider.value as? String)
    }

    private func save(_ shot: XCUIScreenshot, as name: String) {
        let file = XCTAttachment(screenshot: shot)
        file.name = "Home-" + name
        file.lifetime = .keepAlways
        add(file)
    }
}
#endif
