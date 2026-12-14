//
//  ImageGalleryItemTests.swift
//  osaurusTests
//
//  The full-size image viewer steps through a message's or composer's
//  attachments with ← / →. Only images have a preview, so the gallery must
//  skip every other kind and keep the attachment order.
//

import Foundation
import Testing

@testable import OsaurusCore

struct ImageGalleryItemTests {

    @Test func galleryKeepsImagesInOrderAndSkipsFilesWithoutAPreview() {
        let first = Attachment.image(Data([0x01]))
        let second = Attachment.image(Data([0x02]))
        let third = Attachment.image(Data([0x03]))
        let attachments = [
            first,
            .document(filename: "notes.md", content: "# Notes", fileSize: 7),
            second,
            .audio(Data([0x10]), format: "wav"),
            .pastedContent("pasted text"),
            .video(Data([0x20]), filename: "clip.mov"),
            third,
        ]

        let items = ImageGalleryItem.items(from: attachments)

        #expect(items.map(\.id) == [first, second, third].map(\.id.uuidString))
        #expect(items.map { $0.loadData() } == [Data([0x01]), Data([0x02]), Data([0x03])])
    }

    @Test func galleryIsEmptyWithoutImages() {
        let attachments: [OsaurusCore.Attachment] = [
            .document(filename: "a.txt", content: "a", fileSize: 1),
            .pastedContent("b"),
        ]
        #expect(ImageGalleryItem.items(from: attachments).isEmpty)
    }

    @Test func steppingWrapsAtBothEnds() {
        #expect(WorkflowMediaGalleryModel.step(0, by: -1, count: 3) == 2)
        #expect(WorkflowMediaGalleryModel.step(2, by: 1, count: 3) == 0)
        #expect(WorkflowMediaGalleryModel.step(1, by: 1, count: 3) == 2)
    }
}
