import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Normalized JPEG attachment ready for inline submission.
struct MobileNormalizedImage: Equatable {
    let name: String
    let data: Data
    let width: Int
    let height: Int
}

/// User-facing validation failures when preparing photos for upload.
enum MobileImageNormalizationError: LocalizedError, Equatable {
    case unreadable
    case tooManyImages(limit: Int)
    case singleImageTooLarge(limitBytes: Int)
    case totalSizeTooLarge(limitBytes: Int)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "无法读取这张照片，请重新选择"
        case .tooManyImages(let limit):
            return "单条消息最多添加 \(limit) 张图片"
        case .singleImageTooLarge(let limitBytes):
            return "单张图片压缩后仍超过 \(MobileAttachmentFormat.byteText(limitBytes)) 上限"
        case .totalSizeTooLarge(let limitBytes):
            return "所选图片总大小超过 \(MobileAttachmentFormat.byteText(limitBytes)) 上限"
        }
    }
}

/// Downsamples and compresses outgoing photos to respect Host admission limits and mobile bandwidth.
enum MobileImageNormalizer {
    /// Conservative client ceiling so 48MP photos upload quickly over mobile networks.
    static let targetMaxDimension = 2_048
    /// Conservative client byte ceiling per photo unless the Host allows even less.
    static let targetMaxBytes = 4 * 1_024 * 1_024
    /// Descending JPEG compression steps tried before giving up on a huge image.
    static let qualitySteps: [CGFloat] = [0.82, 0.70, 0.55, 0.40]

    /// Normalizes raw image bytes (HEIC, PNG, JPEG, etc.) into an upright JPEG within `limits`.
    /// - Parameters:
    ///   - data: raw image bytes from camera or Photos picker.
    ///   - name: suggested file name; its extension is updated to `.jpg`.
    ///   - limits: Host `imageLimits` projection (or conservative fallback).
    /// - Returns: normalized upright JPEG bytes and final pixel dimensions.
    static func normalize(data: Data, name: String,
                          limits: MobileImageLimits = .fallback) throws -> MobileNormalizedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw MobileImageNormalizationError.unreadable
        }
        let maxEdge = min(targetMaxDimension, max(1, limits.maxImageDimension))
        let maxBytes = min(targetMaxBytes, max(1, limits.maxImageBytes))
        let maxPixels = max(1, limits.maxImagePixels)
        let normalizedName = jpegName(for: name)

        // First render upright within the dimension cap.
        guard var image = makeUprightImage(from: source, maxPixelSize: maxEdge) else {
            throw MobileImageNormalizationError.unreadable
        }

        // Clamp total pixel count if the Host's pixel budget is tighter than maxEdge^2.
        if image.width * image.height > maxPixels {
            let scale = sqrt(Double(maxPixels) / Double(max(1, image.width * image.height)))
            let reducedEdge = max(1, Int(floor(Double(max(image.width, image.height)) * scale)))
            guard let shrunk = makeUprightImage(from: source, maxPixelSize: reducedEdge) else {
                throw MobileImageNormalizationError.unreadable
            }
            image = shrunk
        }

        // Step down quality first, then step down edge size once if still above byte cap.
        for edgeScale in [1.0, 0.75, 0.5] {
            let candidate: CGImage
            if edgeScale == 1.0 {
                candidate = image
            } else {
                let reducedEdge = max(1, Int(floor(Double(max(image.width, image.height)) * edgeScale)))
                guard let resized = makeUprightImage(from: source, maxPixelSize: reducedEdge) else { continue }
                candidate = resized
            }
            for quality in qualitySteps {
                guard let encoded = encodeJPEG(candidate, quality: quality) else { continue }
                if encoded.count <= maxBytes {
                    return MobileNormalizedImage(name: normalizedName, data: encoded,
                                                 width: candidate.width, height: candidate.height)
                }
            }
        }
        throw MobileImageNormalizationError.singleImageTooLarge(limitBytes: maxBytes)
    }

    /// Validates adding one normalized image against per-message count and total-byte limits.
    /// - Parameters:
    ///   - existingCount: number of images already attached to the draft.
    ///   - existingBytes: total encoded bytes of images already attached to the draft.
    ///   - incomingBytes: byte size of the new image.
    ///   - limits: Host `imageLimits`.
    static func validateAddition(existingCount: Int, existingBytes: Int, incomingBytes: Int,
                                 limits: MobileImageLimits = .fallback) throws {
        if existingCount + 1 > limits.maxImagesPerMessage {
            throw MobileImageNormalizationError.tooManyImages(limit: limits.maxImagesPerMessage)
        }
        if incomingBytes > limits.maxImageBytes {
            throw MobileImageNormalizationError.singleImageTooLarge(limitBytes: limits.maxImageBytes)
        }
        if existingBytes + incomingBytes > limits.maxMessageImageBytes {
            throw MobileImageNormalizationError.totalSizeTooLarge(limitBytes: limits.maxMessageImageBytes)
        }
    }

    /// Validates all image attachments in a draft right before submission.
    /// - Parameters:
    ///   - attachments: draft attachments about to be sent.
    ///   - limits: Host `imageLimits`.
    static func validateBatch(_ attachments: [MobileDraftAttachment],
                              limits: MobileImageLimits = .fallback) throws {
        let images = attachments.filter(\.image)
        if images.count > limits.maxImagesPerMessage {
            throw MobileImageNormalizationError.tooManyImages(limit: limits.maxImagesPerMessage)
        }
        var total = 0
        for item in images {
            if item.data.count > limits.maxImageBytes {
                throw MobileImageNormalizationError.singleImageTooLarge(limitBytes: limits.maxImageBytes)
            }
            total += item.data.count
        }
        if total > limits.maxMessageImageBytes {
            throw MobileImageNormalizationError.totalSizeTooLarge(limitBytes: limits.maxMessageImageBytes)
        }
    }

    /// Ensures the outgoing attachment name ends with `.jpg`.
    /// - Parameter name: raw or user-provided filename.
    /// - Returns: sanitized filename ending with `.jpg`.
    static func jpegName(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "照片.jpg" }
        let ns = trimmed as NSString
        let ext = ns.pathExtension.lowercased()
        if ext == "jpg" || ext == "jpeg" { return trimmed }
        let stem = ext.isEmpty ? trimmed : ns.deletingPathExtension
        return "\(stem.isEmpty ? "照片" : stem).jpg"
    }

    private static func makeUprightImage(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
