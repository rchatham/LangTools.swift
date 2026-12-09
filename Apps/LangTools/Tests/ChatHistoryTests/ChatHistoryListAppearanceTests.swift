//
//  ChatHistoryListAppearanceTests.swift
//  ChatHistoryTests
//
//  Pins the automatic appearance to the conversation list's original literals.
//

import SwiftUI
import XCTest
@testable import ChatHistory

final class ChatHistoryListAppearanceTests: XCTestCase {
    func testEnvironmentDefaultsToAutomatic() {
        XCTAssertEqual(EnvironmentValues().chatHistoryListAppearance, .automatic)
    }

    func testAutomaticSetsNothing() {
        let appearance = ChatHistoryListAppearance.automatic
        XCTAssertNil(appearance.rowBackground)
        XCTAssertNil(appearance.badgeForeground)
        XCTAssertNil(appearance.badgeBackground)
        XCTAssertNil(appearance.badgeCornerRadius)
    }

    func testAutomaticResolvesToTheOriginalLiterals() {
        let appearance = ChatHistoryListAppearance.automatic
        XCTAssertEqual(appearance.resolvedBadgeBackground, Color.secondary.opacity(0.2))
        XCTAssertEqual(appearance.resolvedBadgeCornerRadius, 4)
    }

    func testSetValuesWin() {
        let appearance = ChatHistoryListAppearance(
            rowBackground: .orange,
            badgeForeground: .teal,
            badgeBackground: .mint,
            badgeCornerRadius: 12
        )
        XCTAssertEqual(appearance.rowBackground, .orange)
        XCTAssertEqual(appearance.resolvedBadgeBackground, .mint)
        XCTAssertEqual(appearance.resolvedBadgeCornerRadius, 12)
    }

    func testModifierSetsTheEnvironment() {
        var environment = EnvironmentValues()
        let appearance = ChatHistoryListAppearance(rowBackground: .orange)
        environment.chatHistoryListAppearance = appearance
        XCTAssertEqual(environment.chatHistoryListAppearance, appearance)
    }
}
