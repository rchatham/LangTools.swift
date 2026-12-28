//
//  LangToolsAppUITests.swift
//  LangToolsAppUITests
//
//  Created by Reid Chatham on 9/23/24.
//

import XCTest

final class LangToolsAppUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    override func tearDownWithError() throws {}

#if !os(macOS)
    @MainActor
    func testPromotedAppLaunch() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["LangTools"].firstMatch.waitForExistence(timeout: 10))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "LangTools app"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// The app opens on a new chat; History is one tap away, and picking a
    /// conversation or starting a new one returns to the chat.
    /// Sample conversations come from `-sampleHistory`, so no real store or
    /// network is used. Screenshots are attached for the review docs.
    @MainActor
    func testOpensOnNewChatAndBrowsesHistory() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-sampleHistory"]
        app.launch()
        dismissSystemPermissionAlertIfPresent()

        // Launch: an empty chat, not the History list.
        let prompt = app.descendants(matching: .any)["chat.promptInput"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 15), "The app must open on a chat")
        let history = app.buttons["chat.history"]
        XCTAssertTrue(history.exists, "History is reachable from the chat")
        XCTAssertFalse(app.staticTexts["Weekend trip ideas"].exists, "The History list is not the first screen")
        keepScreenshot(app, named: "launch-new-chat")

        // History opens over the chat.
        history.tap()
        let trip = app.buttons.containing(.staticText, identifier: "Weekend trip ideas").firstMatch
        XCTAssertTrue(trip.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sourdough starter"].exists)
        XCTAssertTrue(app.staticTexts["Swift concurrency notes"].exists)
        keepScreenshot(app, named: "history-sheet")

        // Picking a conversation closes History and shows it.
        trip.tap()
        XCTAssertTrue(message(app, "Where should I go for a weekend near Lisbon?").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sourdough starter"].waitForNonExistence(timeout: 10), "History closes after a pick")
        keepScreenshot(app, named: "opened-from-history")

        // A new conversation from History returns to an empty chat.
        history.tap()
        XCTAssertTrue(trip.waitForExistence(timeout: 10))
        app.buttons["New Conversation"].firstMatch.tap()
        let create = app.buttons["Create"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        XCTAssertTrue(message(app, "Where should I go for a weekend near Lisbon?").waitForNonExistence(timeout: 10))
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        XCTAssertTrue(history.exists)
    }

    /// The History settings (retention) show their picker and explanation
    /// inside the app's settings.
    @MainActor
    func testHistorySettingsShowRetention() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-sampleHistory"]
        app.launch()
        dismissSystemPermissionAlertIfPresent()

        XCTAssertTrue(app.buttons["chat.history"].waitForExistence(timeout: 15))
        // Settings is the trailing bar button that isn't History, which
        // shares the trailing side.
        let settings = app.navigationBars.firstMatch.buttons
            .matching(NSPredicate(format: "identifier != %@", "chat.history")).allElementsBoundByIndex.last
        XCTAssertNotNil(settings, "Settings is in the navigation bar")
        settings?.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        // Settings lists its sections as rows; History holds the retention picker.
        let historyRow = app.buttons["History"].firstMatch
        if historyRow.waitForExistence(timeout: 5) {
            historyRow.tap()
            XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 10))
        }

        // Scroll in short drags until the retention row is fully on screen.
        let keep = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Keep conversations")).firstMatch
        let window = app.windows.firstMatch
        func isOnScreen(_ element: XCUIElement) -> Bool {
            guard element.exists else { return false }
            let visible = window.frame.insetBy(dx: 0, dy: 120)
            return visible.contains(element.frame)
        }
        for _ in 0..<20 where !isOnScreen(keep) {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        }
        XCTAssertTrue(isOnScreen(keep), "The retention picker must be visible, not collapsed")
        XCTAssertTrue(app.staticTexts["Retention"].exists)
        keepScreenshot(app, named: "settings-history")
    }

    /// ChatUI renders message bubbles as buttons labelled with their text.
    @MainActor
    private func message(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    /// First launches can show a system permission prompt over the app.
    @MainActor
    private func dismissSystemPermissionAlertIfPresent() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        if alert.waitForExistence(timeout: 2) {
            alert.buttons.element(boundBy: 0).tap()
        }
    }

    @MainActor
    func testMobileHelperConfirmationFailureAndDirectSettings() throws {
        let app = XCUIApplication()
        app.launch()
        // Synthetic expired/non-redeemable URL: no live QR code or bearer token.
        var components = URLComponents(string: "langtools-example-auth://helper/pair")!
        components.queryItems = [
            .init(name: "v", value: "1"),
            .init(name: "endpoint", value: "https://192.168.255.254:8086"),
            .init(name: "identity", value: "11111111-1111-4111-8111-111111111111"),
            .init(name: "fingerprint", value: String(repeating: "a", count: 64)),
            .init(name: "code", value: String(repeating: "0", count: 64)),
            .init(name: "name", value: "Screenshot Mac"),
        ]
        app.open(try XCTUnwrap(components.url))
        XCTAssertTrue(app.buttons["mobile-helper-confirm"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Pair with Screenshot Mac?"].exists)
        XCTAssertTrue(app.staticTexts["Requested capability: Ollama"].exists)
        keepScreenshot(app, named: "helper-confirmation-iphone16pro")
        app.buttons["Cancel"].tap()

        components.queryItems?.append(.init(name: "unknown", value: "rejected"))
        app.open(try XCTUnwrap(components.url))
        XCTAssertTrue(app.alerts["Helper Pairing Failed"].waitForExistence(timeout: 10))
        keepScreenshot(app, named: "helper-invalid-qr-iphone16pro")
        app.alerts.buttons["OK"].tap()

        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let models = app.buttons["Manage Ollama Models"]
        if !models.isHittable { app.swipeUp() }
        XCTAssertTrue(models.waitForExistence(timeout: 5))
        models.tap()
        XCTAssertTrue(app.staticTexts["Direct Ollama"].waitForExistence(timeout: 10))
        keepScreenshot(app, named: "helper-direct-alternative-iphone16pro")
    }

    @MainActor
    private func keepScreenshot(_ app: XCUIApplication, named name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
#endif

#if os(macOS)
    @MainActor
    func testAdvancedGenerationSettingsScreenshots() throws {
        let app = XCUIApplication()
        app.launchEnvironment["LANGTOOLS_UI_TEST_MODE"] = "standard"
        app.launch()

        let chatWindow = app.windows.firstMatch
        XCTAssertTrue(chatWindow.waitForExistence(timeout: 10))

        let settingsButton = chatWindow.toolbars.firstMatch.buttons.firstMatch
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.click()

        let settingsWindow = app.windows.allElementsBoundByIndex.last!
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: 5))

        let advancedBtn = settingsWindow.outlines.firstMatch
            .descendants(matching: .button)
            .matching(NSPredicate(format: "label == 'Advanced'"))
            .firstMatch
        XCTAssertTrue(advancedBtn.waitForExistence(timeout: 5))
        advancedBtn.click()
        sleep(2)

        XCTAssertTrue(settingsWindow.staticTexts["Advanced Parameters"]
            .waitForExistence(timeout: 5), "Advanced tab heading not found")

        // Screenshot: compact checkbox layout with all controls at default
        takeScreenshot(settingsWindow, name: "advanced_params_default")

        // Toggle some checkboxes on to show active state
        for label in ["Temperature", "Top P", "Frequency Penalty", "Seed"] {
            let cb = settingsWindow.checkBoxes[label]
            if cb.waitForExistence(timeout: 2) {
                cb.click()
                sleep(1)
            }
        }
        takeScreenshot(settingsWindow, name: "advanced_params_active")

        let stopToggle = settingsWindow.checkBoxes["generation.stop.toggle"]
        XCTAssertTrue(stopToggle.waitForExistence(timeout: 5))
        stopToggle.click()
        XCTAssertEqual(checkboxValue(stopToggle), 1)

        let addStop = settingsWindow.buttons["generation.stop.add"]
        XCTAssertTrue(addStop.waitForExistence(timeout: 5))
        addStop.click()
        let stopField = settingsWindow.textFields["generation.stop.sequence.0"]
        XCTAssertTrue(stopField.waitForExistence(timeout: 5))
        XCTAssertEqual(stopField.value as? String, "")
        stopField.click()
        XCTAssertTrue(stopField.exists, "Focusing an Add-created blank draft must not remove it")
        XCTAssertEqual(checkboxValue(stopToggle), 1)
        takeScreenshot(settingsWindow, name: "advanced_stop_blank_focused")

        stopField.typeText("END")
        XCTAssertEqual(stopField.value as? String, "END")
        stopField.typeKey("a", modifierFlags: .command)
        stopField.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(stopField.exists, "Clearing a stop sequence must retain its editing row")
        XCTAssertEqual(stopField.value as? String, "")
        XCTAssertEqual(checkboxValue(stopToggle), 1)
        stopField.typeText("END")
        XCTAssertEqual(stopField.value as? String, "END")
        takeScreenshot(settingsWindow, name: "advanced_stop_retyped")

        // Settings is a navigation destination in the chat's sole window.
        // Closing the window would terminate the fixture rather than exercise persistence.
        print("Settings navigation hierarchy before Back:\n\(settingsWindow.debugDescription)")
        let backButton = settingsWindow.toolbars.firstMatch.buttons["Back"]
        guard backButton.waitForExistence(timeout: 5) else {
            XCTFail("Expected the settings navigation Back toolbar control")
            return
        }
        XCTAssertTrue(backButton.isHittable)
        backButton.click()
        let sidebarGone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: settingsWindow.outlines.firstMatch
        )
        XCTAssertEqual(XCTWaiter.wait(for: [sidebarGone], timeout: 5), .completed)
        let chatSettingsButton = chatWindow.toolbars.firstMatch.buttons["Settings"].firstMatch
        XCTAssertTrue(chatSettingsButton.waitForExistence(timeout: 5))
        let settingsReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"),
            object: chatSettingsButton
        )
        XCTAssertEqual(XCTWaiter.wait(for: [settingsReady], timeout: 5), .completed)
        chatSettingsButton.click()
        let reopenedWindow = app.windows.allElementsBoundByIndex.last!
        XCTAssertTrue(reopenedWindow.waitForExistence(timeout: 5))
        let reopenedAdvanced = reopenedWindow.outlines.firstMatch
            .descendants(matching: .button)
            .matching(NSPredicate(format: "label == 'Advanced'"))
            .firstMatch
        XCTAssertTrue(reopenedAdvanced.waitForExistence(timeout: 5))
        reopenedAdvanced.click()
        let reopenedStop = reopenedWindow.textFields["generation.stop.sequence.0"]
        XCTAssertTrue(reopenedStop.waitForExistence(timeout: 5))
        XCTAssertEqual(reopenedStop.value as? String, "END", "Committed stop must persist on reopen")
        takeScreenshot(reopenedWindow, name: "advanced_stop_reopened")

        let reset = reopenedWindow.buttons["Reset to Automatic"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.click()
        XCTAssertEqual(checkboxValue(reopenedWindow.checkBoxes["generation.stop.toggle"]), 0)
        XCTAssertFalse(reopenedStop.exists)
        XCTAssertFalse(reopenedWindow.buttons["generation.stop.add"].exists)
        takeScreenshot(reopenedWindow, name: "advanced_stop_reset_automatic")
        reopenedWindow.buttons[XCUIIdentifierCloseWindow].click()
    }

    @MainActor
    func testToolSettingsScreenshots() throws {
        let app = XCUIApplication()
        app.launchEnvironment["LANGTOOLS_UI_TEST_MODE"] = "standard"
        app.launch()

        let chatWindow = app.windows.firstMatch
        XCTAssertTrue(chatWindow.waitForExistence(timeout: 10))

        let settingsButton = chatWindow.toolbars.firstMatch.buttons.firstMatch
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.click()

        let settingsWindow = app.windows.allElementsBoundByIndex.last!
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: 5))

        // Navigate to Tools tab
        let toolsBtn = settingsWindow.outlines.firstMatch
            .descendants(matching: .button)
            .matching(NSPredicate(format: "label == 'Tools'"))
            .firstMatch
        XCTAssertTrue(toolsBtn.waitForExistence(timeout: 5))
        toolsBtn.click()
        sleep(2)

        XCTAssertTrue(settingsWindow.staticTexts["AI Tools"]
            .waitForExistence(timeout: 5), "Tools tab heading not found")

        // Screenshot: tool execution settings at default
        takeScreenshot(settingsWindow, name: "tool_settings_default")

        // Set some values to show active state
        let maxIterField = settingsWindow.textFields.firstMatch
        if maxIterField.waitForExistence(timeout: 3) {
            maxIterField.click()
            maxIterField.typeText("3")
            sleep(1)
        }

        takeScreenshot(settingsWindow, name: "tool_settings_active")

        settingsWindow.buttons[XCUIIdentifierCloseWindow].click()
    }

    private func checkboxValue(_ element: XCUIElement) -> Int? {
        if let number = element.value as? NSNumber {
            if number == NSNumber(value: 0) { return 0 }
            if number == NSNumber(value: 1) { return 1 }
            return nil
        }
        if let string = element.value as? String, let value = Int(string), value == 0 || value == 1 {
            return value
        }
        return nil
    }

    private func takeScreenshot(_ element: XCUIElement, name: String) {
        let screenshot = element.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let dirURL = FileManager.default.temporaryDirectory.appendingPathComponent("langtools-screenshots")
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let path = dirURL.appendingPathComponent("\(name).png").path
        do {
            try screenshot.pngRepresentation.write(to: URL(fileURLWithPath: path))
            print("Screenshot saved: \(path)")
        } catch {
            print("Failed to save \(name): \(error)")
        }
    }
#endif

#if !os(macOS)
    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
#endif
}