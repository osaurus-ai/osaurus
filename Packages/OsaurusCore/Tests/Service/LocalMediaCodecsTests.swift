//
//  LocalMediaCodecsTests.swift
//  OsaurusCoreTests
//
//  End-to-end unit tests for all 5 pure Apple-framework codecs in
//  `LocalMediaCodecs`: image downscaling, image transcoding, PCM->WAV
//  encoding, PNG+WAV->MP4 H.264/AAC muxing, and video frame extraction.
//

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import OsaurusCore

struct LocalMediaCodecsTests {

    // MARK: - Synthetic Fixture Helpers

    private func makeSyntheticPNG(
        width: Int,
        height: Int,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat,
        alpha: CGFloat = 1.0
    ) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(red: red, green: green, blue: blue, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Paint a high-contrast quadrant so codecs exercise non-flat content.
        context.setFillColor(red: 1.0 - red, green: 1.0 - green, blue: 1.0 - blue, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: max(1, width / 2), height: max(1, height / 2)))

        let cgImage = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, cgImage, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func imageDimensions(of data: Data) throws -> (width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height)
    }

    private func sampleCornerRGB(of data: Data) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel: [UInt8] = [0, 0, 0, 0]
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        // Sample the bottom-right quadrant (painted with the frame's base RGB color).
        let cropRect = CGRect(x: image.width - 4, y: 0, width: 4, height: 4)
        let cropped = try #require(image.cropping(to: cropRect))
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2])
    }

    private func makeSineWaveSamples(
        frequencyHz: Double = 440.0,
        durationSeconds: Double = 0.5,
        sampleRate: Int = 16_000,
        channels: Int = 1
    ) -> [Float] {
        let frameCount = Int((durationSeconds * Double(sampleRate)).rounded())
        var samples: [Float] = []
        samples.reserveCapacity(frameCount * channels)
        for frame in 0 ..< frameCount {
            let phase = 2.0 * Double.pi * frequencyHz * Double(frame) / Double(sampleRate)
            let value = Float(0.5 * sin(phase))
            for ch in 0 ..< channels {
                samples.append(ch == 0 ? value : -value)
            }
        }
        return samples
    }

    private func makeFloat32StereoWAV(
        durationSeconds: Double = 0.5,
        sampleRate: Int = 24_000,
        includeListChunk: Bool = false
    ) -> Data {
        let channels = 2
        let samples = makeSineWaveSamples(
            frequencyHz: 330.0,
            durationSeconds: durationSeconds,
            sampleRate: sampleRate,
            channels: channels
        )
        let bytesPerSample = 4
        let blockAlign = UInt16(channels * bytesPerSample)
        let byteRate = UInt32(sampleRate * Int(blockAlign))
        let dataByteCount = UInt32(samples.count * bytesPerSample)

        var listChunk = Data()
        if includeListChunk {
            let payload = Data("INFO".utf8)
            listChunk.append(contentsOf: "LIST".utf8)
            var sizeLE = UInt32(payload.count).littleEndian
            Swift.withUnsafeBytes(of: &sizeLE) { listChunk.append(contentsOf: $0) }
            listChunk.append(payload)
        }

        let riffSize = UInt32(36 + listChunk.count + Int(dataByteCount))
        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(&wav, riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(&wav, UInt32(16))
        appendLE(&wav, UInt16(3)) // WAVE_FORMAT_IEEE_FLOAT
        appendLE(&wav, UInt16(channels))
        appendLE(&wav, UInt32(sampleRate))
        appendLE(&wav, byteRate)
        appendLE(&wav, blockAlign)
        appendLE(&wav, UInt16(32))
        wav.append(listChunk)
        wav.append(contentsOf: "data".utf8)
        appendLE(&wav, dataByteCount)

        for sample in samples {
            var bits = sample.bitPattern.littleEndian
            Swift.withUnsafeBytes(of: &bits) { wav.append(contentsOf: $0) }
        }
        return wav
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalMediaCodecsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Image Downscaling Tests

    @Test func downscaleFits2048x1024Into1024x1024AndNeverUpscales256x128() throws {
        let largePNG = try makeSyntheticPNG(width: 2048, height: 1024, red: 0.2, green: 0.6, blue: 0.9)
        let downscaled = try LocalMediaCodecs.downscaleImageData(
            largePNG,
            maxSize: CGSize(width: 1024, height: 1024)
        )
        #expect(downscaled.mimeType == "image/png")
        let downscaledDims = try imageDimensions(of: downscaled.bytes)
        #expect(downscaledDims.width == 1024)
        #expect(downscaledDims.height == 512)

        // Non-square maxSize also respects the tightest axis.
        let rectangularDownscaled = try LocalMediaCodecs.downscaleImageData(
            largePNG,
            maxSize: CGSize(width: 1024, height: 256)
        )
        let rectDims = try imageDimensions(of: rectangularDownscaled.bytes)
        #expect(rectDims.width == 512)
        #expect(rectDims.height == 256)

        // Small image must never be upscaled.
        let smallPNG = try makeSyntheticPNG(width: 256, height: 128, red: 0.8, green: 0.3, blue: 0.4)
        let untouched = try LocalMediaCodecs.downscaleImageData(
            smallPNG,
            maxSize: CGSize(width: 1024, height: 1024)
        )
        #expect(untouched.mimeType == "image/png")
        let untouchedDims = try imageDimensions(of: untouched.bytes)
        #expect(untouchedDims.width == 256)
        #expect(untouchedDims.height == 128)
        #expect(untouched.bytes == smallPNG)

        // JPEG inputs preserve JPEG mime type when downscaled.
        let largeJPEG = try LocalMediaCodecs.transcodeImage(pngData: largePNG, format: .jpeg)
        let downscaledJPEG = try LocalMediaCodecs.downscaleImageData(
            largeJPEG,
            maxSize: CGSize(width: 1024, height: 1024)
        )
        #expect(downscaledJPEG.mimeType == "image/jpeg")
        let jpegDims = try imageDimensions(of: downscaledJPEG.bytes)
        #expect(jpegDims.width == 1024)
        #expect(jpegDims.height == 512)

        // Corrupt bytes throw cleanly.
        #expect(throws: LocalMediaCodecError.self) {
            _ = try LocalMediaCodecs.downscaleImageData(Data("not-an-image".utf8))
        }

        // EXIF 90-degree rotation (orientation 6) swaps axes before fitting inside maxSize.
        let source = try #require(CGImageSourceCreateWithData(largePNG as CFData, nil))
        let rawCG = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let rotatedOut = NSMutableData()
        let rotatedDest = try #require(
            CGImageDestinationCreateWithData(rotatedOut, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(
            rotatedDest,
            rawCG,
            [kCGImagePropertyOrientation: 6] as CFDictionary
        )
        #expect(CGImageDestinationFinalize(rotatedDest))
        let orientedDownscaled = try LocalMediaCodecs.downscaleImageData(
            rotatedOut as Data,
            maxSize: CGSize(width: 1024, height: 1024)
        )
        let orientedDims = try imageDimensions(of: orientedDownscaled.bytes)
        #expect(orientedDims.width == 512)
        #expect(orientedDims.height == 1024)
    }

    // MARK: - 2. Image Output Transcoding Tests

    @Test func transcodePNGToPNGJPEGAndWebP() throws {
        let sourcePNG = try makeSyntheticPNG(
            width: 320,
            height: 180,
            red: 0.9,
            green: 0.4,
            blue: 0.1,
            alpha: 0.75
        )

        // PNG passthrough is zero-copy / byte-identical.
        let passthrough = try LocalMediaCodecs.transcodeImage(pngData: sourcePNG, format: .png)
        #expect(passthrough == sourcePNG)

        // JPEG output starts with FF D8 FF magic bytes and decodes back to exact dimensions.
        let jpeg = try LocalMediaCodecs.transcodeImage(
            pngData: sourcePNG,
            format: .jpeg,
            jpegQuality: 0.92
        )
        #expect(jpeg.count >= 3)
        #expect(jpeg[0] == 0xFF)
        #expect(jpeg[1] == 0xD8)
        #expect(jpeg[2] == 0xFF)
        let jpegDims = try imageDimensions(of: jpeg)
        #expect(jpegDims.width == 320)
        #expect(jpegDims.height == 180)

        // WebP either produces a valid RIFF...WEBP image or throws unsupportedImageFormat cleanly.
        do {
            let webp = try LocalMediaCodecs.transcodeImage(pngData: sourcePNG, format: .webp)
            #expect(webp.count >= 12)
            #expect(String(data: webp[0 ..< 4], encoding: .ascii) == "RIFF")
            #expect(String(data: webp[8 ..< 12], encoding: .ascii) == "WEBP")
            let webpDims = try imageDimensions(of: webp)
            #expect(webpDims.width == 320)
            #expect(webpDims.height == 180)
        } catch let error as LocalMediaCodecError {
            if case .unsupportedImageFormat = error {
                // Clean expected error when host ImageIO lacks WebP encoding.
            } else {
                Issue.record("Unexpected LocalMediaCodecError for WebP: \(error)")
            }
        }
    }

    // MARK: - 3. Float32 PCM -> RIFF/WAVE Encoding Tests

    @Test func encodePCMToWAVProducesValidHeaderExactLengthAndClamping() throws {
        let sampleRate = 16_000
        let sine = makeSineWaveSamples(durationSeconds: 0.5, sampleRate: sampleRate, channels: 1)
        let wav = LocalMediaCodecs.encodePCMToWAV(samples: sine, sampleRate: sampleRate, channels: 1)

        #expect(wav.count == 44 + sine.count * 2)
        #expect(String(data: wav[0 ..< 4], encoding: .ascii) == "RIFF")
        #expect(readUInt32LE(wav, at: 4) == UInt32(36 + sine.count * 2))
        #expect(String(data: wav[8 ..< 12], encoding: .ascii) == "WAVE")
        #expect(String(data: wav[12 ..< 16], encoding: .ascii) == "fmt ")
        #expect(readUInt32LE(wav, at: 16) == 16)
        #expect(readUInt16LE(wav, at: 20) == 1) // PCM
        #expect(readUInt16LE(wav, at: 22) == 1) // mono
        #expect(readUInt32LE(wav, at: 24) == UInt32(sampleRate))
        #expect(readUInt32LE(wav, at: 28) == UInt32(sampleRate * 2)) // byte rate
        #expect(readUInt16LE(wav, at: 32) == 2) // block align
        #expect(readUInt16LE(wav, at: 34) == 16) // bits per sample
        #expect(String(data: wav[36 ..< 40], encoding: .ascii) == "data")
        #expect(readUInt32LE(wav, at: 40) == UInt32(sine.count * 2))

        // Verify extreme values and NaN clamp cleanly without overflow.
        let edgeSamples: [Float] = [-2.5, -1.0, 0.0, 1.0, 3.0, .nan]
        let edgeWAV = LocalMediaCodecs.encodePCMToWAV(
            samples: edgeSamples,
            sampleRate: 24_000,
            channels: 2
        )
        #expect(edgeWAV.count == 44 + edgeSamples.count * 2)
        #expect(readUInt16LE(edgeWAV, at: 22) == 2) // stereo
        #expect(readUInt16LE(edgeWAV, at: 32) == 4) // block align = 2ch * 2B

        let decodedInt16: [Int16] = (0 ..< edgeSamples.count).map { idx in
            Int16(bitPattern: readUInt16LE(edgeWAV, at: 44 + idx * 2))
        }
        #expect(decodedInt16 == [-Int16.max, -Int16.max, 0, Int16.max, Int16.max, 0])
    }

    // MARK: - 4 & 5. MP4 Muxing (+ WAV Audio) & Video Frame Extraction Round-Trip Tests

    @Test func muxFramesWithWAVToMP4AndExtractFramesBack() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create 8 distinct synthetic 64x64 PNG frames (0.5s at 16 fps).
        let frames: [Data] = try (0 ..< 8).map { index in
            let progress = CGFloat(index) / 7.0
            return try makeSyntheticPNG(
                width: 64,
                height: 64,
                red: progress,
                green: 1.0 - progress,
                blue: 0.5
            )
        }

        // Create 0.5s 16kHz mono WAV audio via encodePCMToWAV.
        let sineSamples = makeSineWaveSamples(frequencyHz: 440.0, durationSeconds: 0.5, sampleRate: 16_000)
        let audioWAV = LocalMediaCodecs.encodePCMToWAV(samples: sineSamples, sampleRate: 16_000, channels: 1)

        let mp4URL = tempDir.appendingPathComponent("roundtrip_av.mp4")
        let writtenURL = try await LocalMediaCodecs.muxFramesToMP4(
            framesPNG: frames,
            fps: 16.0,
            audioWAV: audioWAV,
            outputURL: mp4URL
        )
        #expect(writtenURL == mp4URL)
        #expect(FileManager.default.fileExists(atPath: mp4URL.path))

        let fileSize = try FileManager.default.attributesOfItem(atPath: mp4URL.path)[.size] as? Int ?? 0
        #expect(fileSize > 0)

        // Verify the muxed MP4 is playable and contains both H.264 video and AAC audio tracks.
        let asset = AVURLAsset(url: mp4URL)
        let isPlayable = try await asset.load(.isPlayable)
        #expect(isPlayable)

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)

        let naturalSize = try await videoTracks[0].load(.naturalSize)
        #expect(Int(naturalSize.width) == 64)
        #expect(Int(naturalSize.height) == 64)

        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        #expect(duration > 0.35 && duration < 0.75)

        // Extract sampled frames back out of the muxed MP4 (without upscaling 64x64).
        let extracted = try await LocalMediaCodecs.extractVideoFrames(
            from: mp4URL,
            targetFPS: 8.0,
            maxFrames: 16,
            maxSize: CGSize(width: 768, height: 768)
        )
        #expect(extracted.count == 4)

        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        for frame in extracted {
            #expect(frame.mimeType == "image/png")
            #expect(Array(frame.bytes.prefix(8)) == pngSignature)
            let dims = try imageDimensions(of: frame.bytes)
            #expect(dims.width == 64)
            #expect(dims.height == 64)
        }

        // Verify temporal progression across extracted frames (frame 0 is green-heavy, last is red-heavy).
        let firstColor = try sampleCornerRGB(of: extracted.first!.bytes)
        let lastColor = try sampleCornerRGB(of: extracted.last!.bytes)
        #expect(firstColor.g > firstColor.r)
        #expect(lastColor.r > lastColor.g)

        // Also verify frame extraction downscales when maxSize is smaller than the video.
        let downscaledFrames = try await LocalMediaCodecs.extractVideoFrames(
            from: mp4URL,
            targetFPS: 4.0,
            maxFrames: 8,
            maxSize: CGSize(width: 32, height: 32)
        )
        #expect(downscaledFrames.count == 2)
        for frame in downscaledFrames {
            let dims = try imageDimensions(of: frame.bytes)
            #expect(dims.width == 32)
            #expect(dims.height == 32)
        }
    }

    @Test func muxVideoOnlyAndFloat32StereoWAVWithExtraChunks() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let frames: [Data] = try (0 ..< 4).map { idx in
            try makeSyntheticPNG(
                width: 64,
                height: 64,
                red: 0.2 * CGFloat(idx + 1),
                green: 0.3,
                blue: 0.7
            )
        }

        // 1. Video-only MP4 (audioWAV == nil)
        let videoOnlyURL = tempDir.appendingPathComponent("video_only.mp4")
        _ = try await LocalMediaCodecs.muxFramesToMP4(
            framesPNG: frames,
            fps: 8.0,
            audioWAV: nil,
            outputURL: videoOnlyURL
        )
        let videoOnlyAsset = AVURLAsset(url: videoOnlyURL)
        #expect(try await videoOnlyAsset.load(.isPlayable))
        #expect(try await videoOnlyAsset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await videoOnlyAsset.loadTracks(withMediaType: .audio).isEmpty)

        // 2. Float32 stereo WAV with a LIST chunk preceding `data`
        let float32WAV = makeFloat32StereoWAV(
            durationSeconds: 0.5,
            sampleRate: 24_000,
            includeListChunk: true
        )
        let floatAVURL = tempDir.appendingPathComponent("float32_stereo_av.mp4")
        _ = try await LocalMediaCodecs.muxFramesToMP4(
            framesPNG: frames,
            fps: 8.0,
            audioWAV: float32WAV,
            outputURL: floatAVURL
        )
        let floatAsset = AVURLAsset(url: floatAVURL)
        #expect(try await floatAsset.load(.isPlayable))
        #expect(try await floatAsset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await floatAsset.loadTracks(withMediaType: .audio).count == 1)

        // Default-parameter extractVideoFrames reads at least 1 frame cleanly.
        let defaultExtracted = try await LocalMediaCodecs.extractVideoFrames(from: floatAVURL)
        #expect(!defaultExtracted.isEmpty)
    }
}
