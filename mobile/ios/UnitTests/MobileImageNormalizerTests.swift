import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class MobileImageNormalizerTests: XCTestCase {
    private func makePNG(width: Int, height: Int) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: colorSpace,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    func testDownsamplesOversizedImageAndNormalizesFilenameToJPEG() throws {
        let big = makePNG(width: 3_000, height: 1_500)
        let limits = MobileImageLimits(maxImageBytes: 4 * 1_024 * 1_024, maxImagesPerMessage: 5,
                                       maxMessageImageBytes: 20 * 1_024 * 1_024,
                                       maxImagePixels: 16_000_000, maxImageDimension: 1_024)
        let result = try MobileImageNormalizer.normalize(data: big, name: "screenshot.HEIC", limits: limits)
        XCTAssertEqual(result.name, "screenshot.jpg")
        XCTAssertLessThanOrEqual(max(result.width, result.height), 1_024)
        XCTAssertEqual(result.width, result.height * 2)
        XCTAssertFalse(result.data.isEmpty)
    }

    func testRejectsUnreadableBytesAndEnforcesCountAndTotalByteLimits() throws {
        XCTAssertThrowsError(try MobileImageNormalizer.normalize(data: Data([1, 2, 3]), name: "bad.png")) { error in
            XCTAssertEqual(error as? MobileImageNormalizationError, .unreadable)
        }
        let limits = MobileImageLimits(maxImageBytes: 1_000, maxImagesPerMessage: 2,
                                       maxMessageImageBytes: 1_500,
                                       maxImagePixels: 1_000_000, maxImageDimension: 1_024)
        XCTAssertThrowsError(try MobileImageNormalizer.validateAddition(existingCount: 2, existingBytes: 200,
                                                                        incomingBytes: 100, limits: limits)) { error in
            XCTAssertEqual(error as? MobileImageNormalizationError, .tooManyImages(limit: 2))
        }
        XCTAssertThrowsError(try MobileImageNormalizer.validateAddition(existingCount: 1, existingBytes: 1_000,
                                                                        incomingBytes: 600, limits: limits)) { error in
            XCTAssertEqual(error as? MobileImageNormalizationError, .totalSizeTooLarge(limitBytes: 1_500))
        }
        let batch = [
            MobileDraftAttachment(name: "a.jpg", data: Data(repeating: 1, count: 900), image: true),
            MobileDraftAttachment(name: "b.jpg", data: Data(repeating: 2, count: 900), image: true),
        ]
        XCTAssertThrowsError(try MobileImageNormalizer.validateBatch(batch, limits: limits)) { error in
            XCTAssertEqual(error as? MobileImageNormalizationError, .totalSizeTooLarge(limitBytes: 1_500))
        }
    }

    func testJpegNameHandlesEmptyExistingAndOtherExtensions() {
        XCTAssertEqual(MobileImageNormalizer.jpegName(for: ""), "照片.jpg")
        XCTAssertEqual(MobileImageNormalizer.jpegName(for: "photo.JPEG"), "photo.JPEG")
        XCTAssertEqual(MobileImageNormalizer.jpegName(for: "IMG_001.HEIC"), "IMG_001.jpg")
        XCTAssertEqual(MobileImageNormalizer.jpegName(for: "camera"), "camera.jpg")
    }
}
