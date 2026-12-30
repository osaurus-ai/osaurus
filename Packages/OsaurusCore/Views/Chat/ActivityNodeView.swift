//
//  ActivityNodeView.swift
//  osaurus
//
//  The one-line row every transcript activity shares: grouped activity,
//  reasoning, tool calls, the pending tool call and file changes. A row has a
//  glyph in a fixed icon column, a title on a fixed text edge, quiet details,
//  a disclosure chevron right after them, and any links or buttons last. It
//  draws no border or box; hovering fills the row softly.
//
//  `ActivityRowMetrics` holds the grid. Rows and the table's height estimator
//  both read it, so nothing drifts out of line.
//

import AppKit
import QuartzCore

// MARK: - Metrics

struct ActivityRowMetrics: Equatable {
    /// Width reserved for the glyph; every title starts after it plus the gap.
    /// No wider than the widest glyph, so glyphs line up with the reply text
    /// above and below them instead of sitting inset from it.
    static let iconColumn: CGFloat = 14
    static let glyphSize: CGFloat = 12
    static let chevronSlot: CGFloat = 12
    /// The hover fill reaches this far past the reading column on both sides,
    /// which keeps the glyph itself on the column's edge.
    static let hoverOutset: CGFloat = 8
    /// Space above and below a row inside its table cell.
    static let cellInset: CGFloat = 4

    var height: CGFloat
    var paddingX: CGFloat
    var iconGap: CGFloat
    /// Leading edge of expanded content; the title's text edge by default.
    var contentLeading: CGFloat
    var contentTrailing: CGFloat
    var contentTopGap: CGFloat
    var contentBottomPadding: CGFloat
    /// Between the steps of an open group.
    var childGap: CGFloat
    /// Zero unless a theme gives the component a border of its own.
    var borderWidth: CGFloat

    /// X of the glyph's center, where an open group draws its guide line.
    var iconCenterX: CGFloat { paddingX + Self.iconColumn / 2 }

    static func group(_ theme: any ThemeProtocol) -> ActivityRowMetrics {
        make(34, title: "heading", header: ("headerPaddingX", "headerPaddingY", "headerIconGap"),
             content: ("contentPaddingX", "contentTopGap", "contentBottomPadding"),
             topGap: theme.space.s2, bottomPadding: theme.space.s4, theme: theme)
    }

    static func tool(_ theme: any ThemeProtocol) -> ActivityRowMetrics {
        make(34, header: ("toolHeaderPaddingX", "toolHeaderPaddingY", "toolHeaderIconGap"),
             content: ("toolOuterPaddingX", "toolContentGap", "toolBottomPadding"),
             topGap: theme.space.s6, bottomPadding: theme.space.s12, theme: theme)
    }

    /// A tool row whose height and diff outline a theme can set for file
    /// changes alone.
    static func fileChange(_ theme: any ThemeProtocol) -> ActivityRowMetrics {
        var metrics = tool(theme)
        let prefix = "component.library.38."
        metrics.height = max(
            metrics.height,
            theme.customizedMetric(prefix + "height", stock: "size.control.defaultHeight", fallback: 0))
        metrics.borderWidth = theme.customizedBorderWidth(prefix)
        return metrics
    }

    static func thinking(_ theme: any ThemeProtocol) -> ActivityRowMetrics {
        make(33, header: ("headerPaddingX", "headerPaddingY", "headerIconGap"),
             content: ("contentPaddingX", "contentTopGap", "contentBottomPadding"),
             topGap: theme.space.s4, bottomPadding: theme.space.s8, theme: theme)
    }

    private static func make(
        _ family: Int, title: String = "label",
        header: (x: String, y: String, gap: String),
        content: (x: String, top: String, bottom: String),
        topGap: CGFloat, bottomPadding: CGFloat, theme: any ThemeProtocol
    ) -> ActivityRowMetrics {
        let theme = theme.catalogFamily(family)
        let prefix = "component.library.\(family)."
        func layout(_ field: String, _ legacy: String, _ stock: String, _ fallback: CGFloat) -> CGFloat {
            theme.catalogLayoutMetric(
                prefix + "elements.layout." + field,
                inheriting: theme.customizedMetric(prefix + legacy, stock: stock, fallback: fallback))
        }
        let title = ActivityText.titleProperty(family, title, theme: theme)
        func textHeight(_ property: String) -> CGFloat {
            let font = theme.assignedNativeFont(prefix + property, fallback: theme.nsFont(.caption))
            return max(
                ceil(font.ascender - font.descender + font.leading),
                theme.assignedLineHeight(prefix + property, fallback: 18))
        }
        let paddingX = layout(header.x, "padding", "space.12", hoverOutset)
        let gap = layout(header.gap, "gap", "space.8", theme.space.s8)
        let natural = max(textHeight(title), textHeight("caption"))
            + 2 * layout(header.y, "padding", "space.12", theme.space.s4)
        let textEdge = paddingX + iconColumn + gap
        // A theme that sets the content inset gets it on both sides.
        let contentX = layout(content.x, "padding", "space.12", -1)
        return ActivityRowMetrics(
            height: max(
                theme.customizedMetric(
                    prefix + "height", stock: "size.control.defaultHeight",
                    fallback: theme.controlSize.compactHeight),
                natural),
            paddingX: paddingX,
            iconGap: gap,
            contentLeading: contentX < 0 ? textEdge : contentX,
            contentTrailing: contentX < 0 ? hoverOutset : contentX,
            contentTopGap: layout(content.top, "gap", "space.8", topGap),
            contentBottomPadding: layout(content.bottom, "padding", "space.12", bottomPadding),
            childGap: layout("childGap", "gap", "space.8", 0),
            borderWidth: theme.customizedBorderWidth(prefix))
    }

    /// Paints the surface around a whole row: nothing by default, the fill and
    /// border a theme assigned otherwise.
    func applySurface(to layer: CALayer?, fill: NSColor?, theme: any ThemeProtocol) {
        layer?.backgroundColor = (fill ?? .clear).cgColor
        layer?.borderWidth = borderWidth
        layer?.borderColor = NSColor(theme.border.default).cgColor
        layer?.cornerRadius = CGFloat(theme.radius.medium)
        layer?.cornerCurve = .continuous
    }
}

// MARK: - Text

enum ActivityText {
    /// "320ms", "4.2s", "30s", "1m 5s", "2h 3m".
    static func duration(_ t: TimeInterval) -> String {
        if t < 1 { return "\(Int((t * 1000).rounded()))ms" }
        if t < 10 { return String(format: "%.1fs", t) }
        if t < 60 { return "\(Int(t.rounded()))s" }
        if t < 3600 { return "\(Int(t) / 60)m \(Int(t) % 60)s" }
        return "\(Int(t) / 3600)h \(Int(t) % 3600 / 60)m"
    }

    /// Every row's title shares the label style, so mixed rows line up. A
    /// heading style a theme chose itself still applies.
    static func titleProperty(_ family: Int, _ property: String, theme: any ThemeProtocol) -> String {
        guard property == "heading" else { return property }
        let stock = family == 38 ? "type.bodyEmphasis" : "type.bodySmall"
        return theme.isCustomized("component.library.\(family).heading", stock: stock) ? "heading" : "label"
    }

    static func attributes(
        _ family: Int, _ property: String, color: NSColor, theme: any ThemeProtocol, digits: Bool = false
    ) -> [NSAttributedString.Key: Any] {
        let key = "component.library.\(family)." + property
        let font = theme.assignedNativeFont(key, fallback: theme.nsFont(.caption))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.minimumLineHeight = theme.assignedLineHeight(key, fallback: 18)
        return [
            .font: digits ? font.withMonospacedDigits() : font, .foregroundColor: color,
            .kern: theme.assignedTracking(key) ?? 0, .paragraphStyle: paragraph,
        ]
    }
}

/// The quiet text after a row's title: facts separated by an interpunct, and
/// colored line counts.
struct ActivityDetail {
    let family: Int
    let theme: any ThemeProtocol
    private(set) var text = NSMutableAttributedString()

    init(family: Int, theme: any ThemeProtocol) {
        self.family = family
        self.theme = theme
    }

    mutating func add(_ fact: String, color: NSColor? = nil) {
        append((text.length == 0 ? "· " : " · "), color: nil)
        append(fact, color: color)
    }

    /// "+48 −24", leaving out a side with no lines.
    mutating func addCounts(added: Int, removed: Int) {
        for (sign, count, color) in [
            ("+", added, theme.status.success.foreground), ("−", removed, theme.status.error.foreground),
        ] where count > 0 {
            append((text.length == 0 ? "" : " ") + sign + "\(count)", color: NSColor(color))
        }
    }

    private func append(_ string: String, color: NSColor?) {
        text.append(
            NSAttributedString(
                string: string,
                attributes: ActivityText.attributes(
                    family, "caption", color: color ?? NSColor(theme.text.tertiary), theme: theme, digits: true)))
    }
}

// MARK: - Header row

/// The row itself. The owner stacks its expanded content underneath.
final class ActivityHeaderView: NSView {
    let icon = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    /// Shown in place of `titleLabel` while the step runs.
    let shimmer = ShimmerLabel()
    let detailLabel = NSTextField(labelWithString: "")
    let chevron = NSImageView()

    var onTap: (() -> Void)?
    /// Called when the pointer enters or leaves the row.
    var onHover: ((Bool) -> Void)?

    private let stack = NSStackView()
    private let button = NSButton()
    private var accessories: [NSButton] = []
    private var leading: NSLayoutConstraint?
    private var trailing: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private var tracking: NSTrackingArea?
    private var restFill: NSColor?
    private var hoverFill: NSColor?
    private var chevronExpanded: Bool?
    private var chevronInk: NSColor?
    private(set) var isHovered = false
    private(set) var isRunning = false

    private static let chevronGap: CGFloat = 2
    private static let breatheKey = "activity.breathe"
    private static let breathePeriod: CFTimeInterval = 0.9

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Configure

    func apply(metrics: ActivityRowMetrics, fill: NSColor?, hoverFill: NSColor?, theme: any ThemeProtocol) {
        leading?.constant = metrics.paddingX
        trailing?.constant = -metrics.paddingX
        heightConstraint?.constant = metrics.height
        stack.setCustomSpacing(metrics.iconGap, after: icon)
        restFill = fill
        self.hoverFill = hoverFill
        layer?.cornerRadius = CGFloat(theme.radius.medium)
        refreshFill()
        chevronInk = NSColor(theme.text.tertiary)
        chevron.contentTintColor = chevronInk
    }

    /// The row's title: still text, or a shimmer over it while `running`.
    func setTitle(
        _ title: String, running: Bool, family: Int, property: String = "label", color: NSColor? = nil,
        theme: any ThemeProtocol
    ) {
        let property = ActivityText.titleProperty(family, property, theme: theme)
        let attributes = ActivityText.attributes(
            family, property, color: color ?? NSColor(theme.text.secondary), theme: theme)
        let styled = NSAttributedString(string: title, attributes: attributes)
        if titleLabel.attributedStringValue != styled { titleLabel.attributedStringValue = styled }
        titleLabel.catalogAssignmentTarget(
            ["component.library.\(family)." + property], name: "Text “" + title + "”", theme: theme)
        if running {
            shimmer.configure(
                text: title,
                font: attributes[.font] as? NSFont ?? theme.nsFont(.caption),
                baseColor: NSColor(theme.text.tertiary),
                highlightColor: NSColor(theme.text.primary),
                tracking: attributes[.kern] as? CGFloat,
                lineHeight: (attributes[.paragraphStyle] as? NSParagraphStyle)?.minimumLineHeight)
        }
        button.setAccessibilityLabel(title)
        setRunning(running)
    }

    /// `running` breathes the glyph and shimmers the title.
    private func setRunning(_ running: Bool) {
        if titleLabel.isHidden != running { titleLabel.isHidden = running }
        if shimmer.isHidden == running { shimmer.isHidden = !running }
        if running { shimmer.start() } else { shimmer.stop() }
        isRunning = running
        updateBreathing()
    }

    func setIcon(_ symbol: String, color: NSColor) {
        icon.image = SymbolImageCache.centered(
            symbol, side: ActivityRowMetrics.iconColumn, pointSize: ActivityRowMetrics.glyphSize, weight: .medium)
        icon.contentTintColor = color
    }

    /// Nil hides the chevron, for a row that can't open.
    func setExpanded(_ expanded: Bool?) {
        if chevron.isHidden != (expanded == nil) { chevron.isHidden = expanded == nil }
        button.setAccessibilityValue(expanded.map { $0 ? L("Expanded") : L("Collapsed") })
        guard let expanded, expanded != chevronExpanded else { return }
        chevronExpanded = expanded
        // The open state is the same glyph rotated (not chevron.down, which has
        // other proportions) and baked into the image: table relayout resets
        // layer transforms.
        chevron.image =
            expanded
            ? SymbolImageCache.rotatedDownChevron(pointSize: 9, weight: .semibold)
            : SymbolImageCache.image(
                "chevron.right", accessibilityDescription: nil, pointSize: 9, weight: .semibold)
    }

    func setDetail(_ text: NSAttributedString?) {
        let text = text ?? NSAttributedString()
        if detailLabel.attributedStringValue != text { detailLabel.attributedStringValue = text }
        let hidden = text.length == 0
        guard detailLabel.isHidden != hidden else { return }
        detailLabel.isHidden = hidden
        spaceTitle()
    }

    /// The chevron's slot is wider than its glyph, so it needs less room than
    /// the details do to look the same distance from the text before it.
    private func spaceTitle() {
        let gap = detailLabel.isHidden ? Self.chevronGap : stack.spacing
        stack.setCustomSpacing(gap, after: titleLabel)
        stack.setCustomSpacing(gap, after: shimmer)
    }

    /// Set on the button, which covers the row.
    func setToolTip(_ text: String?) {
        if button.toolTip != text { button.toolTip = text }
    }

    /// Buttons keep their own clicks; everything else in the row toggles it.
    func addAccessory(_ accessory: NSButton) {
        accessory.translatesAutoresizingMaskIntoConstraints = false
        accessory.isBordered = false
        accessory.bezelStyle = .inline
        accessory.focusRingType = .none
        accessory.setContentCompressionResistancePriority(.required, for: .horizontal)
        accessory.setContentHuggingPriority(.required, for: .horizontal)
        accessories.append(accessory)
        stack.addArrangedSubview(accessory)
        stack.setCustomSpacing(10, after: accessory)
    }

    /// A new step fades in once as it appears.
    func fadeIn() {
        guard !ThemeMotion.reduceMotionEnabled, let layer = stack.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let motion = ThemeManager.shared.currentTheme.motion
        fade.duration = motion.standardInterval
        fade.timingFunction = motion.timingFunction
        layer.add(fade, forKey: "activity.appear")
    }

    // MARK: Events

    /// The stack sits over the row's button, so route clicks here: visible
    /// buttons first, then the row.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let superview else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for accessory in accessories where !accessory.isHidden {
            if accessory.bounds.insetBy(dx: -3, dy: -4).contains(accessory.convert(local, from: self)) {
                return accessory
            }
        }
        return onTap == nil ? nil : button
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovered(false) }
        updateBreathing()
    }

    private func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        refreshFill()
        onHover?(hovered)
    }

    private func refreshFill() {
        let fill = isHovered && onTap != nil ? (hoverFill ?? restFill) : restFill
        layer?.backgroundColor = (fill ?? .clear).cgColor
    }

    private func updateBreathing() {
        guard let layer = icon.layer else { return }
        guard isRunning, window != nil, !ThemeMotion.reduceMotionEnabled else {
            layer.removeAnimation(forKey: Self.breatheKey)
            return
        }
        guard layer.animation(forKey: Self.breatheKey) == nil else { return }
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 1
        breathe.toValue = 0.45
        breathe.duration = Self.breathePeriod
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breathe.isRemovedOnCompletion = false
        layer.add(breathe, forKey: Self.breatheKey)
    }

    @objc private func tapped() { onTap?() }

    // MARK: Build

    private func build() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerCurve = .continuous

        button.translatesAutoresizingMaskIntoConstraints = false
        button.title = ""
        button.isBordered = false
        button.bezelStyle = .inline
        button.isTransparent = true
        button.focusRingType = .none
        button.target = self
        button.action = #selector(tapped)
        addSubview(button)

        icon.wantsLayer = true
        icon.imageScaling = .scaleProportionallyDown
        shimmer.isHidden = true
        for label in [titleLabel, detailLabel] {
            label.isEditable = false
            label.isBordered = false
            label.drawsBackground = false
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.usesSingleLineMode = true
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        }
        detailLabel.isHidden = true
        // A narrow row truncates its details before its title.
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        shimmer.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        shimmer.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.imageScaling = .scaleProportionallyDown
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.wantsLayer = true
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 5
        stack.detachesHiddenViews = true
        for view in [icon, titleLabel, shimmer, detailLabel, chevron] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(view)
        }
        stack.setCustomSpacing(Self.chevronGap, after: detailLabel)
        spaceTitle()
        stack.setCustomSpacing(8, after: chevron)
        addSubview(stack)

        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ActivityRowMetrics.hoverOutset)
        let trailing = stack.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingAnchor, constant: -ActivityRowMetrics.hoverOutset)
        let height = heightAnchor.constraint(equalToConstant: 28)
        self.leading = leading
        self.trailing = trailing
        heightConstraint = height
        NSLayoutConstraint.activate([
            leading, trailing, height,
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: ActivityRowMetrics.iconColumn),
            icon.heightAnchor.constraint(equalToConstant: ActivityRowMetrics.iconColumn),
            chevron.widthAnchor.constraint(equalToConstant: ActivityRowMetrics.chevronSlot),
            chevron.heightAnchor.constraint(equalToConstant: ActivityRowMetrics.chevronSlot),
        ])
    }
}
