//
//  ChatSettingsStyleTests.swift
//  ChatTests
//
//  Pins the automatic style to the settings screen's original literals.
//

import SwiftUI
import XCTest
@testable import Chat

final class ChatSettingsStyleTests: XCTestCase {
    func testEnvironmentDefaultsToAutomatic() {
        XCTAssertEqual(EnvironmentValues().chatSettingsStyle, .automatic)
    }

    func testAutomaticSetsNothing() {
        let style = ChatSettingsStyle.automatic
        XCTAssertNil(style.background)
        XCTAssertNil(style.surface)
        XCTAssertNil(style.sidebarBackground)
        XCTAssertNil(style.selection)
        XCTAssertNil(style.iconTint)
        XCTAssertNil(style.cornerRadius)
    }

    func testAutomaticResolvesToTheOriginalLiterals() {
        let style = ChatSettingsStyle.automatic
        XCTAssertEqual(style.resolvedSelection(.light), Color.blue.opacity(0.1))
        XCTAssertEqual(style.resolvedSelection(.dark), Color.gray.opacity(0.3))
        XCTAssertEqual(style.resolvedSelectionRadius, 6)
        XCTAssertEqual(style.resolvedCardRadius, 8)
        XCTAssertEqual(style.resolvedIconTint, .blue)
        #if os(macOS)
        XCTAssertEqual(style.resolvedSidebarBackground(.light), Color(.windowBackgroundColor).opacity(0.5))
        XCTAssertEqual(style.resolvedSidebarBackground(.dark), Color(.controlBackgroundColor).opacity(0.5))
        XCTAssertEqual(style.resolvedDetailBackground(.light), Color(.textBackgroundColor))
        XCTAssertEqual(style.resolvedDetailBackground(.dark), Color(.windowBackgroundColor))
        XCTAssertEqual(style.resolvedPreviewSurface(.light), Color(.controlBackgroundColor))
        XCTAssertEqual(style.resolvedPreviewSurface(.dark), Color(.textBackgroundColor))
        XCTAssertEqual(style.resolvedButtonSurface(.light), Color.white)
        XCTAssertEqual(style.resolvedButtonSurface(.dark), Color(.controlBackgroundColor))
        #endif
    }

    func testSetValuesWinInBothAppearances() {
        let style = ChatSettingsStyle(
            background: .mint,
            surface: .orange,
            sidebarBackground: .purple,
            selection: .pink,
            iconTint: .teal,
            cornerRadius: 12
        )
        for colorScheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(style.resolvedSelection(colorScheme), .pink)
            #if os(macOS)
            XCTAssertEqual(style.resolvedSidebarBackground(colorScheme), .purple)
            XCTAssertEqual(style.resolvedDetailBackground(colorScheme), .mint)
            XCTAssertEqual(style.resolvedPreviewSurface(colorScheme), .orange)
            XCTAssertEqual(style.resolvedButtonSurface(colorScheme), .orange)
            #endif
        }
        XCTAssertEqual(style.resolvedSelectionRadius, 12)
        XCTAssertEqual(style.resolvedCardRadius, 12)
        XCTAssertEqual(style.resolvedIconTint, .teal)
    }
}
