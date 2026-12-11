import Testing
import Foundation
import ImageIO
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers
@testable import Pulshade

/// Photos and videos picked from the library for a chat leave the phone with nothing but the picture: no location,
/// camera, times or captions, whatever the picker handed over.
struct PickedMediaMetadataTests {
    /// A photo file as a camera writes it: stored sideways (wider than tall) with a tag to turn it upright, and
    /// carrying a location, the phone's make and model, times and a caption.
    private func cameraPhoto(width: Int, height: Int) throws -> Data {
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6, // turn 90° to stand upright, as an iPhone photo
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 51.5072, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 0.1276, kCGImagePropertyGPSLongitudeRef: "W"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 16 Pro Max",
                                             kCGImagePropertyTIFFSoftware: "27.2", kCGImagePropertyTIFFDateTime: "2026:12:10 09:00:00"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:10 09:00:00",
                                             kCGImagePropertyExifLensModel: "Main camera",
                                             kCGImagePropertyExifUserComment: "at home"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "at home"],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    @Test func aPickedPhotoFileComesOutUprightSmallerAndBare() throws {
        let original = try cameraPhoto(width: 400, height: 300)
        let source = try #require(CGImageSourceCreateWithData(original as CFData, nil))
        let before = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(before[kCGImagePropertyGPSDictionary] != nil, "The test photo starts out with a location")

        let cleaned = try #require(cleanJPEG(fromFile: original, maxSide: 200))
        let after = try properties(cleaned)
        #expect(after[kCGImagePropertyGPSDictionary] == nil, "no location")
        #expect(after[kCGImagePropertyIPTCDictionary] == nil, "no caption")
        let tiff = after[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFDateTime] {
            #expect(tiff[key] == nil, "TIFF \(key) survived")
        }
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifLensModel, kCGImagePropertyExifUserComment] {
            #expect(exif[key] == nil, "Exif \(key) survived")
        }
        // Turned upright (taller than wide) and no bigger than asked, with no rotation tag left to apply twice.
        #expect(after[kCGImagePropertyPixelWidth] as? Int == 150)
        #expect(after[kCGImagePropertyPixelHeight] as? Int == 200)
        #expect((after[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        let raw = String(decoding: cleaned, as: UTF8.self)
        for word in ["iPhone", "Apple", "2026", "at home"] { #expect(!raw.contains(word), "\(word) survived") }
    }

    @Test func aSmallPhotoIsNotBlownUp() throws {
        let small = try cameraPhoto(width: 80, height: 60)
        let cleaned = try #require(cleanJPEG(fromFile: small, maxSide: 1600))
        let after = try properties(cleaned)
        #expect(after[kCGImagePropertyPixelWidth] as? Int == 60)
        #expect(after[kCGImagePropertyPixelHeight] as? Int == 80)
    }

    @Test func somethingThatIsNotAPictureGivesNothing() {
        #expect(cleanJPEG(fromFile: Data("not a picture".utf8), maxSide: 1600) == nil)
    }

    /// A one-second clip tagged the way the Camera app tags one: where it was filmed, on what, and when.
    private func taggedClip() async throws -> Data {
        let dir = testDirectory("tagged-clip")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("clip.mov")
        let (w, h, fps) = (320, 240, 15)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        func item(_ key: AVMetadataKey, _ value: String) -> AVMutableMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key.rawValue as NSString
            item.value = value as NSString
            return item
        }
        writer.metadata = [
            item(.quickTimeMetadataKeyLocationISO6709, "+51.5072-000.1276+011.000/"),
            item(.quickTimeMetadataKeyMake, "Apple"),
            item(.quickTimeMetadataKeyModel, "iPhone 16 Pro Max"),
            item(.quickTimeMetadataKeySoftware, "27.2"),
            item(.quickTimeMetadataKeyCreationDate, "2026-12-10T09:00:00+0000"),
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for n in 0..<fps {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer)
            let b = try #require(buffer)
            CVPixelBufferLockBaseAddress(b, [])
            memset(CVPixelBufferGetBaseAddress(b), Int32(40 + n * 8), CVPixelBufferGetDataSize(b))
            CVPixelBufferUnlockBaseAddress(b, [])
            adaptor.append(b, withPresentationTime: CMTime(value: Int64(n), timescale: Int32(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? StoryVideoError.unreadable }
        return try Data(contentsOf: url)
    }

    @Test func aPickedVideoLosesItsLocationAndCameraDetails() async throws {
        let original = try await taggedClip()
        #expect(original.range(of: Data("+51.5072".utf8)) != nil, "The test clip starts out with a location")

        let made = try #require(await ChatVideo.prepare(MemoryClip(original)))
        for word in ["+51.5072", "ISO6709", "iPhone", "Apple", "2026-12-10", "com.apple.quicktime"] {
            #expect(made.clip.range(of: Data(word.utf8)) == nil, "\(word) survived")
        }
        let asset = MemoryClip(made.clip).makeAsset()
        let metadata = try await asset.load(.metadata)
        #expect(metadata.isEmpty, "the sent clip carries no metadata at all")
        #expect(made.seconds > 0.5, "it still plays")
    }
}
