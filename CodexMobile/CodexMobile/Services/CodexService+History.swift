// FILE: CodexService+History.swift
// Purpose: Parses thread/read history payloads into normalized timeline messages.
// Layer: Service
// Exports: CodexService history parsing helpers
// Depends on: CodexMessage, CryptoKit, JSONValue

import CryptoKit
import Foundation
import UIKit

struct UserMessageSemanticKey: Equatable {
    let text: String
    let skillMentions: Set<String>
    let pluginMentions: Set<String>

    var hasMentions: Bool {
        !skillMentions.isEmpty || !pluginMentions.isEmpty
    }
}

fileprivate struct CanonicalAssistantTurnKey: Hashable {
    let threadId: String
    let turnId: String
}

fileprivate nonisolated struct HistoryFileChangeIdentity: Hashable {
    let threadId: String
    let turnId: String
    let itemId: String
}

fileprivate struct CanonicalAssistantSourceKey: Hashable {
    let threadId: String
    let turnId: String
    let sourceItemKey: String
    let text: String
}

fileprivate struct CanonicalAssistantTurnTextKey: Hashable {
    let threadId: String
    let turnId: String
    let text: String
}

extension CodexService {
    nonisolated static func shouldPreferRecentHistoryWindow(
        existingCount: Int,
        historyCount: Int,
        windowSize: Int = 160
    ) -> Bool {
        let normalizedWindowSize = max(1, windowSize)
        guard existingCount > normalizedWindowSize,
              historyCount > normalizedWindowSize else {
            return false
        }

        // Only trust the local prefix when it is already deep enough to cover the
        // server prefix we are about to skip. Otherwise fall back to canonical merge.
        return existingCount >= (historyCount - normalizedWindowSize)
    }

    // Runs history reconciliation off the main actor and cancels the worker if the caller goes away.
    func mergeHistoryMessagesOffMainActor(
        existing: [CodexMessage],
        history: [CodexMessage],
        activeThreadIDs: Set<String>,
        activeTurnIDs: Set<String>,
        runningThreadIDs: Set<String>,
        preferRecentWindow: Bool
    ) async throws -> [CodexMessage] {
        let threadId = existing.first?.threadId ?? history.first?.threadId
        let allowsAsyncUserInput = threadId.map { !usesOpenCodeRuntime(threadId: $0) } ?? true
        let mergeTask = Task.detached(priority: .userInitiated) { () throws -> [CodexMessage] in
            if preferRecentWindow {
                return try Self.mergeRecentHistoryWindow(
                    existing,
                    history,
                    activeThreadIDs: activeThreadIDs,
                    activeTurnIDs: activeTurnIDs,
                    runningThreadIDs: runningThreadIDs,
                    windowSize: 160,
                    allowsAsyncUserInput: allowsAsyncUserInput
                )
            }

            return try Self.mergeHistoryMessages(
                existing,
                history,
                activeThreadIDs: activeThreadIDs,
                activeTurnIDs: activeTurnIDs,
                runningThreadIDs: runningThreadIDs,
                allowsAsyncUserInput: allowsAsyncUserInput
            )
        }

        return try await withTaskCancellationHandler {
            try await mergeTask.value
        } onCancel: {
            mergeTask.cancel()
        }
    }

    // Decodes app-server turn arrays into a chronological message timeline.
    func decodeMessagesFromThreadRead(threadId: String, threadObject: [String: JSONValue]) -> [CodexMessage] {
        let baseDate = decodeHistoryBaseDate(from: threadObject, threadId: threadId)
        let threadTimeZoneIdentifier = decodeHistoryTimeZoneIdentifier(from: threadObject)
        let turns = threadObject["turns"]?.arrayValue ?? []

        var offset: TimeInterval = 0
        var result: [CodexMessage] = []

        for turnValue in turns {
            guard let turnObject = turnValue.objectValue else { continue }
            let turnID = historyTurnID(from: turnObject)
            let turnTimestamp = decodeHistoryTimestamp(from: turnObject)
            let turnTimeZoneIdentifier = decodeHistoryTimeZoneIdentifier(from: turnObject)
                ?? threadTimeZoneIdentifier
            let turnCompleted = historyTurnTerminalState(turnObject) == .completed
            let items = turnObject["items"]?.arrayValue ?? []

            for itemValue in items {
                guard let itemObject = itemValue.objectValue,
                      let itemType = itemObject["type"]?.stringValue else {
                    continue
                }

                let syntheticTimestamp = (turnTimestamp ?? baseDate).addingTimeInterval(offset)
                let timestamp = decodeHistoryTimestamp(from: itemObject) ?? syntheticTimestamp
                let timeZoneIdentifier = decodeHistoryTimeZoneIdentifier(from: itemObject)
                    ?? turnTimeZoneIdentifier
                offset += 0.001
                let itemID = itemObject["id"]?.stringValue
                let sourceItemKey = itemObject["remodexSourceItemKey"]?.stringValue
                let decodedText = decodeItemText(from: itemObject)
                let skillMentions = decodeHistorySkillMentions(from: itemObject)
                let pluginMentions = decodeHistoryPluginMentions(from: itemObject)
                let imageAttachments = decodeImageAttachments(from: itemObject)

                switch normalizedItemType(itemType) {
                case "usermessage":
                    appendHistoryMessage(
                        to: &result,
                        role: .user,
                        text: decodedText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        sourceItemKey: sourceItemKey,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        skillMentions: skillMentions,
                        pluginMentions: pluginMentions,
                        attachments: imageAttachments
                    )

                case "agentmessage", "assistantmessage":
                    appendHistoryMessage(
                        to: &result,
                        role: .assistant,
                        kind: .chat,
                        assistantPhase: normalizedAssistantPhase(itemObject["phase"]?.stringValue),
                        text: decodedText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        sourceItemKey: sourceItemKey,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        attachments: imageAttachments,
                        asyncUserInput: normalizedItemType(itemType) == "agentmessage"
                            && thread(for: threadId)?.runtimeProvider != .opencode
                            ? CodexAsyncUserInput.decode(from: itemObject) : nil
                    )

                case "message":
                    let role = itemObject["role"]?.stringValue?.lowercased() ?? ""
                    let mappedRole: CodexMessageRole = role.contains("user") ? .user : .assistant

                    appendHistoryMessage(
                        to: &result,
                        role: mappedRole,
                        kind: .chat,
                        assistantPhase: mappedRole == .assistant
                            ? normalizedAssistantPhase(itemObject["phase"]?.stringValue)
                            : nil,
                        text: decodedText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        sourceItemKey: sourceItemKey,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        skillMentions: mappedRole == .user ? skillMentions : [],
                        pluginMentions: mappedRole == .user ? pluginMentions : [],
                        attachments: imageAttachments
                    )

                case "imageview":
                    guard let imagePath = firstNonEmptyString([
                        itemObject["path"]?.stringValue,
                        itemObject["saved_path"]?.stringValue,
                        itemObject["savedPath"]?.stringValue,
                        itemObject["file_path"]?.stringValue
                    ]),
                          Self.isGeneratedImagePath(imagePath) else { continue }
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .chat,
                        text: String(localized: "Image inspected"),
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        attachments: [CodexImageAttachment(thumbnailBase64JPEG: "", sourceURL: imagePath)]
                    )

                case "imagegeneration", "imagegenerationcall", "imagegenerationend":
                    guard let generatedImageText = decodeGeneratedImageMarkdown(from: itemObject) else {
                        continue
                    }
                    appendHistoryMessage(
                        to: &result,
                        role: .assistant,
                        kind: .chat,
                        text: generatedImageText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "reasoning":
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .thinking,
                        text: decodeReasoningItemText(from: itemObject),
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "filechange":
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .fileChange,
                        text: decodeFileChangeItemText(from: itemObject),
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        sourceItemKey: sourceItemKey,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case let toolType where isGenericToolCallItemType(toolType):
                    guard let decodedToolCall = decodeHistoryToolCallItem(from: itemObject) else { continue }
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: decodedToolCall.kind,
                        text: decodedToolCall.text,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "diff":
                    guard let decodedFileChangeText = decodeHistoryDiffItemText(from: itemObject) else { continue }
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .fileChange,
                        text: decodedFileChangeText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "commandexecution":
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .commandExecution,
                        text: decodeCommandExecutionItemText(from: itemObject),
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "enteredreviewmode":
                    let normalizedReviewLabel = decodeHistoryFirstString(
                        forAnyKey: ["review"],
                        in: .object(itemObject)
                    ) ?? "changes"
                    let message = "Reviewing \(normalizedReviewLabel)..."
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .commandExecution,
                        text: message,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "exitedreviewmode":
                    guard let reviewText = decodeHistoryFirstString(
                        forAnyKey: ["review"],
                        in: .object(itemObject)
                    ) else { continue }
                    appendHistoryMessage(
                        to: &result,
                        role: .assistant,
                        kind: .chat,
                        assistantPhase: normalizedAssistantPhase(itemObject["phase"]?.stringValue),
                        text: reviewText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "automaticapprovalreview":
                    // Only Desktop-mirrored threads persist guardian reviews as
                    // items (the local app-server keeps them notification-only),
                    // so history backfill reuses the live notification decoder.
                    guard let turnID, !turnID.isEmpty else { continue }
                    var reviewParams = itemObject
                    reviewParams["threadId"] = .string(threadId)
                    reviewParams["turnId"] = .string(turnID)
                    guard let review = decodeAutoApprovalReview(from: reviewParams) else { continue }
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .autoApprovalReview,
                        text: review.actionSummary,
                        threadId: threadId,
                        turnId: turnID,
                        // Match the live-notification row id so item-aware
                        // reconciliation merges instead of duplicating rows.
                        itemId: "auto-approval-review:\(review.reviewId)",
                        createdAt: review.startedAtMs > 0
                            ? Date(timeIntervalSince1970: Double(review.startedAtMs) / 1_000)
                            : timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        autoApprovalReview: review
                    )

                case "contextcompaction":
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .commandExecution,
                        text: "Context compacted",
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier
                    )

                case "plan", "todolist":
                    let decodedPlanState = decodePlanState(from: itemObject)
                    let decodedPlanText = decodePlanItemText(from: itemObject)
                    guard CodexPlanUpdateVisibilityPolicy.shouldApply(
                        text: decodedPlanText,
                        planState: decodedPlanState
                    ) else {
                        continue
                    }
                    let isProgressPlan = CodexPlanItemPresentationPolicy.isProgressItem(itemObject)
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .plan,
                        text: decodedPlanText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        planState: finalizedHistoryPlanState(decodedPlanState, turnCompleted: turnCompleted),
                        planPresentation: isProgressPlan || itemID == nil
                            ? .progress
                            : (turnCompleted ? .resultReady : .resultClosed)
                    )

                case let collabType where collabType == "collabagenttoolcall"
                    || collabType == "collabtoolcall"
                    || collabType.hasPrefix("collabagentspawn")
                    || collabType.hasPrefix("collabwaiting")
                    || collabType.hasPrefix("collabclose")
                    || collabType.hasPrefix("collabresume")
                    || collabType.hasPrefix("collabagentinteraction"):
                    guard let subagentAction = decodeSubagentActionItem(from: itemObject) else {
                        continue
                    }
                    appendHistoryMessage(
                        to: &result,
                        role: .system,
                        kind: .subagentAction,
                        text: subagentAction.summaryText,
                        threadId: threadId,
                        turnId: turnID,
                        itemId: itemID,
                        createdAt: timestamp,
                        timeZoneIdentifier: timeZoneIdentifier,
                        subagentAction: subagentAction
                    )

                default:
                    continue
                }
            }
        }

        if thread(for: threadId)?.runtimeProvider != .opencode {
            CodexAsyncUserInputProjection.reconcile(&result)
        }
        return Self.historyMessagesMergingGeneratedImageArtifacts(result)
    }

    // Extracts persisted turn outcomes from canonical history so render grouping survives app relaunch.
    func decodeTurnTerminalStatesFromThreadRead(_ threadObject: [String: JSONValue]) -> [String: CodexTurnTerminalState] {
        let turns = threadObject["turns"]?.arrayValue ?? []
        var result: [String: CodexTurnTerminalState] = [:]

        for turnValue in turns {
            guard let turnObject = turnValue.objectValue,
                  let turnID = historyTurnID(from: turnObject),
                  !turnID.isEmpty,
                  let terminalState = historyTurnTerminalState(turnObject) else {
                continue
            }
            result[turnID] = terminalState
        }

        return result
    }

    func decodeHistoryBaseDate(from threadObject: [String: JSONValue], threadId: String? = nil) -> Date {
        if let rawCreatedAt = threadObject["createdAt"]?.doubleValue {
            if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(rawCreatedAt)) {
                return date
            }
        }
        if let rawCreatedAt = threadObject["created_at"]?.doubleValue {
            if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(rawCreatedAt)) {
                return date
            }
        }

        if let rawUpdatedAt = threadObject["updatedAt"]?.doubleValue {
            if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(rawUpdatedAt)) {
                return date
            }
        }
        if let rawUpdatedAt = threadObject["updated_at"]?.doubleValue {
            if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(rawUpdatedAt)) {
                return date
            }
        }

        if let rawCreatedAt = threadObject["createdAt"]?.stringValue,
           let parsed = trustedHistoryDate(CodexTimestampParser.parseString(rawCreatedAt)) {
            return parsed
        }
        if let rawCreatedAt = threadObject["created_at"]?.stringValue,
           let parsed = trustedHistoryDate(CodexTimestampParser.parseString(rawCreatedAt)) {
            return parsed
        }

        if let rawUpdatedAt = threadObject["updatedAt"]?.stringValue,
           let parsed = trustedHistoryDate(CodexTimestampParser.parseString(rawUpdatedAt)) {
            return parsed
        }
        if let rawUpdatedAt = threadObject["updated_at"]?.stringValue,
           let parsed = trustedHistoryDate(CodexTimestampParser.parseString(rawUpdatedAt)) {
            return parsed
        }

        if let threadId,
           let localAnchor = existingHistoryFallbackDate(for: threadId) {
            return localAnchor
        }

        // Use a current local anchor rather than epoch, which renders as 1:00 in CET.
        return Date()
    }

    private func existingHistoryFallbackDate(for threadId: String) -> Date? {
        messagesByThread[threadId]?
            .map(\.createdAt)
            .filter { CodexTimestampParser.isTrustworthyServerDate($0) }
            .min()
    }

    func decodeUnixTimestamp(_ rawValue: Double) -> Date {
        CodexTimestampParser.decodeUnixTimestamp(rawValue)
    }

    func decodeItemText(from itemObject: [String: JSONValue]) -> String {
        let contentItems = itemObject["content"]?.arrayValue ?? []

        let textParts = contentItems.compactMap { value -> String? in
            guard let object = value.objectValue else { return nil }
            let inputType = normalizedItemType(object["type"]?.stringValue?.lowercased() ?? "")

            if inputType == "text", let text = object["text"]?.stringValue {
                return text
            }

            if inputType == "inputtext" || inputType == "outputtext" || inputType == "message",
               let text = object["text"]?.stringValue {
                return text
            }

            if inputType == "skill" {
                let skillID = object["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let skillName = object["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = (skillID?.isEmpty == false) ? skillID : skillName
                if let resolved, !resolved.isEmpty {
                    return "$\(resolved)"
                }
            }

            if inputType == "mention" {
                let resolved = firstNonEmptyString([
                    object["name"]?.stringValue,
                    object["id"]?.stringValue,
                    object["path"]?.stringValue,
                ])
                if let resolved, !resolved.isEmpty {
                    return "@\(resolved)"
                }
            }

            if inputType == "text",
               let dataText = object["data"]?.objectValue?["text"]?.stringValue {
                return dataText
            }

            return nil
        }

        let joined = Self.normalizedMessageText(textParts.joined(separator: "\n"))
        if Self.hasMeaningfulHistoryText(joined) {
            return joined
        }

        if let directText = itemObject["text"]?.stringValue {
            let normalizedDirectText = Self.normalizedMessageText(directText)
            if Self.hasMeaningfulHistoryText(normalizedDirectText) {
                return normalizedDirectText
            }
        }

        if let nestedText = itemObject["message"]?.stringValue {
            let normalizedNestedText = Self.normalizedMessageText(nestedText)
            if Self.hasMeaningfulHistoryText(normalizedNestedText) {
                return normalizedNestedText
            }
        }

        return ""
    }

    func decodeHistorySkillMentions(from itemObject: [String: JSONValue]) -> [String] {
        let contentItems = itemObject["content"]?.arrayValue ?? []
        var mentions: [String] = []
        var seen: Set<String> = []

        for value in contentItems {
            guard let object = value.objectValue else { continue }
            let inputType = normalizedItemType(object["type"]?.stringValue?.lowercased() ?? "")
            guard inputType == "skill" else { continue }

            let rawSkill = firstNonEmptyString([
                object["id"]?.stringValue,
                object["name"]?.stringValue,
            ])
            guard let rawSkill else { continue }

            let mention = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = Self.normalizedUserMentionName(mention)
            guard !mention.isEmpty, !seen.contains(normalized) else { continue }
            seen.insert(normalized)
            mentions.append(mention)
        }

        return mentions
    }

    func decodeHistoryPluginMentions(from itemObject: [String: JSONValue]) -> [String] {
        let contentItems = itemObject["content"]?.arrayValue ?? []
        var mentions: [String] = []
        var seen: Set<String> = []

        for value in contentItems {
            guard let object = value.objectValue else { continue }
            let inputType = normalizedItemType(object["type"]?.stringValue?.lowercased() ?? "")
            guard inputType == "mention" else { continue }

            let rawMention = firstNonEmptyString([
                object["name"]?.stringValue,
                object["id"]?.stringValue,
                object["path"]?.stringValue,
            ])
            guard let rawMention else { continue }

            let mention = rawMention.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = Self.normalizedUserMentionName(mention)
            guard !mention.isEmpty, !seen.contains(normalized) else { continue }
            seen.insert(normalized)
            mentions.append(mention)
        }

        return mentions
    }

    func decodeGeneratedImageMarkdown(from itemObject: [String: JSONValue]) -> String? {
        let imagePath = firstNonEmptyString([
            itemObject["saved_path"]?.stringValue,
            itemObject["savedPath"]?.stringValue,
            itemObject["path"]?.stringValue,
            itemObject["file_path"]?.stringValue
        ])?
        .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let imagePath, Self.isGeneratedImagePath(imagePath) else {
            return nil
        }

        return "![Generated image](\(Self.markdownImagePath(imagePath)))"
    }

    nonisolated static func isGeneratedImagePath(_ path: String) -> Bool {
        let lowercased = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowercased.hasSuffix(".png")
            || lowercased.hasSuffix(".jpg")
            || lowercased.hasSuffix(".jpeg")
            || lowercased.hasSuffix(".gif")
            || lowercased.hasSuffix(".webp")
            || lowercased.hasSuffix(".heic")
            || lowercased.hasSuffix(".heif")
    }

    nonisolated static func markdownImagePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(")") || trimmed.contains(" ") || trimmed.contains("%") {
            let escaped = trimmed
                .replacingOccurrences(of: "%", with: "%25")
                .replacingOccurrences(of: ">", with: "%3E")
                .replacingOccurrences(of: ")", with: "%29")
            return "<\(escaped)>"
        }
        return trimmed
    }

    // Extracts history image payloads into attachments. Small inline data URLs are preserved
    // so mobile can preview images that are outside the workspace allowlist.
    func decodeImageAttachments(from itemObject: [String: JSONValue]) -> [CodexImageAttachment] {
        let contentItems = itemObject["content"]?.arrayValue ?? []
        var attachments: [CodexImageAttachment] = []

        for value in contentItems {
            guard let object = value.objectValue else { continue }
            let rawType = object["type"]?.stringValue ?? ""
            let normalizedType = normalizedItemType(rawType)
            guard normalizedType == "image"
                    || normalizedType == "localimage"
                    || normalizedType == "inputimage"
                    || normalizedType == "outputimage"
                    || normalizedType == "imageurl" else {
                continue
            }

            let sourceURL = decodeImageAttachmentSourceURL(from: object)
            let payloadDataURL: String?
            if let sourceURL, sourceURL.lowercased().hasPrefix("data:image") {
                payloadDataURL = sourceURL
            } else {
                payloadDataURL = nil
            }

            let thumbnailBase64: String
            if let payloadDataURL,
               let rawImageData = decodeDataURIImageData(payloadDataURL),
               let thumbnail = makeThumbnailBase64JPEG(from: rawImageData) {
                thumbnailBase64 = thumbnail
            } else {
                thumbnailBase64 = ""
            }

            attachments.append(
                CodexImageAttachment(
                    thumbnailBase64JPEG: thumbnailBase64,
                    payloadDataURL: payloadDataURL,
                    sourceURL: sourceURL,
                    fileName: object["fileName"]?.stringValue
                        ?? object["file_name"]?.stringValue
                        ?? object["filename"]?.stringValue
                )
                .sanitizedForStorage(
                    preservingPayloadDataURL: shouldPreserveHistoryImagePayload(payloadDataURL)
                )
            )
        }

        return attachments
    }

    private func shouldPreserveHistoryImagePayload(_ payloadDataURL: String?) -> Bool {
        guard let payloadDataURL else { return false }
        return payloadDataURL.utf8.count <= Self.historyInlineImagePayloadStorageByteLimit
    }

    func decodeImageAttachmentSourceURL(from object: [String: JSONValue]) -> String? {
        decodeHistoryFirstString(
            forAnyKey: ["url", "image_url", "imageUrl", "path"],
            in: .object(object),
            maxDepth: 4
        )
    }

    func mergeHistoryMessages(_ existing: [CodexMessage], _ history: [CodexMessage]) -> [CodexMessage] {
        let activeThreadIDs = Set(activeTurnIdByThread.keys)
        let activeTurnIDs = Set(activeTurnIdByThread.values)
        let runningIDs = runningThreadIDs
        let threadId = existing.first?.threadId ?? history.first?.threadId
        let allowsAsyncUserInput = threadId.map { !usesOpenCodeRuntime(threadId: $0) } ?? true
        return (try? Self.mergeHistoryMessages(
            existing,
            history,
            activeThreadIDs: activeThreadIDs,
            activeTurnIDs: activeTurnIDs,
            runningThreadIDs: runningIDs,
            allowsAsyncUserInput: allowsAsyncUserInput
        )) ?? existing
    }

    // Cold/inactive hydration and thread/replaced source handoffs can repair the
    // mirrored tail. Prune only stale mirror-minted rows inside the canonical
    // page's anchored tail: older cached pages and unsent local prompts remain
    // intact, while absent synthetic findings/tools cannot leak forward.
    nonisolated static func existingMessagesForCanonicalSourceReplacement(
        _ existing: [CodexMessage],
        history: [CodexMessage]
    ) -> [CodexMessage] {
        guard !existing.isEmpty, !history.isEmpty else {
            return existing
        }

        func kindsAreCompatible(_ first: CodexMessage, _ second: CodexMessage) -> Bool {
            first.kind == second.kind || first.kind == .chat || second.kind == .chat
        }

        var canonicalTurnByLocalProvisionalTurn: [String: String] = [:]
        for local in existing where local.role == .user {
            guard let localTurnID = normalizedHistoryIdentifier(local.turnId),
                  isProvisionalHistoryTurnIdentifier(localTurnID) else {
                continue
            }
            let canonicalMatches = history.filter { canonical in
                guard canonical.role == .user,
                      let canonicalTurnID = normalizedHistoryIdentifier(canonical.turnId),
                      !isProvisionalHistoryTurnIdentifier(canonicalTurnID) else {
                    return false
                }
                return userMessagesMatchForHistory(local, canonical)
                    && userMessageMetadataLooksCompatible(
                        localMessage: local,
                        serverMessage: canonical,
                        allowAttachmentCountFallback: local.deliveryState == .pending
                    )
            }
            let localOccurrences = existing.filter { candidate in
                candidate.role == .user && userMessagesMatchForHistory(candidate, local)
            }
            if canonicalMatches.count == 1,
               localOccurrences.count == 1,
               let canonicalTurnID = normalizedHistoryIdentifier(canonicalMatches[0].turnId) {
                canonicalTurnByLocalProvisionalTurn[localTurnID] = canonicalTurnID
            }
        }

        func turnsAreCompatible(_ first: CodexMessage, _ second: CodexMessage) -> Bool {
            let firstTurnID = normalizedHistoryIdentifier(first.turnId)
            let secondTurnID = normalizedHistoryIdentifier(second.turnId)
            if firstTurnID == secondTurnID {
                return true
            }
            guard let firstTurnID, let secondTurnID else {
                return false
            }
            return canonicalTurnByLocalProvisionalTurn[firstTurnID] == secondTurnID
        }

        func hasCanonicalCounterpart(_ local: CodexMessage) -> Bool {
            let localItemID = normalizedHistoryIdentifier(local.itemId)
            return history.contains { canonical in
                guard canonical.role == local.role, kindsAreCompatible(local, canonical) else {
                    return false
                }
                if let localItemID,
                   localItemID == normalizedHistoryIdentifier(canonical.itemId) {
                    if CodexSyntheticIdentifiers.isProjectedDesktopUserItemID(localItemID) {
                        return userMessagesMatchForHistory(local, canonical)
                            && turnsAreCompatible(local, canonical)
                    }
                    if CodexSyntheticIdentifiers.isJSONLLineFallbackItemID(localItemID) {
                        return normalizedMessageText(local.text) == normalizedMessageText(canonical.text)
                            && turnsAreCompatible(local, canonical)
                    }
                    return !CodexSyntheticIdentifiers.isMirrorMintedItemID(localItemID)
                        || turnsAreCompatible(local, canonical)
                }
                if local.role == .system,
                   local.kind == .plan,
                   local.resolvedPlanPresentation == .progress,
                   canonical.resolvedPlanPresentation == .progress,
                   turnsAreCompatible(local, canonical) {
                    return true
                }
                let localText = normalizedMessageText(local.text)
                return !localText.isEmpty
                    && localText == normalizedMessageText(canonical.text)
                    && turnsAreCompatible(local, canonical)
            }
        }

        func hasStrongCanonicalAnchor(_ local: CodexMessage) -> Bool {
            let localItemID = normalizedHistoryIdentifier(local.itemId)
            return history.contains { canonical in
                guard canonical.role == local.role, kindsAreCompatible(local, canonical) else {
                    return false
                }
                if let localItemID,
                   localItemID == normalizedHistoryIdentifier(canonical.itemId),
                   !CodexSyntheticIdentifiers.isMirrorMintedItemID(localItemID) {
                    return true
                }
                guard turnsAreCompatible(local, canonical) else {
                    return false
                }
                let localTurnID = normalizedHistoryIdentifier(local.turnId)
                let canonicalTurnID = normalizedHistoryIdentifier(canonical.turnId)
                let hasRealSharedTurn = localTurnID == canonicalTurnID
                    && localTurnID.map { !isProvisionalHistoryTurnIdentifier($0) } == true
                let hasMappedPromptTurn = local.role == .user
                    && localTurnID.flatMap { canonicalTurnByLocalProvisionalTurn[$0] } == canonicalTurnID
                guard hasRealSharedTurn || hasMappedPromptTurn else {
                    return false
                }
                return normalizedMessageText(local.text) == normalizedMessageText(canonical.text)
            }
        }

        let anchoredMessages = existing.filter(hasStrongCanonicalAnchor)
        let anchoredTurnIDs = Set(
            anchoredMessages.compactMap { normalizedHistoryIdentifier($0.turnId) }
        )
        let canonicalTailCandidates = existing.filter { message in
            hasStrongCanonicalAnchor(message)
                || normalizedHistoryIdentifier(message.turnId).map { anchoredTurnIDs.contains($0) } == true
        }
        guard let canonicalTailStartOrder = canonicalTailCandidates.map(\.orderIndex).min() else {
            // With no cross-source proof, ordinary merge is safer than deleting
            // a locally cached transcript merely because the new page is sparse.
            return existing
        }

        return existing.filter { message in
            guard message.orderIndex >= canonicalTailStartOrder else {
                return true
            }
            if message.role == .user, message.deliveryState != .confirmed {
                return true
            }
            let hasMirrorItemID = normalizedHistoryIdentifier(message.itemId)
                .map { CodexSyntheticIdentifiers.isMirrorMintedItemID($0) }
                ?? false
            let hasMirrorTurnID = isProvisionalHistoryTurnIdentifier(message.turnId)
            guard hasMirrorItemID || hasMirrorTurnID else {
                return true
            }
            return hasCanonicalCounterpart(message)
        }
    }

    // When one provisional turn has exactly one local opener and exactly one
    // canonical opener, that prompt is safe proof for the whole turn block.
    // Promote every row together so plans/findings/copy ownership cannot remain
    // split across synthetic and real turn ids after reopen.
    nonisolated static func canonicalizeUniqueProvisionalTurnMappings(
        in messages: inout [CodexMessage],
        history: [CodexMessage]
    ) {
        let localUsersByTurn = Dictionary(
            grouping: messages.filter { message in
                message.role == .user && isProvisionalHistoryTurnIdentifier(message.turnId)
            },
            by: { normalizedHistoryIdentifier($0.turnId) ?? "" }
        )
        for (localTurnID, localUsers) in localUsersByTurn {
            guard !localTurnID.isEmpty, localUsers.count == 1, let localUser = localUsers.first else {
                continue
            }
            let matchingLocalUsers = messages.filter { candidate in
                candidate.role == .user
                    && userMessagesMatchForHistory(candidate, localUser)
                    && userMessageMetadataLooksCompatible(
                        localMessage: candidate,
                        serverMessage: localUser,
                        allowAttachmentCountFallback: candidate.deliveryState == .pending
                    )
            }
            guard matchingLocalUsers.count == 1 else {
                // A partial canonical page cannot tell which repeated local
                // prompt it represents. Leave both turn blocks untouched.
                continue
            }
            let canonicalUsers = history.filter { canonical in
                guard canonical.role == .user,
                      let canonicalTurnID = normalizedHistoryIdentifier(canonical.turnId),
                      !isProvisionalHistoryTurnIdentifier(canonicalTurnID) else {
                    return false
                }
                return userMessagesMatchForHistory(localUser, canonical)
                    && userMessageMetadataLooksCompatible(
                        localMessage: localUser,
                        serverMessage: canonical,
                        allowAttachmentCountFallback: localUser.deliveryState == .pending
                    )
            }
            guard canonicalUsers.count == 1,
                  let canonicalTurnID = normalizedHistoryIdentifier(canonicalUsers[0].turnId) else {
                continue
            }
            for index in messages.indices
                where normalizedHistoryIdentifier(messages[index].turnId) == localTurnID {
                messages[index].turnId = canonicalTurnID
            }
        }
    }

    nonisolated static func mergeHistoryMessages(
        _ existing: [CodexMessage],
        _ history: [CodexMessage],
        activeThreadIDs: Set<String>,
        activeTurnIDs: Set<String>? = nil,
        runningThreadIDs: Set<String>,
        allowsAsyncUserInput: Bool = true
    ) throws -> [CodexMessage] {
        let history = removingReplacedFileChanges(from: history[...], using: history)
        if existing.isEmpty {
            // History messages arrive in server order; assign sequential orderIndex values
            // so that the stable sort preserves server-provided chronology.
            var sorted = AssistantReplayDeduper.dedupeBlockReplays(in: history)
            healExactDuplicateProviderRows(
                in: &sorted,
                canonicalOrderByMessageID: [:],
                activeThreadIDs: activeThreadIDs,
                activeTurnIDs: activeTurnIDs,
                runningThreadIDs: runningThreadIDs
            )
            for index in sorted.indices {
                sorted[index].orderIndex = CodexMessageOrderCounter.next()
            }
            return historyMessagesMergingGeneratedImageArtifacts(sorted)
        }

        var merged = removingReplacedFileChanges(from: existing[...], using: history)

        // Older builds put image inspections into the assistant transcript as standalone Markdown.
        let canonicalInspections = Set(history.compactMap { message -> [String]? in
            guard message.role == .system, message.kind == .chat,
                  let turnID = normalizedHistoryIdentifier(message.turnId),
                  let itemID = normalizedHistoryIdentifier(message.itemId),
                  let path = message.attachments.first?.sourceURL else { return nil }
            return [turnID, itemID, "![Generated image](\(markdownImagePath(path)))"]
        })
        if !canonicalInspections.isEmpty {
            merged.removeAll { message in
                guard message.role == .assistant, message.kind == .chat,
                      let turnID = normalizedHistoryIdentifier(message.turnId),
                      let itemID = normalizedHistoryIdentifier(message.itemId),
                      message.text.hasPrefix("![Generated image](") else { return false }
                return canonicalInspections.contains([turnID, itemID, message.text])
            }
        }

        // Older builds could persist a read-only connector result as a file-change
        // row merely because its result contained a `diff` field. Once canonical
        // history decodes that same stable item as tool activity, discard the stale
        // kind so it cannot survive every relaunch beside the corrected row.
        let canonicalToolActivityItemIDs = Set(history.compactMap { message -> String? in
            guard message.role == .system,
                  message.kind == .toolActivity else {
                return nil
            }
            return normalizedHistoryIdentifier(message.itemId)
        })
        if !canonicalToolActivityItemIDs.isEmpty {
            merged.removeAll { candidate in
                guard candidate.role == .system,
                      candidate.kind == .fileChange,
                      let itemID = normalizedHistoryIdentifier(candidate.itemId) else {
                    return false
                }
                return canonicalToolActivityItemIDs.contains(itemID)
            }
        }

        canonicalizeUniqueProvisionalTurnMappings(in: &merged, history: history)
        let originalMessageIDs = Set(existing.map(\.id))
        let assistantHistoryCountByTurn = Dictionary(
            grouping: history.filter { $0.role == .assistant }
        ) { $0.turnId ?? "" }
        .mapValues(\.count)
        var processedHistoryMessages = 0
        // Canonical payload order is authoritative for every represented row,
        // including a running thread recovering from a truncated reconnect.
        // Local-only live rows retain their occupied slots below.
        let shouldApplyCanonicalHistoryOrder = true
        var canonicalOrderByMessageID: [String: Int] = [:]

        func recordCanonicalOrder(at index: Int) {
            guard shouldApplyCanonicalHistoryOrder, merged.indices.contains(index) else {
                return
            }
            canonicalOrderByMessageID[merged[index].id] = processedHistoryMessages
        }

        func reconcileMessage(at index: Int, with message: CodexMessage) {
            merged[index] = reconcileExistingMessage(
                merged[index],
                with: message,
                activeThreadIDs: activeThreadIDs,
                activeTurnIDs: activeTurnIDs,
                runningThreadIDs: runningThreadIDs
            )
            recordCanonicalOrder(at: index)
        }

        for message in history {
            processedHistoryMessages &+= 1
            if processedHistoryMessages.isMultiple(of: 32),
               Task.isCancelled {
                throw CancellationError()
            }

            if let incomingSourceItemKey = normalizedHistoryIdentifier(message.sourceItemKey),
               let incomingTurnID = normalizedHistoryIdentifier(message.turnId) {
                let eligibleAliasIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == message.role
                        && normalizedHistoryIdentifier(candidate.turnId) == incomingTurnID
                        && normalizedHistoryIdentifier(candidate.sourceItemKey) == incomingSourceItemKey
                        && sourceItemIdentityAllowsReconcile(candidate.itemId, message.itemId)
                        && (candidate.kind == message.kind || candidate.kind == .chat || message.kind == .chat)
                }
                if eligibleAliasIndices.count == 1, let index = eligibleAliasIndices.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }
            }

            if let incomingItemId = normalizedHistoryIdentifier(message.itemId),
               let index = merged.firstIndex(where: { candidate in
                   normalizedHistoryIdentifier(candidate.itemId) == incomingItemId
                       && candidate.role == message.role
                       && (
                           candidate.kind == message.kind
                               || candidate.kind == .chat
                               || message.kind == .chat
                       )
                       && exactHistoryItemIdentityAllowsReconcile(
                           candidate,
                           with: message,
                           itemId: incomingItemId
                       )
               }) {
                reconcileMessage(at: index, with: message)
                continue
            }

            if message.role == .assistant,
               let turnId = message.turnId, !turnId.isEmpty,
               let index = uniqueAssistantHistoryTextMergeIndex(
                   in: merged,
                   message: message,
                   turnId: turnId
               ) {
                reconcileMessage(at: index, with: message)
                continue
            }

            // Forced resume snapshots can materialize a real assistant itemId after the
            // live row was already created with provisional identity. Only merge when
            // the identity is compatible, otherwise stale history can pollute the live row.
            if message.role == .assistant,
               let turnId = message.turnId, !turnId.isEmpty,
               (activeThreadIDs.contains(message.threadId) || runningThreadIDs.contains(message.threadId)),
               let index = merged.lastIndex(where: { candidate in
                   candidate.role == .assistant
                       && candidate.turnId == turnId
                       && candidate.isStreaming
                       && lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message)
                       && assistantHistoryIdentityAllowsRunningReconcile(
                           localMessage: candidate,
                           serverMessage: message
                       )
               }) {
                reconcileMessage(at: index, with: message)
                continue
            }

            // Running turn snapshots without item identity are too ambiguous to append
            // beside a live item-scoped assistant row.
            if message.role == .assistant,
               let turnId = message.turnId, !turnId.isEmpty,
               normalizedHistoryIdentifier(message.itemId) == nil,
               (activeThreadIDs.contains(message.threadId) || runningThreadIDs.contains(message.threadId)),
               merged.contains(where: { candidate in
                   candidate.role == .assistant
                       && candidate.turnId == turnId
                       && candidate.isStreaming
                       && hasStableAssistantIdentity(candidate.itemId)
               }) {
                continue
            }

            let threadIsStillActive = activeThreadIDs.contains(message.threadId)
                || runningThreadIDs.contains(message.threadId)

            // After a turn is fully closed, thread/read can return the same single assistant
            // reply with canonical text or a different stable item id. Reconcile that row
            // instead of appending a second final bubble.
            if message.role == .assistant,
               let turnId = message.turnId, !turnId.isEmpty,
               !threadIsStillActive,
               assistantHistoryCountByTurn[turnId] == 1 {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == .assistant
                        && candidate.turnId == turnId
                        && !candidate.isStreaming
                        && lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message)
                }

                if candidateIndices.count == 1,
                   let index = candidateIndices.last {
                    if shouldReplaceClosedAssistantMessage(
                        merged[index],
                        with: message
                    ) {
                        reconcileMessage(at: index, with: message)
                    }
                    recordCanonicalOrder(at: index)
                    continue
                }
            }

            if message.role == .user,
               let turnId = message.turnId, !turnId.isEmpty,
               let index = uniqueUserHistoryMergeIndex(
                   in: merged,
                   message: message,
                   turnId: turnId
               ) {
                reconcileMessage(at: index, with: message)
                continue
            }

            // Resolve the remaining composite/text identity before any broad
            // same-turn fallback so identity-less rows still reconcile safely.
            let exactKey = historyMessageKey(for: message)
            if let index = merged.firstIndex(where: { candidate in
                guard historyMessageKey(for: candidate) == exactKey else {
                    return false
                }
                guard let itemId = normalizedHistoryIdentifier(message.itemId),
                      itemId == normalizedHistoryIdentifier(candidate.itemId) else {
                    return true
                }
                return exactHistoryItemIdentityAllowsReconcile(
                    candidate,
                    with: message,
                    itemId: itemId
                )
            }) {
                reconcileMessage(at: index, with: message)
                continue
            }

            // Progress is one mutable plan snapshot per turn. Live Desktop
            // updates use a turn placeholder while history uses todo-list IDs;
            // reconcile the unique progress row instead of duplicating the card.
            if message.role == .system,
               message.kind == .plan,
               message.resolvedPlanPresentation == .progress,
               let turnId = message.turnId, !turnId.isEmpty {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == .system
                        && candidate.kind == .plan
                        && candidate.turnId == turnId
                        && candidate.resolvedPlanPresentation == .progress
                }
                if let index = candidateIndices.min(by: {
                    merged[$0].orderIndex < merged[$1].orderIndex
                }) {
                    let keeperID = merged[index].id
                    reconcileMessage(at: index, with: message)
                    merged.removeAll { candidate in
                        candidate.id != keeperID
                            && candidate.role == .system
                            && candidate.kind == .plan
                            && candidate.turnId == turnId
                            && candidate.resolvedPlanPresentation == .progress
                    }
                    continue
                }
            }

            // Reconcile turn-scoped thinking snapshots even when the streamed row
            // carries a synthetic itemId (e.g. "turn:ABC|kind:thinking") that differs
            // from the server's real itemId or nil.
            if message.role == .system,
               message.kind == .thinking,
               let turnId = message.turnId, !turnId.isEmpty {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == .system
                        && candidate.kind == .thinking
                        && candidate.turnId == turnId
                        && (
                            isProvisionalThinkingIdentifier(candidate.itemId)
                                || isProvisionalThinkingIdentifier(message.itemId)
                        )
                        && lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message)
                }
                if candidateIndices.count == 1, let index = candidateIndices.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }
            }

            // Reconcile turn-scoped file change items even when the streamed row
            // has a synthetic itemId that differs from the server's real one.
            // Turnless rows only bind inside this turn's contiguous block so
            // repeated working-tree snapshots cannot move between turns.
            if message.role == .system,
               message.kind == .fileChange,
               let turnId = message.turnId, !turnId.isEmpty {
                let turnBlockRange = Self.contiguousTurnBlockRange(in: merged, turnId: turnId)
                let candidateIndices = merged.indices.filter { candidateIndex in
                    let candidate = merged[candidateIndex]
                    guard candidate.role == .system,
                          candidate.kind == .fileChange,
                          lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message),
                          isProvisionalSystemItemIdentifier(candidate.itemId)
                            || isProvisionalSystemItemIdentifier(message.itemId) else {
                        return false
                    }
                    if candidate.turnId == turnId {
                        return true
                    }
                    guard candidate.turnId == nil else {
                        return false
                    }
                    return Self.turnlessFileChangeRowIsClaimable(
                        in: merged,
                        candidateIndex: candidateIndex,
                        turnId: turnId,
                        turnBlockRange: turnBlockRange
                    )
                }
                if candidateIndices.count == 1, let index = candidateIndices.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }
            }

            // Rebind generic tool rows when a live synthetic row gets a real history item id later.
            if message.role == .system,
               message.kind == .toolActivity,
               let turnId = message.turnId, !turnId.isEmpty {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == .system
                        && candidate.kind == .toolActivity
                        && candidate.turnId == turnId
                }

                if let itemIndex = candidateIndices.last(where: { index in
                    let candidateItemId = normalizedHistoryIdentifier(merged[index].itemId)
                    let incomingItemId = normalizedHistoryIdentifier(message.itemId)
                    return candidateItemId != nil && candidateItemId == incomingItemId
                        && lineFallbackIdentityAllowsTurnScopedReconcile(merged[index], with: message)
                }) {
                    reconcileMessage(at: itemIndex, with: message)
                    continue
                }

                if candidateIndices.count == 1,
                   let index = candidateIndices.last,
                   isProvisionalToolActivityRow(merged[index]),
                   shouldReconcileToolActivityRow(
                    merged[index],
                    with: message,
                    requiresExactText: false
                   ) {
                    reconcileMessage(at: index, with: message)
                    continue
                }

                if candidateIndices.count > 1 {
                    let reconcilableIndices = candidateIndices.filter { index in
                        shouldReconcileToolActivityRow(
                            merged[index],
                            with: message,
                            requiresExactText: true
                        )
                    }

                    if reconcilableIndices.count == 1,
                       let index = reconcilableIndices.last {
                        reconcileMessage(at: index, with: message)
                        continue
                    }
                }
            }

            // Dedupes command rows when incoming/history command formatting differs only by shell quoting.
            if message.role == .system,
               message.kind == .commandExecution,
               let turnId = message.turnId, !turnId.isEmpty,
               let incomingCommandKey = normalizedCommandExecutionPreviewKey(from: message.text) {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                   guard candidate.role == .system,
                         candidate.kind == .commandExecution,
                         candidate.turnId == turnId,
                         lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message),
                         isProvisionalSystemItemIdentifier(candidate.itemId)
                            || isProvisionalSystemItemIdentifier(message.itemId),
                         let candidateCommandKey = normalizedCommandExecutionPreviewKey(from: candidate.text) else {
                       return false
                   }
                   return candidateCommandKey == incomingCommandKey
                }
                if candidateIndices.count == 1, let index = candidateIndices.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }
            }

            // Reconcile turn-scoped command execution items by turnId when text-based
            // dedup above did not match (e.g. synthetic vs real itemId).
            if message.role == .system,
               message.kind == .commandExecution,
               let turnId = message.turnId, !turnId.isEmpty {
                let candidateIndices = merged.indices.filter { index in
                    let candidate = merged[index]
                    return candidate.role == .system
                        && candidate.kind == .commandExecution
                        && candidate.turnId == turnId
                        && lineFallbackIdentityAllowsTurnScopedReconcile(candidate, with: message)
                        && (
                            isProvisionalSystemItemIdentifier(candidate.itemId)
                                || isProvisionalSystemItemIdentifier(message.itemId)
                        )
                }
                if candidateIndices.count == 1, let index = candidateIndices.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }
            }

            if message.role == .user {
                let fallbackCandidates = fallbackUserHistoryMergeIndices(
                    in: merged,
                    message: message
                )
                if fallbackCandidates.count == 1,
                   let index = fallbackCandidates.first {
                    reconcileMessage(at: index, with: message)
                    continue
                }

                // Identifier-less history rows with epoch timestamps are already
                // represented locally; appending them creates the visible 1:00 echo.
                if hasFallbackHistoryTimestamp(message.createdAt),
                   !fallbackCandidates.isEmpty {
                    continue
                }

                // Desktop-projected rows with synthetic identity that ambiguously
                // match several real rows are already represented; appending them
                // duplicates the prompt instead of preserving an intentional repeat.
                if fallbackCandidates.count > 1,
                   isProvisionalHistoryTurnIdentifier(message.turnId)
                    || isProvisionalUserItemIdentifier(message.itemId) {
                    continue
                }
            }

            if message.role == .user,
               let pendingIndex = uniquePendingUserHistoryMergeIndex(
                   in: merged,
                   message: message
               ) {
                reconcileMessage(at: pendingIndex, with: message)
                continue
            }

            if message.role == .assistant,
               AssistantReplayDeduper.isReplayMessage(
                   in: merged,
                   threadId: message.threadId,
                   turnId: message.turnId,
                   itemId: message.itemId,
                   text: message.text
               ) {
                continue
            }

            merged.append(message)
            recordCanonicalOrder(at: merged.index(before: merged.endIndex))
        }

        repairCanonicalAssistantSourceIdentityRotations(
            in: &merged,
            history: history,
            canonicalOrderByMessageID: &canonicalOrderByMessageID,
            activeThreadIDs: activeThreadIDs,
            activeTurnIDs: activeTurnIDs,
            runningThreadIDs: runningThreadIDs
        )

        if shouldApplyCanonicalHistoryOrder {
            applyCanonicalHistoryOrder(
                to: &merged,
                canonicalOrderByMessageID: canonicalOrderByMessageID,
                originalMessageIDs: originalMessageIDs
            )
        }
        healExactDuplicateProviderRows(
            in: &merged,
            canonicalOrderByMessageID: canonicalOrderByMessageID,
            activeThreadIDs: activeThreadIDs,
            activeTurnIDs: activeTurnIDs,
            runningThreadIDs: runningThreadIDs
        )
        merged.sort(by: { $0.orderIndex < $1.orderIndex })
        if allowsAsyncUserInput && merged.contains(where: { $0.asyncUserInput != nil }) {
            CodexAsyncUserInputProjection.reconcile(&merged)
        }
        return historyMessagesMergingGeneratedImageArtifacts(merged)
    }

    // Reorders only the turns represented by the canonical payload. Unmatched
    // rows stay in their original gap between canonical neighbours, and turns
    // absent from a partial page remain hard fences instead of being swept to
    // the end of the timeline.
    nonisolated static func applyCanonicalHistoryOrder(
        to messages: inout [CodexMessage],
        canonicalOrderByMessageID: [String: Int],
        originalMessageIDs: Set<String>
    ) {
        guard !canonicalOrderByMessageID.isEmpty else {
            return
        }
        let slotOrderIndices = messages.map(\.orderIndex).sorted()
        let orderedMessages = messages.sorted { $0.orderIndex < $1.orderIndex }
        let canonicalMessages = orderedMessages
            .filter { canonicalOrderByMessageID[$0.id] != nil }
            .sorted { lhs, rhs in
                let lhsOrder = canonicalOrderByMessageID[lhs.id] ?? Int.max
                let rhsOrder = canonicalOrderByMessageID[rhs.id] ?? Int.max
                if lhsOrder != rhsOrder {
                    return lhsOrder < rhsOrder
                }
                return lhs.orderIndex < rhs.orderIndex
            }
        guard !canonicalMessages.isEmpty else {
            return
        }

        var orderedGroupKeys: [String] = []
        var canonicalMessagesByGroup: [String: [CodexMessage]] = [:]
        var turnIDByGroup: [String: String] = [:]
        var groupKeyByCanonicalMessageID: [String: String] = [:]
        for message in canonicalMessages {
            let normalizedTurnID = normalizedHistoryIdentifier(message.turnId)
            let groupKey = normalizedTurnID
                .map { "turn:\($0)" }
                ?? "turnless:\(message.id)"
            if canonicalMessagesByGroup[groupKey] == nil {
                orderedGroupKeys.append(groupKey)
            }
            canonicalMessagesByGroup[groupKey, default: []].append(message)
            groupKeyByCanonicalMessageID[message.id] = groupKey
            if let normalizedTurnID {
                turnIDByGroup[groupKey] = normalizedTurnID
            }
        }

        let canonicalMessageIDs = Set(canonicalMessages.map(\.id))
        let coveredTurnIDs = Set(turnIDByGroup.values)
        func coveredGroupKey(for message: CodexMessage) -> String? {
            if let key = groupKeyByCanonicalMessageID[message.id] {
                return key
            }
            guard let turnID = normalizedHistoryIdentifier(message.turnId) else {
                return nil
            }
            guard coveredTurnIDs.contains(turnID) else {
                return nil
            }
            return "turn:\(turnID)"
        }

        var allMessagesByGroup: [String: [CodexMessage]] = [:]
        var orderedPositionByMessageID: [String: Int] = [:]
        for (position, message) in orderedMessages.enumerated() {
            if orderedPositionByMessageID[message.id] == nil {
                orderedPositionByMessageID[message.id] = position
            }
            if let groupKey = coveredGroupKey(for: message) {
                allMessagesByGroup[groupKey, default: []].append(message)
            }
        }

        // Build each covered turn independently. Canonical rows define the
        // order, while local-only rows retain the gap they occupied between
        // original canonical anchors (A, local X, B stays A, X, B).
        var rebuiltMessagesByGroup: [String: [CodexMessage]] = [:]
        for groupKey in orderedGroupKeys {
            guard let groupCanonicalMessages = canonicalMessagesByGroup[groupKey],
                  !groupCanonicalMessages.isEmpty else {
                continue
            }
            let groupMessages = allMessagesByGroup[groupKey] ?? groupCanonicalMessages
            var canonicalRankByMessageID: [String: Int] = [:]
            for (rank, message) in groupCanonicalMessages.enumerated()
                where canonicalRankByMessageID[message.id] == nil {
                canonicalRankByMessageID[message.id] = rank
            }
            let anchors: [(position: Int, rank: Int)] = groupCanonicalMessages.compactMap { message in
                guard originalMessageIDs.contains(message.id),
                      let position = orderedPositionByMessageID[message.id],
                      let rank = canonicalRankByMessageID[message.id] else {
                    return nil
                }
                return (position, rank)
            }.sorted { $0.position < $1.position }
            var localBuckets = Array(
                repeating: [CodexMessage](),
                count: groupCanonicalMessages.count + 1
            )

            for localMessage in groupMessages where !canonicalMessageIDs.contains(localMessage.id) {
                let localPosition = orderedPositionByMessageID[localMessage.id] ?? Int.max
                let previousAnchor = anchors.last(where: { $0.position < localPosition })
                let nextAnchor = anchors.first(where: { $0.position > localPosition })
                let slot: Int
                if let previousAnchor, let nextAnchor, previousAnchor.rank < nextAnchor.rank {
                    slot = nextAnchor.rank
                } else if let previousAnchor {
                    slot = min(previousAnchor.rank + 1, groupCanonicalMessages.count)
                } else if let nextAnchor {
                    slot = nextAnchor.rank
                } else if groupCanonicalMessages.first?.role == .user {
                    slot = min(1, groupCanonicalMessages.count)
                } else {
                    slot = 0
                }
                localBuckets[slot].append(localMessage)
            }

            var rebuiltGroup: [CodexMessage] = []
            for canonicalIndex in groupCanonicalMessages.indices {
                rebuiltGroup.append(contentsOf: localBuckets[canonicalIndex])
                rebuiltGroup.append(groupCanonicalMessages[canonicalIndex])
            }
            rebuiltGroup.append(contentsOf: localBuckets[groupCanonicalMessages.count])
            rebuiltMessagesByGroup[groupKey] = rebuiltGroup
        }

        let uncoveredMessages = orderedMessages.filter { coveredGroupKey(for: $0) == nil }
        var anchoredSegmentByGroup: [String: Int] = [:]
        for groupKey in orderedGroupKeys {
            let originalPositions = (allMessagesByGroup[groupKey] ?? []).compactMap { message -> Int? in
                guard originalMessageIDs.contains(message.id) else {
                    return nil
                }
                return orderedPositionByMessageID[message.id]
            }
            guard let anchorPosition = originalPositions.min() else {
                continue
            }
            anchoredSegmentByGroup[groupKey] = orderedMessages[..<anchorPosition].reduce(into: 0) { count, message in
                if coveredGroupKey(for: message) == nil {
                    count += 1
                }
            }
        }

        // A group introduced wholly by history normally follows the cached
        // transcript. If the only trailing cache is an unsent/failed prompt,
        // however, that prompt is newer and must remain after recovered history.
        let firstPendingFence = uncoveredMessages.firstIndex(where: {
            $0.role == .user && $0.deliveryState != .confirmed
        })
        var resolvedSegmentByGroup = anchoredSegmentByGroup
        for (groupIndex, groupKey) in orderedGroupKeys.enumerated()
            where resolvedSegmentByGroup[groupKey] == nil {
            let naturalAnchorPosition = (allMessagesByGroup[groupKey] ?? [])
                .compactMap { orderedPositionByMessageID[$0.id] }
                .min()
                ?? orderedMessages.count
            let naturalSegment = orderedMessages[..<naturalAnchorPosition].reduce(into: 0) { count, message in
                if coveredGroupKey(for: message) == nil {
                    count += 1
                }
            }
            let previousSegment = orderedGroupKeys[..<groupIndex]
                .reversed()
                .compactMap { anchoredSegmentByGroup[$0] }
                .first
            let followingSegment = orderedGroupKeys[(groupIndex + 1)...]
                .compactMap { anchoredSegmentByGroup[$0] }
                .first
            let canonicalNeighbourSegment = previousSegment == followingSegment
                ? previousSegment
                : nil
            let segmentBeforePending = firstPendingFence.map { min(naturalSegment, $0) }
                ?? naturalSegment
            resolvedSegmentByGroup[groupKey] = canonicalNeighbourSegment ?? segmentBeforePending
        }

        var groupKeysBySegment: [Int: [String]] = [:]
        for groupKey in orderedGroupKeys {
            let segment = min(
                max(resolvedSegmentByGroup[groupKey] ?? uncoveredMessages.count, 0),
                uncoveredMessages.count
            )
            groupKeysBySegment[segment, default: []].append(groupKey)
        }

        var rebuiltTimeline: [CodexMessage] = []
        for segment in 0...uncoveredMessages.count {
            for groupKey in groupKeysBySegment[segment] ?? [] {
                rebuiltTimeline.append(contentsOf: rebuiltMessagesByGroup[groupKey] ?? [])
            }
            if segment < uncoveredMessages.count {
                rebuiltTimeline.append(uncoveredMessages[segment])
            }
        }

        guard rebuiltTimeline.count == slotOrderIndices.count else {
            return
        }
        for index in rebuiltTimeline.indices {
            rebuiltTimeline[index].orderIndex = slotOrderIndices[index]
        }
        messages = rebuiltTimeline
    }

    // Repairs duplicates already persisted by older reconnect replay. Only an
    // exact item identity is eligible; semantic similarity never deletes an
    // intentional repeat with a different provider id.
    nonisolated static func healExactDuplicateProviderRows(
        in messages: inout [CodexMessage],
        canonicalOrderByMessageID: [String: Int],
        activeThreadIDs: Set<String>,
        activeTurnIDs: Set<String>? = nil,
        runningThreadIDs: Set<String>
    ) {
        let orderedIndices = messages.indices.sorted { messages[$0].orderIndex < messages[$1].orderIndex }
        var keeperIndicesByKey: [String: [Int]] = [:]
        var duplicateIndices: [Int] = []

        for index in orderedIndices {
            let message = messages[index]
            guard message.role == .system || message.role == .assistant,
                  let itemId = normalizedHistoryIdentifier(message.itemId) else {
                continue
            }
            let key = "\(message.threadId)|\(message.role.rawValue)|\(itemId)"
            let keeperIndex = keeperIndicesByKey[key]?.first(where: { candidateIndex in
                let candidate = messages[candidateIndex]
                return candidate.kind == message.kind
                    || candidate.kind == .chat
                    || message.kind == .chat
            })
            guard let keeperIndex else {
                keeperIndicesByKey[key, default: []].append(index)
                continue
            }

            let keeperIsCanonical = canonicalOrderByMessageID[messages[keeperIndex].id] != nil
            let duplicateIsCanonical = canonicalOrderByMessageID[message.id] != nil
            let upgradesGenericKind = messages[keeperIndex].kind == .chat && message.kind != .chat
            if (
                !keeperIsCanonical
                    && (duplicateIsCanonical || message.text.utf8.count > messages[keeperIndex].text.utf8.count)
            ) || upgradesGenericKind {
                let preservedOrderIndex = messages[keeperIndex].orderIndex
                messages[keeperIndex] = reconcileExistingMessage(
                    messages[keeperIndex],
                    with: message,
                    activeThreadIDs: activeThreadIDs,
                    activeTurnIDs: activeTurnIDs,
                    runningThreadIDs: runningThreadIDs
                )
                messages[keeperIndex].orderIndex = preservedOrderIndex
            }
            duplicateIndices.append(index)
        }

        for index in duplicateIndices.sorted(by: >) {
            messages.remove(at: index)
        }
    }

    // Desktop live state and canonical history can assign different stable provider ids to the
    // same assistant item. Match them through the bridge's deterministic turn + text source alias;
    // normal app-server history can derive that alias even though it does not carry the field.
    // Active turns additionally require the orphan to precede the canonical copy unless the alias
    // is exact, so a newer intentional same-text item is never folded into history.
    nonisolated static func repairCanonicalAssistantSourceIdentityRotations(
        in messages: inout [CodexMessage],
        history: [CodexMessage],
        canonicalOrderByMessageID: inout [String: Int],
        activeThreadIDs: Set<String>,
        activeTurnIDs: Set<String>? = nil,
        runningThreadIDs: Set<String>
    ) {
        let canonicalAssistantRows = history.filter { message in
            message.role == .assistant
                && normalizedHistoryIdentifier(message.turnId) != nil
                && normalizedHistoryIdentifier(message.itemId) != nil
                && hasMeaningfulHistoryText(message.text)
        }
        guard !canonicalAssistantRows.isEmpty else {
            return
        }

        var canonicalItemIDsByTurn: [CanonicalAssistantTurnKey: Set<String>] = [:]
        for message in history where message.role == .assistant {
            guard let turnId = normalizedHistoryIdentifier(message.turnId),
                  let itemId = normalizedHistoryIdentifier(message.itemId) else {
                continue
            }
            canonicalItemIDsByTurn[
                CanonicalAssistantTurnKey(threadId: message.threadId, turnId: turnId),
                default: []
            ].insert(itemId)
        }

        let canonicalRowsBySource = Dictionary(grouping: canonicalAssistantRows) { message in
            let turnId = normalizedHistoryIdentifier(message.turnId) ?? ""
            return CanonicalAssistantSourceKey(
                threadId: message.threadId,
                turnId: turnId,
                sourceItemKey: normalizedHistoryIdentifier(message.sourceItemKey)
                    ?? remodexAssistantSourceItemKey(turnId: turnId, text: message.text)
                    ?? "",
                text: normalizedMessageText(message.text)
            )
        }
        let localIndicesByTurnText = Dictionary(
            grouping: messages.indices.filter { index in
                let message = messages[index]
                return message.role == .assistant
                    && !message.isStreaming
                    && normalizedHistoryIdentifier(message.turnId) != nil
                    && hasMeaningfulHistoryText(message.text)
            },
            by: { index in
                let message = messages[index]
                return CanonicalAssistantTurnTextKey(
                    threadId: message.threadId,
                    turnId: normalizedHistoryIdentifier(message.turnId) ?? "",
                    text: normalizedMessageText(message.text)
                )
            }
        )

        var repairs: [(orphanMessageId: String, duplicateMessageIds: [String], canonical: CodexMessage)] = []
        var claimedMessageIDs: Set<String> = []

        for (sourceKey, canonicalRows) in canonicalRowsBySource where canonicalRows.count == 1 {
            guard !isProvisionalHistoryTurnIdentifier(sourceKey.turnId),
                  let canonical = canonicalRows.first,
                  let canonicalItemID = normalizedHistoryIdentifier(canonical.itemId) else {
                continue
            }

            let turnKey = CanonicalAssistantTurnKey(
                threadId: sourceKey.threadId,
                turnId: sourceKey.turnId
            )
            let canonicalTurnItemIDs = canonicalItemIDsByTurn[turnKey] ?? []
            let turnTextKey = CanonicalAssistantTurnTextKey(
                threadId: sourceKey.threadId,
                turnId: sourceKey.turnId,
                text: sourceKey.text
            )
            let matchingLocalIndices = localIndicesByTurnText[turnTextKey] ?? []
            let canonicalHasExplicitSourceAlias = normalizedHistoryIdentifier(
                canonical.sourceItemKey
            ) != nil
            let orphanIndices = matchingLocalIndices.filter { index in
                let candidate = messages[index]
                let candidateItemID = normalizedHistoryIdentifier(candidate.itemId)
                let candidateSourceKey = normalizedHistoryIdentifier(candidate.sourceItemKey)
                return candidateItemID != canonicalItemID
                    && (candidateItemID.map { !canonicalTurnItemIDs.contains($0) } ?? true)
                    && (canonicalHasExplicitSourceAlias
                        ? (candidateSourceKey == nil || candidateSourceKey == sourceKey.sourceItemKey)
                        : candidateSourceKey == sourceKey.sourceItemKey)
            }
            guard orphanIndices.count == 1,
                  let orphanIndex = orphanIndices.first,
                  !claimedMessageIDs.contains(messages[orphanIndex].id) else {
                continue
            }

            let canonicalDuplicateIndices = matchingLocalIndices.filter { index in
                index != orphanIndex
                    && normalizedHistoryIdentifier(messages[index].itemId) == canonicalItemID
            }
            let orphanSourceKey = normalizedHistoryIdentifier(messages[orphanIndex].sourceItemKey)
            let turnIsActive = activeThreadIDs.contains(sourceKey.threadId)
                ? (activeTurnIDs?.contains(sourceKey.turnId) ?? true)
                : runningThreadIDs.contains(sourceKey.threadId)
            let hasExactSourceProof = !sourceKey.sourceItemKey.isEmpty
                && orphanSourceKey == sourceKey.sourceItemKey
            if turnIsActive, !hasExactSourceProof {
                guard let earliestCanonicalOrderIndex = canonicalDuplicateIndices
                    .map({ messages[$0].orderIndex })
                    .min(),
                      messages[orphanIndex].orderIndex < earliestCanonicalOrderIndex else {
                    continue
                }
            }
            let duplicateMessageIDs = canonicalDuplicateIndices.map { messages[$0].id }
            guard duplicateMessageIDs.allSatisfy({ !claimedMessageIDs.contains($0) }) else {
                continue
            }

            claimedMessageIDs.insert(messages[orphanIndex].id)
            claimedMessageIDs.formUnion(duplicateMessageIDs)
            repairs.append((
                orphanMessageId: messages[orphanIndex].id,
                duplicateMessageIds: duplicateMessageIDs,
                canonical: canonical
            ))
        }

        for repair in repairs {
            guard let orphanIndex = messages.firstIndex(where: { $0.id == repair.orphanMessageId }),
                  let canonicalItemID = normalizedHistoryIdentifier(repair.canonical.itemId) else {
                continue
            }

            let preservedOrderIndex = messages[orphanIndex].orderIndex
            var repaired = reconcileExistingMessage(
                messages[orphanIndex],
                with: repair.canonical,
                activeThreadIDs: activeThreadIDs,
                activeTurnIDs: activeTurnIDs,
                runningThreadIDs: runningThreadIDs
            )
            for duplicateMessageID in repair.duplicateMessageIds {
                guard let duplicate = messages.first(where: { $0.id == duplicateMessageID }) else {
                    continue
                }
                if repaired.attachments.isEmpty, !duplicate.attachments.isEmpty {
                    repaired.attachments = duplicate.attachments
                }
            }
            repaired.itemId = canonicalItemID
            if let canonicalSourceKey = normalizedHistoryIdentifier(repair.canonical.sourceItemKey) {
                repaired.sourceItemKey = canonicalSourceKey
            }
            repaired.orderIndex = preservedOrderIndex
            messages[orphanIndex] = repaired

            let canonicalOrder = repair.duplicateMessageIds.compactMap {
                canonicalOrderByMessageID[$0]
            }.min()
            if let canonicalOrder {
                canonicalOrderByMessageID[repair.orphanMessageId] = canonicalOrder
            }
            for duplicateMessageID in repair.duplicateMessageIds {
                canonicalOrderByMessageID.removeValue(forKey: duplicateMessageID)
            }

            let duplicateIndices = repair.duplicateMessageIds.compactMap { duplicateMessageID in
                messages.firstIndex(where: { $0.id == duplicateMessageID })
            }
            for duplicateIndex in duplicateIndices.sorted(by: >) {
                messages.remove(at: duplicateIndex)
            }
        }
    }

    nonisolated static func replacedFileChangeFallbackID(in message: CodexMessage) -> String? {
        let prefix = "remodex-file-change-fallback:"
        guard message.role == .system, message.kind == .fileChange,
              let itemId = normalizedHistoryIdentifier(message.itemId),
              let sourceKey = message.sourceItemKey, sourceKey.hasPrefix(prefix),
              let fallbackId = normalizedHistoryIdentifier(String(sourceKey.dropFirst(prefix.count))),
              fallbackId != itemId else {
            return nil
        }
        return fallbackId
    }

    nonisolated static func removingReplacedFileChanges(
        from messages: ArraySlice<CodexMessage>,
        using history: [CodexMessage]
    ) -> [CodexMessage] {
        // The bridge matched these synthesized patch rows to native completions.
        // Remove fallbacks by their original identity, scoped to the same turn.
        let replacedFileChanges = Set(history.compactMap { message -> HistoryFileChangeIdentity? in
            guard let turnId = normalizedHistoryIdentifier(message.turnId),
                  let fallbackId = replacedFileChangeFallbackID(in: message) else {
                return nil
            }
            return HistoryFileChangeIdentity(threadId: message.threadId, turnId: turnId, itemId: fallbackId)
        })
        guard !replacedFileChanges.isEmpty else { return Array(messages) }

        return messages.filter { message in
            guard message.role == .system, message.kind == .fileChange,
                  let turnId = normalizedHistoryIdentifier(message.turnId),
                  let itemId = normalizedHistoryIdentifier(message.itemId) else {
                return true
            }
            return !replacedFileChanges.contains(
                HistoryFileChangeIdentity(threadId: message.threadId, turnId: turnId, itemId: itemId)
            )
        }
    }

    // Keeps running-thread reopen bounded to the recent transcript tail so A/B switching
    // does not repeatedly reconcile the entire chat while output is still streaming.
    nonisolated static func mergeRecentHistoryWindow(
        _ existing: [CodexMessage],
        _ history: [CodexMessage],
        activeThreadIDs: Set<String>,
        activeTurnIDs: Set<String>? = nil,
        runningThreadIDs: Set<String>,
        windowSize: Int,
        allowsAsyncUserInput: Bool = true
    ) throws -> [CodexMessage] {
        let normalizedWindowSize = max(1, windowSize)
        guard !existing.isEmpty,
              shouldPreferRecentHistoryWindow(
                existingCount: existing.count,
                historyCount: history.count,
                windowSize: normalizedWindowSize
              ) else {
            return try mergeHistoryMessages(
                existing,
                history,
                activeThreadIDs: activeThreadIDs,
                activeTurnIDs: activeTurnIDs,
                runningThreadIDs: runningThreadIDs,
                allowsAsyncUserInput: allowsAsyncUserInput
            )
        }

        let prefixCount = max(existing.count - normalizedWindowSize, 0)
        let recentExisting = Array(existing.suffix(normalizedWindowSize))
        let recentHistory = Array(history.suffix(normalizedWindowSize))
        let stablePrefix = removingReplacedFileChanges(from: existing.prefix(prefixCount), using: recentHistory)
        let mergedTail = try mergeHistoryMessages(
            recentExisting,
            recentHistory,
            activeThreadIDs: activeThreadIDs,
            activeTurnIDs: activeTurnIDs,
            runningThreadIDs: runningThreadIDs,
            allowsAsyncUserInput: allowsAsyncUserInput
        )
        let boundaryOverlapKeys = Set(stablePrefix.suffix(32).map(Self.historyMessageKey))
        let filteredTail = mergedTail.filter { !boundaryOverlapKeys.contains(historyMessageKey(for: $0)) }
        return stablePrefix + filteredTail
    }

    func decodeHistoryTimestamp(from object: [String: JSONValue]) -> Date? {
        let numericKeys = [
            "createdAt",
            "created_at",
            "startedAt",
            "started_at",
            "completedAt",
            "completed_at",
            "endedAt",
            "ended_at",
            "timestamp",
            "time",
            "updatedAt",
            "updated_at",
        ]

        for key in numericKeys {
            if let value = object[key]?.doubleValue {
                if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(value)) {
                    return date
                }
            }
            if let value = object[key]?.intValue {
                if let date = trustedHistoryDate(CodexTimestampParser.decodeUnixTimestamp(Double(value))) {
                    return date
                }
            }
            if let value = object[key]?.stringValue {
                if let parsed = trustedHistoryDate(CodexTimestampParser.parseString(value)) {
                    return parsed
                }
            }
        }

        return nil
    }

    func decodeHistoryTimeZoneIdentifier(from object: [String: JSONValue]) -> String? {
        for key in ["timeZoneIdentifier", "timezoneIdentifier", "timeZone", "timezone", "time_zone"] {
            guard let rawValue = object[key]?.stringValue else {
                continue
            }
            let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedValue.isEmpty,
               TimeZone(identifier: trimmedValue) != nil {
                return trimmedValue
            }
        }
        return nil
    }

    func trustedHistoryDate(_ date: Date?) -> Date? {
        guard let date,
              CodexTimestampParser.isTrustworthyServerDate(date) else {
            return nil
        }
        return date
    }

    func parseHistoryDateString(_ value: String) -> Date? {
        CodexTimestampParser.parseString(value)
    }

    func historyTurnID(from turnObject: [String: JSONValue]) -> String? {
        firstNonEmptyString([
            turnObject["id"]?.stringValue,
            turnObject["turnId"]?.stringValue,
            turnObject["turn_id"]?.stringValue,
        ])
    }

}
