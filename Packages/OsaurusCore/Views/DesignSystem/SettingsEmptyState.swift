//
//  SettingsEmptyState.swift
//  osaurus
//
//  The one empty state, in two sizes:
//
//  - hero (default): a page with nothing in it yet — glowing icon, title,
//    pitch, example cards or custom content, and actions.
//  - `.inline`: a section with nothing in it — icon, one line, optional hint
//    and action, sized to sit inside a group. Also the loading placeholder.
//

import SwiftUI

// MARK: - Models

extension SettingsEmptyState {
    struct Example {
        let icon: String
        let title: String
        let description: String
        /// Starts the create flow from this example.
        var action: (() -> Void)? = nil
    }

    struct Action {
        let title: String
        let icon: String
        let handler: () -> Void
        /// A lesson step can point at this button by this id.
        var lessonAnchor: String? = nil
        /// Shows a spinner and disables the button.
        var isLoading: Bool = false
    }

    enum Style {
        case hero
        case inline
        case loading
    }
}

// MARK: - Settings Empty State

struct SettingsEmptyState: View {
    @Environment(\.theme) private var baseTheme
    @Environment(\.isEnabled) private var baseComponentEnabled
    private var theme: any ThemeProtocol { baseTheme.catalogFamily(19, enabled: baseComponentEnabled) }
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.inspectorForceReducedMotion) private var forceReducedMotion
    private var reduceMotion: Bool {
        systemReduceMotion || forceReducedMotion
    }

    let icon: String
    /// Catalog key.
    let title: String
    /// Catalog key.
    let subtitle: String
    var examples: [Example] = []
    var primaryAction: Action? = nil
    var secondaryAction: Action? = nil
    var hasAppeared: Bool = true
    /// Optional richer body rendered between the subtitle and the buttons,
    /// in place of the example cards.
    var content: AnyView? = nil
    /// Tighter hero for pages whose `content` carries the visual weight:
    /// drops the glowing icon and closes up the vertical rhythm.
    var compact: Bool = false
    /// Already-localized fine print beneath the buttons (pricing, terms).
    var footnote: String? = nil
    /// Quiet text buttons beneath the fine print, for the less common ways
    /// out of the empty state.
    var links: [Action] = []
    var style: Style = .hero

    @State private var glowIntensity: CGFloat = 0.6

    var body: some View {
        Group {
            switch style {
            case .hero: hero
            case .inline, .loading: inline
            }
        }
        .frame(minHeight: theme.catalogMetric("height", fallback: 0))
        .assignedBaseChrome(19, fallback: nil)
    }

    // MARK: - Inline

    private var inline: some View {
        VStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.inline.verticalGap", inheriting: theme.space.s8)) {
            Group {
                if style == .loading {
                    Group {
                        let color = theme.assignedColor("component.library.19." + (baseComponentEnabled ? "accent" : "disabledForeground"), fallback: theme.text.secondary)
                        SettingsSpinner(size: .large, tint: color)
                    }.accessibilityRepresentation {
                        SettingsSpinner(size: .large).accessibilityLabel(Text(LocalizedStringKey(title), bundle: .module))
                    }
                } else {
                    Image(systemName: icon)
                        .glyphSize(.medium, weight: .medium)
                        .foregroundColor(theme.text.secondary)
                }
            }
            .frame(width: 40, height: 40)
            .background(iconDisc)

            Text(LocalizedStringKey(title), bundle: .module)
                .assignedTypography("component.library.19.text", fallback: SettingsFont.rowTitle)
                .foregroundColor(theme.text.primary)
                .multilineTextAlignment(.center)

            if !subtitle.isEmpty {
                Text(LocalizedStringKey(subtitle), bundle: .module)
                    .assignedTypography("component.library.19.caption", fallback: SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
            }

            if primaryAction != nil || secondaryAction != nil {
                HStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.inline.horizontalGap", inheriting: theme.space.s8)) {
                    if let secondaryAction { inlineButton(.secondary, secondaryAction) }
                    if let primaryAction { inlineButton(.primary, primaryAction) }
                }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.inline.horizontalGap")
                .padding(.top, theme.space.s2)
            }
        }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.inline.verticalGap")
        .frame(maxWidth: .infinity)
        .padding(.vertical, theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.inline.paddingY", inheriting: theme.space.s16)).catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.inline.paddingY")
        .padding(.horizontal, theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.inline.paddingX", inheriting: theme.space.s12)).catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.inline.paddingX")
    }

    private func inlineButton(_ role: SettingsButtonRole, _ action: Action) -> some View {
        SettingsButton(
            role,
            action.title,
            icon: action.icon.isEmpty ? nil : action.icon,
            size: .compact,
            verbatim: true,
            action: action.handler
        )
        .lessonAnchor(action.lessonAnchor)
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap", inheriting: (compact ? 16 : 24))) {
            Spacer()

            if !compact {
                glowingIcon
                    .id(reduceMotion)
                    .opacity(hasAppeared ? 1 : 0)
                    .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.8)
                    .animation(reduceMotion ? nil : theme.motion.springAnimation.delay(0.1), value: hasAppeared)
            }

            VStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap2", inheriting: theme.space.s8)) {
                Text(LocalizedStringKey(title), bundle: .module)
                    .assignedTypography("component.library.19.heading", fallback: SettingsFont.pageTitle)
                    .foregroundColor(theme.text.primary)
                    .multilineTextAlignment(.center)

                Text(LocalizedStringKey(subtitle), bundle: .module)
                    .assignedTypography("component.library.19.text", fallback: SettingsFont.pageSubtitle)
                    .foregroundColor(theme.text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 560)
            }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap2")
            .entrance(hasAppeared, offset: 15, delay: 0.2, reduceMotion: reduceMotion)

            if let content {
                content
                    .assignedTypography("component.library.19.text", fallback: SettingsFont.body)
                    .foregroundColor(theme.text.primary)
                    .entrance(hasAppeared, offset: 20, delay: 0.3, reduceMotion: reduceMotion)
            } else if !examples.isEmpty {
                exampleCards
                    .entrance(hasAppeared, offset: 20, delay: 0.3, reduceMotion: reduceMotion)
            }

            VStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap3", inheriting: theme.space.s8)) {
                HStack(spacing: theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.hero.horizontalGap", inheriting: theme.space.s12)) {
                    if let secondaryAction {
                        SettingsButton(
                            .secondary, secondaryAction.title, icon: secondaryAction.icon,
                            isLoading: secondaryAction.isLoading, verbatim: true, action: secondaryAction.handler
                        )
                        .disabled(secondaryAction.isLoading)
                        .lessonAnchor(secondaryAction.lessonAnchor)
                    }
                    if let primaryAction {
                        SettingsButton(
                            .primary, primaryAction.title, icon: primaryAction.icon,
                            isLoading: primaryAction.isLoading, verbatim: true, action: primaryAction.handler
                        )
                        .disabled(primaryAction.isLoading)
                        .lessonAnchor(primaryAction.lessonAnchor)
                    }
                }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.hero.horizontalGap")

                if let footnote {
                    Text(verbatim: footnote)
                        .assignedTypography("component.library.19.caption", fallback: SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 560)
                }

                if !links.isEmpty {
                    HStack(spacing: theme.space.s4) {
                        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                            SettingsButton(
                                .tertiary, link.title, icon: link.icon.isEmpty ? nil : link.icon,
                                isLoading: link.isLoading, size: .compact, verbatim: true, action: link.handler
                            )
                            .disabled(link.isLoading)
                        }
                    }
                }
            }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap3")
            .entrance(hasAppeared, offset: 10, delay: 0.4, reduceMotion: reduceMotion)

            Spacer()
        }.catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.hero.verticalGap")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, theme.catalogLayoutMetric("component.library.19.elements.layout.settingsEmptyState.hero.paddingX", inheriting: theme.space.s24)).catalogLayoutTarget("component.library.19.elements.layout.settingsEmptyState.hero.paddingX")
        .animation(reduceMotion ? nil : theme.motion.loop(.easeInOut, duration: 2, autoreverses: true), value: glowIntensity)
        .task(id: reduceMotion) { glowIntensity = reduceMotion ? 0.6 : 1 }
    }

    /// Flat hero glyph on a `surface.selected` disc; `glowIntensity` only
    /// fades the disc in so Reduce Motion users see a static state.
    private var glowingIcon: some View {
        ZStack {
            iconDisc
                .frame(width: 88, height: 88)
                .opacity(reduceMotion ? 1 : 0.5 + glowIntensity * 0.5)

            Image(systemName: icon)
                .glyphSize(.hero, weight: .medium)
                .foregroundColor(theme.text.primary)
        }
    }

    /// The disc behind the icon, the same in both sizes.
    private var iconDisc: some View {
        Circle()
            .fill(theme.surface.selected)
            .overlay(Circle().strokeBorder(theme.border.default, lineWidth: theme.stroke.default))
    }

    private var exampleCards: some View {
        SettingsFeatureCards(
            features: examples.map {
                SettingsFeature(icon: $0.icon, title: $0.title, caption: $0.description, action: $0.action)
            },
            style: .centered
        )
        .frame(maxWidth: 540)
    }
}

// MARK: - Inline Initializers

extension SettingsEmptyState {
    /// A section, list, or filter with nothing in it. `title` and `hint` are
    /// catalog keys; action titles are already localized. `isLoading` swaps
    /// the icon for a spinner and keeps the copy.
    init(
        inline icon: String,
        title: String,
        hint: String = "",
        action: Action? = nil,
        secondaryAction: Action? = nil,
        isLoading: Bool = false
    ) {
        self.init(
            icon: icon,
            title: title,
            subtitle: hint,
            primaryAction: action,
            secondaryAction: secondaryAction,
            style: isLoading ? .loading : .inline
        )
    }

    /// Same footprint as `init(inline:)` so a section doesn't jump when its
    /// data lands. `title` is a catalog key ("Loading members…").
    init(loading title: String) {
        self.init(icon: "", title: title, subtitle: "", style: .loading)
    }
}

private struct EntranceModifier: ViewModifier {
    @Environment(\.theme) private var theme
    let shown: Bool
    let offset: CGFloat
    let delay: Double
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : offset)
            .animation(reduceMotion ? nil : theme.motion.springAnimation.delay(delay), value: shown)
    }
}

private extension View {
    func entrance(_ shown: Bool, offset: CGFloat, delay: Double, reduceMotion: Bool) -> some View {
        modifier(EntranceModifier(shown: shown, offset: offset, delay: delay, reduceMotion: reduceMotion))
    }
}
