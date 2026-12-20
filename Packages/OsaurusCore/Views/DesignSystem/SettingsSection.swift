//
//  SettingsSection.swift
//  osaurus
//
//  The grouped-form surface (macOS System Settings): a Title Case title
//  above one flat rounded group whose rows carry no chrome of their own and
//  are separated by inset hairlines.
//
//  - `SettingsSection`        title + caption + accessory + group + footer
//  - `SettingsSectionHeader`  the header alone, for sections whose body is
//                             not a group (card grids, custom layouts)
//  - `SettingsGroup`          the bare group surface
//

import SwiftUI

// MARK: - Group Environment

private struct SettingsInGroupKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while rendering inside a `SettingsGroup`. Row chrome reads it to
    /// drop its standalone card.
    var settingsInGroup: Bool {
        get { self[SettingsInGroupKey.self] }
        set { self[SettingsInGroupKey.self] = newValue }
    }

    /// Where the row being rendered sits in its `SettingsGroup`; nil outside
    /// one.
    var settingsGroupRowPlacement: SettingsGroupRowPlacement? {
        get { self[SettingsGroupRowPlacementKey.self] }
        set { self[SettingsGroupRowPlacementKey.self] = newValue }
    }
}

/// A group row's inset and whether it opens or closes the group, so its
/// hover or selection wash can fill the whole row out to the group's edge.
struct SettingsGroupRowPlacement: Equatable {
    var insets: EdgeInsets
    var isFirst: Bool
    var isLast: Bool
}

private struct SettingsGroupRowPlacementKey: EnvironmentKey {
    static let defaultValue: SettingsGroupRowPlacement? = nil
}

/// The hover, pressed, or selected wash behind a row. In a group it fills
/// the row edge to edge, rounding only the group's outer corners and
/// stopping inside its border; elsewhere it is the row's own rounded wash.
struct SettingsRowWash: View {
    @Environment(\.theme) private var theme
    @Environment(\.settingsInGroup) private var inGroup
    @Environment(\.settingsGroupRowPlacement) private var placement
    let fill: Color
    var border: Color = .clear
    var radius: CGFloat?

    var body: some View {
        if let placement {
            let edge = theme.stroke.default
            let outer = max(0, theme.radius.large - edge)
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: placement.isFirst ? outer : 0,
                bottomLeadingRadius: placement.isLast ? outer : 0,
                bottomTrailingRadius: placement.isLast ? outer : 0,
                topTrailingRadius: placement.isFirst ? outer : 0,
                style: .continuous)
            shape.fill(fill)
                .overlay(shape.strokeBorder(border, lineWidth: theme.selectionStroke))
                .padding(EdgeInsets(
                    top: edge - placement.insets.top,
                    leading: edge - placement.insets.leading,
                    bottom: edge - placement.insets.bottom,
                    trailing: edge - placement.insets.trailing))
                .padding(.top, placement.isFirst ? 0 : -edge)
                .padding(.bottom, placement.isLast ? 0 : -edge)
        } else {
            let shape = RoundedRectangle(cornerRadius: radius ?? theme.radius.medium, style: .continuous)
            shape.fill(fill)
                .overlay(shape.strokeBorder(border, lineWidth: theme.selectionStroke))
                .padding(.horizontal, inGroup ? -theme.space.s8 : 0)
                .padding(.vertical, inGroup ? -theme.space.s4 : 0)
        }
    }
}

// MARK: - Group

/// One flat grouped-form surface. Direct children become rows: each is inset
/// and separated from the next by an inset hairline.
struct SettingsGroup<Content: View>: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private static var inspectionDefaultFamily: Int {
        return 57
    }
    private var resolvedFamily: Int { baseTheme.inspectionProductFamily(for: "background", fallback: assignmentFamily == 13 ? (Self.inspectionDefaultFamily == 57 ? 57 : 13) : assignmentFamily) }
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(resolvedFamily, enabled: baseComponentEnabled) }
    var assignmentFamily: Int
    @ViewBuilder let content: Content

    init(assignmentFamily: Int = 13, @ViewBuilder content: () -> Content) {
        self.assignmentFamily = assignmentFamily
        self.content = content()
    }

    var body: some View {
        let paddingX = theme.catalogLayoutMetric("component.library.57.elements.layout.settingsGroup.body.paddingX", inheriting: theme.catalogMetric("padding", fallback: theme.space.s16))
        let paddingY = theme.catalogLayoutMetric("component.library.57.elements.layout.settingsGroup.body.paddingY", inheriting: theme.catalogMetric("padding", fallback: theme.space.s12))
        Group(subviews: content) { subviews in
            VStack(alignment: .leading, spacing: theme.catalogLayoutMetric("component.library.57.elements.layout.settingsGroup.body.verticalGap", inheriting: theme.catalogMetric("gap", fallback: theme.space.s0))) {
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    subview
                        .environment(\.settingsGroupRowPlacement, SettingsGroupRowPlacement(
                            insets: EdgeInsets(top: paddingY, leading: paddingX, bottom: paddingY, trailing: paddingX),
                            isFirst: index == 0,
                            isLast: index == subviews.count - 1))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, paddingX).catalogLayoutTarget("component.library.57.elements.layout.settingsGroup.body.paddingX")
                        .padding(.vertical, paddingY).catalogLayoutTarget("component.library.57.elements.layout.settingsGroup.body.paddingY")
                    if index < subviews.count - 1 {
                        SettingsGroupDivider()
                    }
                }
            }.catalogLayoutTarget("component.library.57.elements.layout.settingsGroup.body.verticalGap")
        }
        .environment(\.settingsInGroup, true)
        .assignedBaseChrome(resolvedFamily, fallback: .surface)
        .environment(\.theme, theme)
        .environment(\.baseAssignmentFamily, 14)
    }
}

/// The inset hairline between two rows of a group.
struct SettingsGroupDivider: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private static var inspectionDefaultFamily: Int {
        return 57
    }
    private var resolvedFamily: Int { baseTheme.inspectionProductFamily(for: "heading", fallback: Self.inspectionDefaultFamily) }
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(resolvedFamily, enabled: baseComponentEnabled) }

    var body: some View {
        ThemeHairlineDivider(color: theme.assignedColor("component.library.\(resolvedFamily).border", fallback: theme.rowRule))
            .padding(.leading, theme.space.s16)
    }
}

// MARK: - Section Header

/// Title, optional live caption beside it ("1 connected · 12 tools"),
/// optional subtitle beneath, and a trailing accessory (search, ⋯, button).
struct SettingsSectionHeader<Accessory: View>: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private static var inspectionDefaultFamily: Int {
        return 57
    }
    private var resolvedFamily: Int { baseTheme.inspectionProductFamily(for: "heading", fallback: Self.inspectionDefaultFamily) }
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(resolvedFamily, enabled: baseComponentEnabled) }

    let title: String
    /// Already-localized, dynamic caption; rendered verbatim.
    var caption: String?
    /// Catalog key for a one-line explanation beneath the title.
    var subtitle: String?
    /// Render `title` verbatim (plugin- or user-supplied).
    var verbatimTitle: Bool
    /// SF Symbol before the title, for sections that name a kind of thing
    /// (an automation's trigger, its action).
    var icon: String?
    @ViewBuilder let accessory: Accessory

    init(
        title: String,
        caption: String? = nil,
        subtitle: String? = nil,
        verbatimTitle: Bool = false,
        icon: String? = nil,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }
    ) {
        self.title = title
        self.caption = caption
        self.subtitle = subtitle
        self.verbatimTitle = verbatimTitle
        self.icon = icon
        self.accessory = accessory()
    }

    @State private var availableWidth: CGFloat = 0
    @State private var fullAccessoryWidth: CGFloat = 0
    @State private var collapsedAccessoryWidth: CGFloat = 0

    /// The title column never gets narrower than this beside the accessory
    /// (narrower, a title like "Action Bar" breaks mid-word).
    static var minimumTitleWidth: CGFloat { 220 }

    private enum AccessoryFit {
        /// Beside the title with full labels.
        case inline
        /// Beside the title, buttons drawn as icons.
        case collapsed
        /// Below the title; icons only when even that line is too short.
        case stacked(collapsed: Bool)

        var collapsesLabels: Bool {
            switch self {
            case .inline: false
            case .collapsed: true
            case .stacked(let collapsed): collapsed
            }
        }
    }

    /// Widths are measured while each form is on screen, like
    /// `SettingsPageHeader` (not `ViewThatFits`, which crashed on macOS 15).
    private var accessoryFit: AccessoryFit {
        guard Accessory.self != EmptyView.self, availableWidth > 0, fullAccessoryWidth > 0 else { return .inline }
        func fitsBeside(_ width: CGFloat) -> Bool { Self.minimumTitleWidth + gap + width <= availableWidth }
        if fitsBeside(fullAccessoryWidth) { return .inline }
        if collapsedAccessoryWidth == 0 || fitsBeside(collapsedAccessoryWidth) { return .collapsed }
        return .stacked(collapsed: fullAccessoryWidth > availableWidth)
    }

    private var gap: CGFloat {
        theme.catalogLayoutMetric("component.library.57.elements.layout.settingsSectionHeader.body.horizontalGap", inheriting: theme.catalogMetric("gap", fallback: theme.space.s8))
    }

    var body: some View {
        let fit = accessoryFit
        Group {
            if case .stacked = fit {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    titleColumn
                    measuredAccessory(collapsed: fit.collapsesLabels)
                }
            } else {
                HStack(alignment: .center, spacing: gap) {
                    titleColumn
                    Spacer(minLength: 0)
                    measuredAccessory(collapsed: fit.collapsesLabels)
                }
            }
        }.catalogLayoutTarget("component.library.57.elements.layout.settingsSectionHeader.body.horizontalGap")
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .padding(.leading, theme.space.s2)
        .frame(minHeight: max(theme.catalogMetric("height", fallback: 22), theme.controlSize.compactHeight))
    }

    private func measuredAccessory(collapsed: Bool) -> some View {
        HStack(alignment: .center, spacing: gap) {
            accessory
        }
        .environment(\.settingsCollapsesButtonLabels, collapsed)
        .fixedSize()
        .onGeometryChange(for: SettingsMeasuredForm.self) {
            SettingsMeasuredForm(collapsed: collapsed, width: $0.size.width)
        } action: { form in
            if form.collapsed { collapsedAccessoryWidth = form.width } else { fullAccessoryWidth = form.width }
        }
    }

    private var titleColumn: some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.catalogLayoutMetric("component.library.57.elements.layout.settingsSectionHeader.body.horizontalGap2", inheriting: theme.catalogMetric("gap", fallback: theme.space.s8))) {
                if let icon {
                    Image(systemName: icon)
                        .font(SettingsFont.glyph)
                        .foregroundColor(theme.text.secondary)
                        .accessibilityHidden(true)
                }
                titleText
                    .assignedTypography("component.library.\(resolvedFamily).heading", fallback: SettingsFont.sectionTitle)
                    .foregroundColor(theme.text.primary)
                    .accessibilityAddTraits(.isHeader)
                if let caption, !caption.isEmpty {
                    Text(verbatim: caption)
                        .assignedTypography("component.library.\(resolvedFamily).caption", fallback: SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(1)
                }
            }.catalogLayoutTarget("component.library.57.elements.layout.settingsSectionHeader.body.horizontalGap2")
            if let subtitle, !subtitle.isEmpty {
                Text(LocalizedStringKey(subtitle), bundle: .module)
                    .assignedTypography("component.library.\(resolvedFamily).caption", fallback: SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var titleText: Text {
        verbatimTitle ? Text(verbatim: title) : Text(LocalizedStringKey(title), bundle: .module)
    }
}

/// The small caption below a group, explaining the group as a whole.
struct SettingsGroupFooter: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private static var inspectionDefaultFamily: Int {
        return 57
    }
    private var resolvedFamily: Int { baseTheme.inspectionProductFamily(for: "heading", fallback: Self.inspectionDefaultFamily) }
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(resolvedFamily, enabled: baseComponentEnabled) }

    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(LocalizedStringKey(text), bundle: .module)
            .assignedTypography("component.library.\(resolvedFamily).caption", fallback: SettingsFont.rowDescription)
            .foregroundColor(theme.text.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, theme.space.s2)
    }
}

// MARK: - Section

/// The only section shape. `layout: .grouped` (default) wraps the content in
/// a `SettingsGroup`, so direct children become rows; `.plain` stacks the
/// content under the header as-is (library card grids, wide editors).
struct SettingsSection<Accessory: View, Content: View>: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private static var inspectionDefaultFamily: Int {
        return 57
    }
    private var resolvedFamily: Int { baseTheme.inspectionProductFamily(for: "heading", fallback: Self.inspectionDefaultFamily) }
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(resolvedFamily, enabled: baseComponentEnabled) }
    enum Layout {
        case grouped
        case plain
    }

    let title: String?
    var caption: String?
    var subtitle: String?
    var footer: String?
    /// Settings-search landing anchor for section-level results.
    var anchorId: String?
    var layout: Layout
    var verbatimTitle: Bool
    var icon: String?
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content

    init(
        title: String? = nil,
        caption: String? = nil,
        subtitle: String? = nil,
        footer: String? = nil,
        anchorId: String? = nil,
        layout: Layout = .grouped,
        verbatimTitle: Bool = false,
        icon: String? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.caption = caption
        self.subtitle = subtitle
        self.verbatimTitle = verbatimTitle
        self.icon = icon
        self.footer = footer
        self.anchorId = anchorId
        self.layout = layout
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.catalogLayoutMetric("component.library.57.elements.layout.settingsSection.body.verticalGap", inheriting: theme.catalogMetric("gap", fallback: theme.space.s8))) {
            if let title {
                SettingsSectionHeader(
                    title: title,
                    caption: caption,
                    subtitle: subtitle,
                    verbatimTitle: verbatimTitle,
                    icon: icon
                ) { accessory }
            }
            switch layout {
            case .grouped:
                SettingsGroup { content }
            case .plain:
                VStack(alignment: .leading, spacing: theme.catalogLayoutMetric("component.library.57.elements.layout.settingsSection.body.verticalGap2", inheriting: theme.catalogMetric("gap", fallback: theme.space.s12))) { content }.catalogLayoutTarget("component.library.57.elements.layout.settingsSection.body.verticalGap2")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let footer, !footer.isEmpty {
                SettingsGroupFooter(footer)
            }
        }.catalogLayoutTarget("component.library.57.elements.layout.settingsSection.body.verticalGap")
        .settingsLandingAnchor(anchorId)
        .environment(\.theme, theme)
        .environment(\.baseAssignmentFamily, 14)
    }
}

extension SettingsSection where Accessory == EmptyView {
    init(
        title: String? = nil,
        caption: String? = nil,
        subtitle: String? = nil,
        footer: String? = nil,
        anchorId: String? = nil,
        layout: Layout = .grouped,
        verbatimTitle: Bool = false,
        icon: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title,
            caption: caption,
            subtitle: subtitle,
            footer: footer,
            anchorId: anchorId,
            layout: layout,
            verbatimTitle: verbatimTitle,
            icon: icon,
            accessory: { EmptyView() },
            content: content
        )
    }
}

/// A header's actions measured in one form. The form is part of the value
/// so switching forms reports even when both are the same width.
struct SettingsMeasuredForm: Equatable {
    var collapsed: Bool
    var width: CGFloat
}
