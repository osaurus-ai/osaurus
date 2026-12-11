import Foundation
import XCTest
@testable import OsaurusCore

final class Ideogram46BridgeTests: XCTestCase {
    private let canonical = "ideogram-4.6"
    private var info: ImageModelInfo {
        ImageModelInfo(
            id: "Ideogram-4.6-dev-mflux-4bit",
            canonicalName: canonical,
            displayName: "Ideogram 4.6",
            kind: "imageGen",
            ready: true,
            quantizationBits: 4,
            defaultSteps: 12,
            defaultGuidance: 1,
            capabilities: ImageModelRequestPolicy.capabilities(kind: "imageGen", canonical: canonical),
            blockedReasons: [],
            totalBytes: 0,
            defaultWidth: 1024,
            defaultHeight: 1024
        )
    }

    func testCapabilitiesAndAdvisoryEstimates() {
        let caps = info.capabilities
        XCTAssertTrue(caps.textToImage && caps.imageEdit && caps.multipleSourceImages)
        XCTAssertFalse(caps.negativePrompt || caps.editNegativePrompt || caps.editStrength || caps.mask)
        XCTAssertEqual(caps.dimensionMultiple, 16)
        let policy = ImageModelRequestPolicy(canonical: canonical)
        XCTAssertTrue(policy.isIdeogram46)
        XCTAssertTrue(policy.isCFGFreeDual)
        XCTAssertTrue(policy.usesBundleParameters)
        XCTAssertFalse(policy.supportsGuidance)
        XCTAssertTrue(policy.estimatesAreAdvisory)
        XCTAssertEqual(policy.editStrength(nil), 1)
    }

    func testStampEnvelopeWithoutExtraStepOrPixelCap() throws {
        let policy = ImageModelRequestPolicy(canonical: canonical)
        try policy.validate(
            width: 4096, height: 4096, isEdit: false, guidance: 1,
            negativePrompt: "accepted and ignored", steps: 24, outputFormat: .png
        )
        try policy.validate(
            width: nil, height: nil, isEdit: true, guidance: 1,
            negativePrompt: "ignored", sourceCount: 10, steps: 12
        )
        for sourceCount in [0, 11] {
            XCTAssertThrowsError(
                try policy.validate(
                    width: nil, height: nil, isEdit: true,
                    guidance: 1, negativePrompt: nil, sourceCount: sourceCount
                )
            )
        }
        XCTAssertThrowsError(
            try policy.validate(
                width: 1000, height: 1024, isEdit: false,
                guidance: 1, negativePrompt: nil
            )
        )
        let limits = ImageHTTPParameterBuilder.limits(for: info)
        XCTAssertEqual(limits.max_dimension, 4096)
        XCTAssertEqual(limits.max_source_images, 10)
        XCTAssertEqual(limits.schedulers, ["ideogram-logit-normal"])
        XCTAssertNil(limits.max_steps)
        XCTAssertNil(limits.max_pixels)
    }

    func testComposerPreservesBundleDefaultsAndUnsizedReferences() throws {
        let settings = ImageComposerSettings(negativePrompt: "left over from another model")
        let caps = info.capabilities
        let request = try ImageComposerRequestBuilder.build(
            modelID: info.id,
            canonical: canonical,
            capabilities: caps,
            fallbackKind: "imageGen",
            prompt: "recolor the sign to bright yellow",
            sourceImages: [Data([1]), Data([2])],
            settings: settings
        )
        guard case .edit(let edit) = request else {
            return XCTFail("references must select edit")
        }
        XCTAssertNil(edit.width)
        XCTAssertNil(edit.height)
        XCTAssertNil(edit.steps)
        XCTAssertNil(edit.guidance)
        XCTAssertNil(edit.strength)
        XCTAssertNil(edit.negativePrompt)
        XCTAssertEqual(edit.sourceImages, [Data([1]), Data([2])])
        let controls = ImageComposerRequestBuilder.controls(
            capabilities: caps, fallbackKind: "imageGen", hasReferences: true
        )
        XCTAssertFalse(
            ImageComposerRequestBuilder.hasUnsupportedEditOverrides(
                controls: controls, settings: settings, canonical: canonical
            )
        )
    }

    func testHTTPBuildersAcceptNegativeAndPreserveNilEditDimensions() throws {
        let decoder = JSONDecoder()
        let generate = try decoder.decode(
            ImageGenerationRequestDTO.self,
            from: Data(#"{"prompt":"chalkboard sign","negative_prompt":"ignored","width":1024,"height":768,"steps":12}"#.utf8)
        )
        let gen = try ImageHTTPParameterBuilder.generation(generate, info: info)
        XCTAssertEqual(gen.width, 1024)
        XCTAssertEqual(gen.height, 768)
        XCTAssertEqual(gen.steps, 12)
        XCTAssertEqual(gen.negativePrompt, "ignored")

        let edit = try decoder.decode(
            ImageEditRequestDTO.self,
            from: Data(#"{"prompt":"combine","images":["a","b"],"negative_prompt":"ignored"}"#.utf8)
        )
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+nmV8AAAAASUVORK5CYII=")!
        let built = try ImageHTTPParameterBuilder.edit(edit, info: info, decodedSources: [png, png])
        XCTAssertEqual(built.sourceImages.count, 2)
        XCTAssertNil(built.width)
        XCTAssertNil(built.height)
        XCTAssertEqual(built.negativePrompt, "ignored")
    }

    @MainActor
    func testCatalogIdentityNamingAndCuratedEntries() {
        let catalog = ImageModelDownloadService.curatedCatalog
        for bits in [4, 6, 8] {
            let repoId = "OsaurusAI/Ideogram-4.6-dev-mflux-\(bits)bit"
            XCTAssertEqual(ImageModelRequestPolicy.catalogCanonical(repoId), canonical)
            let parsed = ImageModelCatalogNaming.parse(repoId)
            XCTAssertEqual(parsed.familyKey, "ideogram-4.6-dev")
            XCTAssertEqual(parsed.displayName, "Ideogram 4.6 Dev")
            XCTAssertEqual(parsed.versionLabel, "\(bits)-bit")
            XCTAssertEqual(parsed.bits, bits)
            XCTAssertTrue(
                catalog.contains { $0.repoId == repoId && !$0.isEditOnly },
                "curatedCatalog should include \(repoId) as a dual T2I+Edit model"
            )
        }
        XCTAssertEqual(ImageModelRequestPolicy.catalogCanonical("cocktailpeanut/ideogram-4-fp8"), "ideogram")
        XCTAssertEqual(ImageModelRequestPolicy.licenseLabel(canonical: canonical), "Non-commercial license")
    }
}
