// FILE: TurnAttachmentPipeline.swift
// Purpose: Normalizes picked images into payload+thumbnail and caches decoded previews.
// Layer: View Helper
// Exports: TurnAttachmentPipeline, TurnComposerImageAttachment, TurnComposerImageAttachmentState
// Depends on: SwiftUI, UIKit, CodexImageAttachment

import SwiftUI
import UIKit

struct TurnComposerImageAttachment: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var state: TurnComposerImageAttachmentState
}

enum TurnComposerImageAttachmentState: Codable, Equatable, Sendable {
    case loading
    case ready(CodexImageAttachment)
    case failed
}

enum TurnAttachmentPipeline {
    // Four attachments plus JSON and secure transport base64 fit a 16 MiB frame.
    private static let maxPayloadBytes = 1_750_000
    private static let thumbnailSide = TurnAttachmentThumbnailMetrics.side
    private static let thumbnailCompressionQuality: CGFloat = 0.6
    private static let thumbnailCache = NSCache<NSString, UIImage>()

    // Builds both payload and preview formats from raw picker data.
    nonisolated static func makeAttachment(from sourceData: Data) -> CodexImageAttachment? {
        guard let image = UIImage(data: sourceData),
              let payload = attachmentPayload(from: sourceData, image: image),
              let thumbnailBase64 = makeThumbnailBase64JPEG(from: payload.data) else {
            return nil
        }

        let payloadDataURL = "data:\(payload.mimeType);base64,\(payload.data.base64EncodedString())"
        let reference = CodexImageAttachment.historyImageReference(
            mimeType: payload.mimeType, data: payload.data, fileName: payload.mimeType == "image/png" ? "Image.png" : "Image.jpg"
        )
        return CodexImageAttachment(
            thumbnailBase64JPEG: thumbnailBase64,
            payloadDataURL: payloadDataURL,
            sourceURL: reference
        )
    }

    // Decodes/returns cached thumbnails so scrolling does not repeatedly decode base64.
    static func thumbnailImage(fromBase64 value: String) -> UIImage? {
        guard !value.isEmpty else {
            return nil
        }

        let cacheKey = value as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }

        guard let data = Data(base64Encoded: value),
              let image = UIImage(data: data) else {
            return nil
        }

        thumbnailCache.setObject(image, forKey: cacheKey)
        return image
    }

    private nonisolated static func attachmentPayload(from data: Data, image: UIImage) -> (data: Data, mimeType: String)? {
        // Rendering preserves screenshot pixels without forwarding photo metadata.
        if data.count <= maxPayloadBytes,
           max(image.size.width, image.size.height) * image.scale <= 4_096,
           data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
           let png = renderPayloadImage(from: image, maxDimension: 4_096)?.pngData(),
           png.count <= maxPayloadBytes {
            return (png, "image/png")
        }

        let encodings: [(CGFloat, CGFloat)] = [(2_800, 0.9), (2_048, 0.84), (1_600, 0.72)]
        for (dimension, quality) in encodings {
            if let jpeg = renderPayloadImage(from: image, maxDimension: dimension)?.jpegData(compressionQuality: quality),
               jpeg.count <= maxPayloadBytes {
                return (jpeg, "image/jpeg")
            }
        }
        return nil
    }

    private nonisolated static func renderPayloadImage(from image: UIImage, maxDimension: CGFloat) -> UIImage? {
        let sourceSize = image.size
        guard sourceSize.width > 0, sourceSize.height > 0 else {
            return nil
        }

        let longestSide = max(sourceSize.width, sourceSize.height)
        let scale = min(image.scale, maxDimension / longestSide)
        let targetSize = CGSize(width: max(1, floor(sourceSize.width * scale)), height: max(1, floor(sourceSize.height * scale)))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)

        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    // Produces the exact square cover thumbnail shown in composer and user bubble.
    private nonisolated static func makeThumbnailBase64JPEG(from imageData: Data) -> String? {
        guard let image = UIImage(data: imageData) else {
            return nil
        }

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: thumbnailSide, height: thumbnailSide))
        let rendered = renderer.image { _ in
            let sourceSize = image.size
            let scale = max(thumbnailSide / sourceSize.width, thumbnailSide / sourceSize.height)
            let scaledSize = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
            let origin = CGPoint(
                x: (thumbnailSide - scaledSize.width) / 2,
                y: (thumbnailSide - scaledSize.height) / 2
            )
            image.draw(in: CGRect(origin: origin, size: scaledSize))
        }

        guard let jpegData = rendered.jpegData(compressionQuality: thumbnailCompressionQuality) else {
            return nil
        }
        return jpegData.base64EncodedString()
    }
}
