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
        XCTAssertNil(appearance.selectedRowBackground)
        XCTAssertNil(appearance.titleForeground)
        XCTAssertNil(appearance.secondaryForeground)
    }

    func testAutomaticResolvesToTheOriginalLiterals() {
        let appearance = ChatHistoryListAppearance.automatic
        XCTAssertEqual(appearance.resolvedBadgeBackground, Color.secondary.opacity(0.2))
        XCTAssertEqual(appearance.resolvedBadgeCornerRadius, 4)
        XCTAssertEqual(appearance.resolvedSecondaryForeground, .secondary)
        XCTAssertNil(appearance.rowBackground(isSelected: true, style: .stack))
    }

    func testSelectedRowBackgroundOnlyMarksAStackList() {
        let appearance = ChatHistoryListAppearance(rowBackground: .white, selectedRowBackground: .blue)
        XCTAssertEqual(appearance.rowBackground(isSelected: true, style: .stack), .blue)
        XCTAssertEqual(appearance.rowBackground(isSelected: false, style: .stack), .white)
        // A sidebar keeps the system's selection highlight over the plain row color.
        XCTAssertEqual(appearance.rowBackground(isSelected: true, style: .sidebar), .white)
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
