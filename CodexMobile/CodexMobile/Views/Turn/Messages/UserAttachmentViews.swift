// FILE: UserAttachmentViews.swift
// Purpose: Renders user image attachments in timeline rows and resolves preview images.
// Layer: Turn UI component
// Exports: UserAttachmentStrip, AttachmentPreviewImageResolver
// Depends on: Foundation, SwiftUI, UIKit, CodexImageAttachment, HapticFeedback

import Foundation
import SwiftUI
import UIKit

@MainActor
private enum UserAttachmentThumbnailCache {
    private static let cache = NSCache<NSString, UIImage>()

    static func image(for attachment: CodexImageAttachment) -> UIImage? {
        guard !attachment.thumbnailBase64JPEG.isEmpty else {
            return nil
        }

        let key = cacheKey(for: attachment)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }

        guard let data = Data(base64Encoded: attachment.thumbnailBase64JPEG),
              let image = UIImage(data: data) else {
            return nil
        }
        cache.setObject(image, forKey: key as NSString)
        return image
    }

    // Thumbnail decoding used to happen from the SwiftUI body on every row redraw.
    private static func cacheKey(for attachment: CodexImageAttachment) -> String {
        "\(attachment.id)|\(attachment.thumbnailContentFingerprint.cacheKey)"
    }
}

struct TimelineImageThumbnail: View {
    let image: UIImage?
    var side: CGFloat = TurnAttachmentThumbnailMetrics.side

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TurnAttachmentThumbnailMetrics.cornerRadius)
        ZStack {
            shape.fill(Color(.secondarySystemFill))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                RemodexIcon.image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color(.separator).opacity(0.6)) }
        .contentShape(shape)
    }
}

struct UserAttachmentStrip: View {
    let attachments: [CodexImageAttachment]
    let threadId: String
    let messageId: String
    var historyItemId: String? = nil
    var currentWorkingDirectory: String? = nil
    var alignment: HorizontalAlignment = .trailing

    @Environment(CodexService.self) private var codex
    @State private var preview: AttachmentPreview?
    @State private var recoveringAttachmentId: String?
    @State private var isPreviewUnavailable = false
    @State private var previewErrorText = ""

    private enum AttachmentPreview: Identifiable {
        case inline(PreviewImagePayload)
        case remote(AssistantMarkdownImageReference)

        var id: String {
            switch self {
            case .inline(let payload): payload.id
            case .remote(let reference): reference.id
            }
        }
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            ForEach(attachments) { attachment in
                if !attachment.hasFullResolutionPayload,
                   let reference = Self.workspaceReference(
                       for: attachment, cwd: currentWorkingDirectory, historyThreadId: threadId, historyItemId: historyItemId
                   ) {
                    AssistantMarkdownImagePreviewButton(
                        reference: reference,
                        currentWorkingDirectory: currentWorkingDirectory,
                        thumbnail: UserAttachmentThumbnailCache.image(for: attachment),
                        prefersOriginal: true
                    )
                } else {
                    attachmentButton(attachment)
                }
            }
        }
        .fullScreenCover(item: $preview) { request in
            switch request {
            case .inline(let payload):
                ZoomableImagePreviewScreen(payload: payload, onDismiss: { preview = nil })
            case .remote(let reference):
                AssistantWorkspaceImagePreviewScreen(
                    reference: reference,
                    currentWorkingDirectory: currentWorkingDirectory,
                    prefersOriginal: true,
                    onDismiss: { preview = nil }
                )
            }
        }
        .alert("Image unavailable", isPresented: $isPreviewUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(previewErrorText)
        }
    }

    private func attachmentButton(_ attachment: CodexImageAttachment) -> some View {
        let fileName = attachment.displayFileName ?? String(localized: "Image")
        return Button {
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            if presentAttachment(attachment, historyItemId: historyItemId) { return }
            Task { await recoverAttachment(attachment) }
        } label: {
            TimelineImageThumbnail(image: UserAttachmentThumbnailCache.image(for: attachment))
                .overlay {
                    if recoveringAttachmentId == attachment.id {
                        ProgressView()
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(fileName)
    }

    private func presentAttachment(_ attachment: CodexImageAttachment, historyItemId: String?) -> Bool {
        if let image = AttachmentPreviewImageResolver.resolve(attachment) {
            preview = .inline(PreviewImagePayload(image: image, title: attachment.displayFileName ?? String(localized: "Image")))
        } else if let reference = Self.workspaceReference(
            for: attachment, cwd: currentWorkingDirectory, historyThreadId: threadId, historyItemId: historyItemId
        ) {
            preview = .remote(reference)
        } else {
            return false
        }
        return true
    }

    private func recoverAttachment(_ attachment: CodexImageAttachment) async {
        guard recoveringAttachmentId == nil else { return }
        recoveringAttachmentId = attachment.id
        defer { recoveringAttachmentId = nil }
        if codex.isConnected {
            _ = try? await codex.loadThreadHistoryIfNeeded(threadId: threadId, forceRefresh: true)
            if let message = codex.messages(for: threadId).first(where: { $0.id == messageId }),
               let refreshed = message.attachments.first(where: { $0.id == attachment.id }),
               presentAttachment(refreshed, historyItemId: message.itemId) {
                return
            }
        }
        previewErrorText = String(localized: "No preview data is available for this attachment.")
        isPreviewUnavailable = true
    }

    static func workspaceReference(
        for attachment: CodexImageAttachment,
        cwd: String?,
        historyThreadId: String? = nil,
        historyItemId: String? = nil
    ) -> AssistantMarkdownImageReference? {
        guard let path = attachment.workspaceImagePath else { return nil }
        let reference = AssistantMarkdownImageReference(
            path: path, altText: "", occurrenceIndex: 0, historyThreadId: historyThreadId, historyItemId: historyItemId
        )
        return reference.canPreview(currentWorkingDirectory: cwd) ? reference : nil
    }
}

@MainActor
enum AttachmentPreviewImageResolver {
    // A timeline thumbnail is too small to use as a fullscreen image.
    static func resolve(_ attachment: CodexImageAttachment) -> UIImage? {
        if let payloadDataURL = attachment.payloadDataURL,
           let imageData = decodeImageDataFromDataURL(payloadDataURL),
           let image = UIImage(data: imageData) {
            return image
        }

        return nil
    }

    private static func decodeImageDataFromDataURL(_ dataURL: String) -> Data? {
        guard let commaIndex = dataURL.firstIndex(of: ",") else {
            return nil
        }

        let metadata = dataURL[..<commaIndex].lowercased()
        guard metadata.hasPrefix("data:image"),
              metadata.contains(";base64") else {
            return nil
        }

        let payloadStart = dataURL.index(after: commaIndex)
        return Data(base64Encoded: String(dataURL[payloadStart...]))
    }
}
