//
//  NativeTopicEndView.swift
//  osaurus
//
//  Ends an open topic in the transcript: a rule on both sides of a button
//  that closes it, so a long topic closes without scrolling back up.
//

import AppKit

final class NativeTopicEndView: NSView {
    static let height: CGFloat = 32

    private let button = NSButton()
    private let rules = [NSView(), NSView()]
    private var onClose: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.target = self
        button.action = #selector(close)
        button.setContentHuggingPriority(.required, for: .horizontal)
        for view in rules + [button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for rule in rules {
            rule.wantsLayer = true
            rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            rule.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            button.centerXAnchor.constraint(equalTo: centerXAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.heightAnchor.constraint(equalToConstant: 24),
            rules[0].leadingAnchor.constraint(equalTo: leadingAnchor),
            rules[0].trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -12),
            rules[1].leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 12),
            rules[1].trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(theme: any ThemeProtocol, onClose: @escaping () -> Void) {
        self.onClose = onClose
        let ink = NSColor(theme.text.secondary)
        button.attributedTitle = NSAttributedString(
            string: " " + L("Close topic"),
            attributes: [.font: theme.nsFont(.footnote, weight: .medium), .foregroundColor: ink])
        button.image = SymbolImageCache.image("chevron.up", accessibilityDescription: nil, pointSize: 9, weight: .semibold)
        button.contentTintColor = ink
        for rule in rules { rule.layer?.backgroundColor = NSColor(theme.border.subtle).cgColor }
    }

    override func resetCursorRects() { addCursorRect(button.frame, cursor: .pointingHand) }

    @objc private func close() { onClose?() }
}
