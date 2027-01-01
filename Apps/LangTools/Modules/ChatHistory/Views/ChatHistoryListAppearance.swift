//
//  ChatHistoryListAppearance.swift
//  ChatHistory
//
//  The parts of the conversation list's look that a host app cannot reach from outside.
//

import SwiftUI

/// Colors for the rows of a ``ChatHistoryListView``.
///
/// The list's backdrop already follows `scrollContentBackground(_:)` and `background(_:)`
/// around the view. This covers what the list creates inside it: each conversation row's
/// background and the model badge on the row.
///
/// Every property is optional, and `nil` keeps the look the list has always had:
///
/// ```swift
/// ChatHistoryListView(model: model, selection: $selection, style: .stack)
///     .chatHistoryListAppearance(ChatHistoryListAppearance(rowBackground: .white))
/// ```
///
/// Pass colors that adapt to light and dark by themselves, such as asset catalog colors.
public struct ChatHistoryListAppearance: Equatable, Sendable {
    /// Behind each conversation row.
    public var rowBackground: Color?
    /// The model name in a row's badge.
    public var badgeForeground: Color?
    /// Behind the model name.
    public var badgeBackground: Color?
    /// The badge's corners. A radius of at least half the badge's height draws a capsule.
    public var badgeCornerRadius: CGFloat?
    /// Behind the selected row of a `.stack` list, such as a sheet that marks the open
    /// conversation. A `.sidebar` list keeps the system's selection highlight.
    public var selectedRowBackground: Color?
    /// A row's title.
    public var titleForeground: Color?
    /// The font of a row's title.
    public var titleFont: Font?
    /// A row's preview and time.
    public var secondaryForeground: Color?

    public init(
        rowBackground: Color? = nil,
        badgeForeground: Color? = nil,
        badgeBackground: Color? = nil,
        badgeCornerRadius: CGFloat? = nil,
        selectedRowBackground: Color? = nil,
        titleForeground: Color? = nil,
        secondaryForeground: Color? = nil,
        titleFont: Font? = nil
    ) {
        self.rowBackground = rowBackground
        self.badgeForeground = badgeForeground
        self.badgeBackground = badgeBackground
        self.badgeCornerRadius = badgeCornerRadius
        self.selectedRowBackground = selectedRowBackground
        self.titleForeground = titleForeground
        self.secondaryForeground = secondaryForeground
        self.titleFont = titleFont
    }

    /// The list's own look.
    public static let automatic = ChatHistoryListAppearance()
}

// MARK: - Resolved values

/// Each fallback here is the literal the list used before the appearance existed.
extension ChatHistoryListAppearance {
    /// With no color set, the badge keeps the row's own foreground, which a selected
    /// sidebar row inverts.
    var resolvedBadgeForeground: AnyShapeStyle {
        badgeForeground.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground)
    }

    var resolvedBadgeBackground: Color { badgeBackground ?? Color.secondary.opacity(0.2) }

    var resolvedBadgeCornerRadius: CGFloat { badgeCornerRadius ?? 4 }

    var resolvedTitleForeground: AnyShapeStyle {
        titleForeground.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground)
    }

    var resolvedSecondaryForeground: Color { secondaryForeground ?? .secondary }

    var resolvedTitleFont: Font { titleFont ?? .headline }

    /// The background for one row of a list drawn in `style`.
    func rowBackground(isSelected: Bool, style: ChatHistoryListStyle) -> Color? {
        if isSelected, style == .stack, let selectedRowBackground { return selectedRowBackground }
        return rowBackground
    }
}

// MARK: - Row accessory

/// A view a host draws before a row's title, such as a mark for the conversation's
/// color or owner. Returning `nil` draws nothing for that row.
public struct ChatHistoryRowAccessory: Sendable {
    let content: @MainActor @Sendable (ConversationRecord) -> AnyView?

    public init(_ content: @escaping @MainActor @Sendable (ConversationRecord) -> AnyView?) {
        self.content = content
    }
}

private struct ChatHistoryRowAccessoryKey: EnvironmentKey {
    static let defaultValue: ChatHistoryRowAccessory? = nil
}

// MARK: - Environment

private struct ChatHistoryListAppearanceKey: EnvironmentKey {
    static let defaultValue = ChatHistoryListAppearance.automatic
}

extension EnvironmentValues {
    public var chatHistoryListAppearance: ChatHistoryListAppearance {
        get { self[ChatHistoryListAppearanceKey.self] }
        set { self[ChatHistoryListAppearanceKey.self] = newValue }
    }

    public var chatHistoryRowAccessory: ChatHistoryRowAccessory? {
        get { self[ChatHistoryRowAccessoryKey.self] }
        set { self[ChatHistoryRowAccessoryKey.self] = newValue }
    }
}

extension View {
    /// Sets the row colors of a ``ChatHistoryListView`` in this hierarchy.
    public func chatHistoryListAppearance(_ appearance: ChatHistoryListAppearance) -> some View {
        environment(\.chatHistoryListAppearance, appearance)
    }

    /// Draws `content` before the title of each row of a ``ChatHistoryListView`` in
    /// this hierarchy. The title and its accessory share one line.
    public func chatHistoryRowAccessory(
        _ content: @escaping @MainActor @Sendable (ConversationRecord) -> AnyView?
    ) -> some View {
        environment(\.chatHistoryRowAccessory, ChatHistoryRowAccessory(content))
    }
}
