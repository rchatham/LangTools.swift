//
//  ChatSettingsStyle.swift
//  Chat
//
//  The parts of the settings screen's look that a host app cannot reach from outside.
//

import SwiftUI

/// Colors and a corner radius for ``ChatSettingsView``.
///
/// Tint, control styles, and `GroupBox` styles already follow the modifiers a host puts
/// around the settings view. This covers what is created inside it: the page and row
/// backgrounds on iOS, and the sidebar, selection, and detail backgrounds on macOS.
///
/// Every property is optional, and `nil` keeps the look the settings screen has always had:
///
/// ```swift
/// ChatSettingsView(viewModel: viewModel)
///     .chatSettingsStyle(ChatSettingsStyle(background: .mint.opacity(0.1), surface: .white))
/// ```
///
/// Pass colors that adapt to light and dark by themselves, such as asset catalog colors.
public struct ChatSettingsStyle: Equatable, Sendable {
    /// The page behind the settings lists on iOS, and the detail pane and the system
    /// message editor on macOS.
    public var background: Color?
    /// Rows on iOS, and the cards the macOS layout draws by hand.
    public var surface: Color?
    /// The macOS sidebar.
    public var sidebarBackground: Color?
    /// The selected tab in the macOS sidebar.
    public var selection: Color?
    /// Icons the settings screen colors itself, and the outline of an edited system message.
    public var iconTint: Color?
    /// The corners of the selection highlight and the hand-drawn cards.
    public var cornerRadius: CGFloat?

    public init(
        background: Color? = nil,
        surface: Color? = nil,
        sidebarBackground: Color? = nil,
        selection: Color? = nil,
        iconTint: Color? = nil,
        cornerRadius: CGFloat? = nil
    ) {
        self.background = background
        self.surface = surface
        self.sidebarBackground = sidebarBackground
        self.selection = selection
        self.iconTint = iconTint
        self.cornerRadius = cornerRadius
    }

    /// The settings screen's own look.
    public static let automatic = ChatSettingsStyle()
}

// MARK: - Resolved values

/// Each fallback here is the literal the settings screen used before the style existed.
extension ChatSettingsStyle {
    func resolvedSelection(_ colorScheme: ColorScheme) -> Color {
        selection ?? (colorScheme == .dark ? Color.gray.opacity(0.3) : Color.blue.opacity(0.1))
    }

    var resolvedSelectionRadius: CGFloat { cornerRadius ?? 6 }

    var resolvedCardRadius: CGFloat { cornerRadius ?? 8 }

    var resolvedIconTint: Color { iconTint ?? .blue }

    #if os(macOS)
    func resolvedSidebarBackground(_ colorScheme: ColorScheme) -> Color {
        sidebarBackground ?? (colorScheme == .dark
            ? Color(.controlBackgroundColor).opacity(0.5)
            : Color(.windowBackgroundColor).opacity(0.5))
    }

    func resolvedDetailBackground(_ colorScheme: ColorScheme) -> Color {
        background ?? (colorScheme == .dark ? Color(.windowBackgroundColor) : Color(.textBackgroundColor))
    }

    /// The read-only preview of the system message.
    func resolvedPreviewSurface(_ colorScheme: ColorScheme) -> Color {
        surface ?? (colorScheme == .dark ? Color(.textBackgroundColor) : Color(.controlBackgroundColor))
    }

    /// A card that acts as a button.
    func resolvedButtonSurface(_ colorScheme: ColorScheme) -> Color {
        surface ?? (colorScheme == .dark ? Color(.controlBackgroundColor) : Color.white)
    }
    #endif
}

// MARK: - Environment

private struct ChatSettingsStyleKey: EnvironmentKey {
    static let defaultValue = ChatSettingsStyle.automatic
}

extension EnvironmentValues {
    public var chatSettingsStyle: ChatSettingsStyle {
        get { self[ChatSettingsStyleKey.self] }
        set { self[ChatSettingsStyleKey.self] = newValue }
    }
}

extension View {
    /// Sets the colors of a ``ChatSettingsView`` in this hierarchy.
    public func chatSettingsStyle(_ style: ChatSettingsStyle) -> some View {
        environment(\.chatSettingsStyle, style)
    }

    /// Replaces a list's or form's own backdrop with the style's page background.
    /// With no background set, both modifiers are the system defaults.
    func settingsPageBackground(_ style: ChatSettingsStyle) -> some View {
        scrollContentBackground(style.background == nil ? .automatic : .hidden)
            .background {
                if let background = style.background {
                    background.ignoresSafeArea()
                }
            }
    }
}
