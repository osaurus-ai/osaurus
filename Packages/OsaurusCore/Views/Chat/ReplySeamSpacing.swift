//
//  ReplySeamSpacing.swift
//  osaurus
//
//  The gap between two rows of one long reply (see `ReplySegmenter`): what
//  the same two blocks have between them inside a single row.
//

import Foundation

extension ReplySeam {
    /// Space `NativeMarkdownView` leaves above and below a text view when it
    /// is not joined to a neighbor.
    static let textPaddingTop: CGFloat = 4
    static let textPaddingBottom: CGFloat = 8

    func gap(theme: any ThemeProtocol) -> CGFloat {
        let theme = RichTextInspectionStyle.scope(theme)
        if before.isText, after.isText {
            return RichTextInspectionStyle.blockGap(textGap, theme)
        }
        let segment = ContentSegment(id: "", kind: segmentKind, spacingBefore: after == .code ? theme.space.s14 : markdownSegmentSpacing)
        return RichTextInspectionStyle.spacing(before: segment, theme: theme)
            + (before.isText ? Self.textPaddingBottom : 0)
            + (after.isText ? Self.textPaddingTop : 0)
    }

    private var textGap: CGFloat {
        switch after {
        case let .heading(level):
            if case .heading = before { return BlockSpacing.headingAfterHeading }
            return level <= 2 ? BlockSpacing.headingH1H2AfterOther : BlockSpacing.headingH3PlusAfterOther
        case .list: return BlockSpacing.listItemAfterOther
        case .rule: return BlockSpacing.horizontalRuleAfterOther
        default: return BlockSpacing.paragraphAfterOther
        }
    }

    private var segmentKind: ContentSegment.Kind {
        switch after {
        case .code: return .codeBlock(code: "", language: nil)
        case .math: return .math(latex: "")
        case .image: return .image(url: "", altText: "")
        case .table: return .table(headers: [], rows: [])
        case .text, .heading, .list, .rule: return .textGroup([])
        }
    }
}
