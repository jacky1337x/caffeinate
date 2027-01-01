#if targetEnvironment(simulator)
import XCTest
import UniformTypeIdentifiers

/// Run on a disposable simulator. No test code or credentials enter the app bundle.
@MainActor
final class CaffeinateiOSUITests: XCTestCase {
    private func launch(language: String = "en", discoverPaired: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CAFFEINATE_UI_TEST_LOOPBACK"] = "1"
        if discoverPaired { app.launchEnvironment["CAFFEINATE_UI_TEST_DISCOVER_PAIRED"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "en" ? "en_US" : language]
        app.launch()
        XCTAssertTrue(app.navigationBars["Caffeinate"].waitForExistence(timeout: 15))
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Caffeinate-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openManualPairing(_ app: XCUIApplication, scan: String = "Scan Code", paste: String = "Paste Code") {
        app.navigationBars.buttons[scan].tap()
        let manual = app.segmentedControls.buttons[paste]
        XCTAssertTrue(manual.waitForExistence(timeout: 6))
        manual.tap()
        XCTAssertTrue(app.buttons["pairing.submit"].waitForExistence(timeout: 5))
    }

    private func fillCode(_ text: String, in app: XCUIApplication) {
        let field = app.descendants(matching: .any)["pairing.code"].firstMatch
        field.tap()
        field.typeText(text)
        // On an SE the expanded code and keyboard can move the submit
        // row outside the Form's materialized cells. Scroll the form first.
        let submit = app.buttons["pairing.submit"]
        if !submit.exists {
            // Drag the margin above the keyboard. A centered swipe on the
            // multi-line editor only scrolls the text inside the field.
            let form = app.collectionViews.containing(.any, identifier: "pairing.code").firstMatch
            let margin = form.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0))
            let start = margin.withOffset(CGVector(dx: 0, dy: 100))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.04))
            for _ in 0..<2 where !submit.exists || !submit.isHittable {
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
            }
            XCTAssertTrue(submit.waitForExistence(timeout: 5))
        }
    }

    func testLocalizedPairingAndDismissal() {
        for (language, scan, paste, close, submit) in [
            ("zh-Hans", "扫码配对", "手动粘贴", "关闭", "开始 E2EE 配对"),
            ("zh-Hant", "掃描配對", "手動貼上", "關閉", "開始加密配對")
        ] {
            let app = launch(language: language)
            XCTAssertTrue(app.navigationBars.buttons[scan].waitForExistence(timeout: 5))
            capture(app, "Discovery-" + language)
            openManualPairing(app, scan: scan, paste: paste)
            XCTAssertEqual(app.buttons["pairing.submit"].label, submit)
            XCTAssertFalse(app.buttons["pairing.submit"].isEnabled)
            capture(app, "Pairing-" + language)
            app.navigationBars.buttons[close].tap()
            XCTAssertTrue(app.navigationBars["Caffeinate"].waitForExistence(timeout: 5))
            app.buttons["diagnostics.open"].tap()
            XCTAssertTrue(app.buttons["diagnostics.share"].waitForExistence(timeout: 5))
            capture(app, "Diagnostics-" + language)
            app.terminate()
        }
    }

    func testManualPairingValidation() {
        let app = launch()
        app.navigationBars.buttons["Scan Code"].tap()
        let advice = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Paste Code")).firstMatch
        XCTAssertTrue(advice.waitForExistence(timeout: 5))
        capture(app, "NoCamera-en")
        app.segmentedControls.buttons["Paste Code"].tap()
        let submit = app.buttons["pairing.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5))
        XCTAssertFalse(submit.isEnabled)
        fillCode("!", in: app)
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        XCTAssertTrue(app.staticTexts["Invalid QR code or pairing code."].waitForExistence(timeout: 5))
        let port = app.textFields["Port (optional)"]
        port.tap()
        port.typeText("70000")
        submit.tap()
        let reason = "Enter a host name or IP address and a port from 1 to 65535."
        XCTAssertTrue(app.staticTexts[reason].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["mac.lock"].exists)
        app.navigationBars.buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["Caffeinate"].waitForExistence(timeout: 5))
    }

    func testDiagnosticExportAfterRelaunch() throws {
        // Only save a file to the local Files container on a temporary simulator.
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        try XCTSkipUnless(device.hasPrefix("Caffeinate-"), "Run make test-ios to use a disposable simulator")
        let app = launch()
        openManualPairing(app)
        fillCode("DoNotLog!", in: app)
        app.buttons["pairing.submit"].tap()
        XCTAssertTrue(app.staticTexts["Invalid QR code or pairing code."].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        let logs = app.buttons["diagnostics.open"]
        XCTAssertTrue(logs.waitForExistence(timeout: 10))
        logs.tap()
        let save = app.buttons["diagnostics.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["diagnostics.share"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["diagnostics.event.pairing.failed"].firstMatch.exists)
        capture(app, "Diagnostics-en")
        app.buttons["diagnostics.preview"].tap()
        XCTAssertTrue(app.navigationBars["Preview JSON"].waitForExistence(timeout: 5))
        let contents = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "schemaVersion")).firstMatch
        XCTAssertTrue(contents.waitForExistence(timeout: 5))
        let data = Data(contents.label.utf8)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let events = try XCTUnwrap(report["entries"] as? [[String: Any]])
        XCTAssertTrue(events.contains { $0["reason"] as? String == "invalidCode" })
        XCTAssertGreaterThanOrEqual(events.filter { $0["event"] as? String == "launch" }.count, 2)
        XCTAssertFalse(contents.label.contains("DoNotLog"))
        let preview = XCTAttachment(data: data, uniformTypeIdentifier: UTType.json.identifier)
        preview.name = "Caffeinate-ExpectedExport.json"
        preview.lifetime = .keepAlways
        add(preview)
        app.navigationBars["Preview JSON"].buttons.firstMatch.tap()
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let confirm = app.buttons["DOCPicker.actionButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        capture(app, "FilePicker-en")
        confirm.tap()
        XCTAssertTrue(app.alerts["Log saved"].waitForExistence(timeout: 10))
        app.alerts.buttons["OK"].tap()
        app.buttons["diagnostics.share"].tap()
        let share = app.otherElements["ActivityListView"]
        XCTAssertTrue(share.waitForExistence(timeout: 6))
        let item = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                           "Caffeinate-Diagnostics-", ".json")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 4))
        capture(app, "Share-en")
        // Close the test app without choosing a recipient or touching the clipboard.
        app.terminate()
        app.launch()
        XCTAssertTrue(logs.waitForExistence(timeout: 10))
        logs.tap()
        XCTAssertTrue(app.buttons["diagnostics.clear"].waitForExistence(timeout: 5))
        app.buttons["diagnostics.clear"].tap()
        app.alerts.buttons["Clear Logs"].tap()
        XCTAssertTrue(app.staticTexts["No logs yet"].waitForExistence(timeout: 4))
        XCTAssertFalse(save.exists)
    }

    func testAutomaticHostedRelayAfterPairing() async throws {
        let mac = SimulatedMac(withHostedRelay: true)
        defer { mac.stop() }
        let app = launch()
        defer { app.terminate() }
        openManualPairing(app)
        XCTAssertTrue(app.staticTexts["pairing.hostedNotice"].exists)
        fillCode(try await mac.start(), in: app)
        app.buttons["pairing.submit"].tap()
        let settings = app.descendants(matching: .any)["mac.connectionSettings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Connection Settings"].waitForExistence(timeout: 5))
        let hosted = app.buttons["relay.route.0"]
        if !hosted.exists || !hosted.isHittable { app.swipeUp() }
        XCTAssertTrue(hosted.waitForExistence(timeout: 5))
        XCTAssertTrue(hosted.label.contains("Hosted"))
        XCTAssertTrue(app.staticTexts["relay.hostedInfo"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["relay.scan"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["relay.setupCode"].firstMatch.exists)
        XCTAssertFalse(app.secureTextFields["relay.token"].exists)
        capture(app, "Hosted-en")

        let toggle = app.switches["relay.enabled.0"].firstMatch
        if !toggle.isHittable { app.swipeDown() }
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        if !toggle.exists || !toggle.isHittable { app.swipeUp() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        let add = app.buttons["relay.add"]
        if !add.isHittable { app.swipeUp() }
        add.tap()
        let address = app.textFields.matching(NSPredicate(format: "placeholderValue == %@ OR label == %@",
                                                         "wss://relay.example.com/v1/relay", "Relay URL")).firstMatch
        if !address.exists || !address.isHittable { app.swipeUp() }
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["relay.token"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "SelfHosted-en")
    }

    func testTwoWorkstationsAndMultipleRelayEditors() async throws {
        let first = SimulatedMac(name: "Home Mac", withHostedRelay: true)
        let second = SimulatedMac(name: "Office Mac")
        defer { first.stop(); second.stop() }
        let app = launch(discoverPaired: true)
        defer { app.terminate() }
        for (mac, name) in [(first, "Home Mac"), (second, "Office Mac")] {
            openManualPairing(app)
            fillCode(try await mac.start(), in: app)
            app.buttons["pairing.submit"].tap()
            XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 15))
        }
        app.buttons["mac.switch"].tap()
        let home = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Home Mac")).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        XCTAssertTrue(home.label.contains("On the local network"))
        XCTAssertFalse(app.buttons["Connect"].exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Office Mac")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Nearby Macs"].exists)
        XCTAssertFalse(app.staticTexts["Looking for Macs on the local network using Bonjour…"].exists)
        capture(app, "Workstations-en")
        home.tap()
        XCTAssertTrue(app.navigationBars["Home Mac"].waitForExistence(timeout: 15))
        app.descendants(matching: .any)["mac.connectionSettings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Connection Settings"].waitForExistence(timeout: 5))
        let add = app.buttons["relay.add"]
        if !add.exists || !add.isHittable { app.swipeUp() }
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let row = app.buttons["relay.route.0"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        if !row.isHittable { app.swipeDown() }
        XCTAssertTrue(row.label.contains("Self-hosted"))
        row.tap()
        let other = app.buttons["relay.route.1"]
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        XCTAssertTrue(other.label.contains("Hosted"))
        let menu = app.buttons["relay.actions.0"]
        if !menu.isHittable { app.swipeUp() }
        menu.tap()
        app.buttons["Move Down"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                       "relay.route.0", "Hosted")).firstMatch.waitForExistence(timeout: 5))
        capture(app, "MultipleRelays-en")
        XCTAssertTrue(app.navigationBars["Connection Settings"].exists)
    }

    func testConnectedTabsAndLivePerformance() async throws {
        let mac = SimulatedMac(clockOffset: -90)
        defer { mac.stop() }
        let app = launch()
        defer { app.terminate() }
        openManualPairing(app)
        fillCode(try await mac.start(), in: app)
        app.buttons["pairing.submit"].tap()

        // iPadOS exposes the system's floating tabs as cells, not a TabBar.
        func tab(_ label: String) -> XCUIElement {
            if app.tabBars.firstMatch.exists { return app.tabBars.buttons[label] }
            return app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        let lock = app.buttons["mac.lock"]
        XCTAssertTrue(lock.waitForExistence(timeout: 15))
        XCTAssertTrue(tab("Control").exists)
        capture(app, "Control-en")
        tab("Performance").tap()
        let elements = app.descendants(matching: .any)
        let unavailable = elements["performance.unavailable"].firstMatch
        let cpu = elements["performance.cpu"].firstMatch
        let memory = elements["performance.memory"].firstMatch
        let network = elements["performance.network"].firstMatch
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        capture(app, "PerformanceSetup-en")
        XCTAssertFalse(cpu.exists)

        func cpuReading(_ percent: Int) -> XCUIElement {
            elements.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                          "performance.cpu", "\(percent)%")).firstMatch
        }
        await mac.pushMonitoring(cpuPercent: 18)
        XCTAssertTrue(cpu.waitForExistence(timeout: 5))
        XCTAssertTrue(cpuReading(18).waitForExistence(timeout: 5))
        XCTAssertFalse(unavailable.exists)
        // The second reading must arrive on the open page, without a refresh.
        for percent in [22, 25, 21, 19, 28, 36, 42, 39, 47,
                        56, 71, 74, 62, 52, 48, 57, 49, 34, 31,
                        27, 24, 26, 32, 38, 44, 53, 61, 68, 73,
                        63, 59, 48, 37, 32, 29, 34, 42, 35, 27] {
            await mac.pushMonitoring(cpuPercent: Double(percent))
        }
        XCTAssertTrue(cpuReading(27).waitForExistence(timeout: 5))
        capture(app, "Performance-en")
        // A short screen may not materialize the bottom rows of the list.
        if !memory.exists { app.swipeUp() }
        XCTAssertTrue(memory.waitForExistence(timeout: 5))
        if !network.exists || !network.isHittable { app.swipeUp() }
        XCTAssertTrue(network.waitForExistence(timeout: 5))
        capture(app, "PerformanceNetwork-en")
        await mac.pushMonitoring(cpuPercent: nil)
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertFalse(cpu.exists || memory.exists || network.exists)

        for (name, heading) in [("Displays", "Work Displays"), ("Activity", "Recent Events")] {
            tab(name).tap()
            let title = elements.matching(NSPredicate(format: "label ==[c] %@", heading)).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            capture(app, name + "-en")
        }
        tab("Control").tap()
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        XCTAssertTrue(lock.isHittable && lock.isEnabled)
        lock.tap()
        XCTAssertTrue(lock.wait(for: \.label, toEqual: "Mac locked", timeout: 6))
        let locks = await mac.lockCount
        XCTAssertEqual(locks, 1)
    }

    func testPairLockReconnectAndLoseContact() async throws {
        let mac = SimulatedMac()
        defer { mac.stop() }
        let app = launch()
        openManualPairing(app)
        let code = try await mac.start()
        fillCode(code, in: app)
        app.buttons["pairing.submit"].tap()
        let connected = app.navigationBars[SimulatedMac.name]
        XCTAssertTrue(connected.waitForExistence(timeout: 15))
        let initialSyncs = await mac.syncCount
        XCTAssertGreaterThan(initialSyncs, 0)
        let lock = app.buttons["mac.lock"]
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        XCTAssertTrue(lock.isHittable, "The initial lock action should be visible without scrolling")
        XCTAssertTrue(app.staticTexts["Unlocked"].isHittable)
        XCTAssertTrue(lock.isEnabled)
        XCTAssertTrue(app.buttons["diagnostics.open"].isHittable)
        capture(app, "Connected-en")
        let timer = app.buttons["30 min"]
        let scrolled = !timer.isHittable
        if scrolled { app.swipeUp() }
        timer.tap()
        // The lock button can remain visible while the countdown above it is offscreen.
        if scrolled { app.swipeDown() }
        let remaining = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", " left")).firstMatch
        XCTAssertTrue(remaining.waitForExistence(timeout: 5))
        lock.tap()
        XCTAssertTrue(lock.wait(for: \.label, toEqual: "Mac locked", timeout: 6))
        XCTAssertFalse(lock.isEnabled)
        XCTAssertTrue(app.staticTexts["Locked"].isHittable)
        capture(app, "Locked-en")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6) || app.state == .runningBackgroundSuspended)
        app.activate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while await mac.syncCount == initialSyncs && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(connected.waitForExistence(timeout: 5))
        let resumedSyncs = await mac.syncCount
        let locks = await mac.lockCount
        XCTAssertGreaterThan(resumedSyncs, initialSyncs)
        XCTAssertEqual(locks, 1, "A reconnect must not repeat a lock command")
        XCTAssertTrue(lock.wait(for: \.label, toEqual: "Mac locked", timeout: 5))
        XCTAssertFalse(lock.isEnabled)

        mac.stop()
        let stale = "Current status unknown. Showing the last report from this Mac."
        XCTAssertTrue(app.staticTexts[stale].waitForExistence(timeout: 12))
        XCTAssertFalse(lock.exists)
        capture(app, "Disconnected-en")
        app.buttons["diagnostics.open"].tap()
        XCTAssertTrue(app.buttons["diagnostics.preview"].waitForExistence(timeout: 6))
        capture(app, "DisconnectedLogs-en")
        app.buttons["diagnostics.preview"].tap()
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "schemaVersion")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let json = preview.label
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let records = try XCTUnwrap(report["entries"] as? [[String: Any]])
        // The journal intentionally survives launches. Only this pairing
        // and its reconnect belong to this scenario.
        let pairing = try XCTUnwrap(records.lastIndex {
            $0["event"] as? String == "pairing" && $0["outcome"] as? String == "started"
        })
        func count(_ event: String, _ outcome: String) -> Int {
            records[pairing...].filter { $0["event"] as? String == event && $0["outcome"] as? String == outcome }.count
        }
        XCTAssertGreaterThanOrEqual(count("sync", "succeeded"), 2)
        XCTAssertEqual(count("lock", "succeeded"), 1)
        XCTAssertEqual(count("awake", "succeeded"), 1)
        XCTAssertGreaterThanOrEqual(count("disconnect", "failed"), 1)
        for privateData in [SimulatedMac.name, code, "caffeinate://", "127.0.0.1", "DoNotLog"] {
            XCTAssertFalse(json.contains(privateData))
        }
    }
}
#endif
