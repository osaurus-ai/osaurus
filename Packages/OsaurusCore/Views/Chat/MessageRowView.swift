//
//  MessageRowView.swift
//  osaurus
//
//  The transcript's table row. NSTableRowView clips its cell to the reading
//  column on all four sides. Activity rows, message actions and follow-ups
//  keep their glyphs on the column's edge and let the hover fill reach past
//  it, so their rows clip only above and below.
//

import AppKit
import QuartzCore

final class MessageRowView: NSTableRowView {
    static let reuseId = NSUserInterfaceItemIdentifier("MessageRow")

    /// How far content may draw past the row's left and right edges. Zero
    /// keeps the built-in clip, which costs nothing on long text rows.
    var sideOutset: CGFloat = 0 {
        didSet {
            guard sideOutset != oldValue else { return }
            clipsToBounds = sideOutset == 0
            layer?.mask = sideOutset == 0 ? nil : sideMask
            layoutSideMask()
        }
    }

    private lazy var sideMask: CALayer = {
        let mask = CALayer()
        mask.backgroundColor = .black
        return mask
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutSideMask()
    }

    private func layoutSideMask() {
        guard sideOutset > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sideMask.frame = bounds.insetBy(dx: -sideOutset, dy: 0)
        CATransaction.commit()
    }
}
