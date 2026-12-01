// FILE: CodexService+MessageMutations.swift
// Purpose: Handles user, system, plan, subagent, and tool activity message mutations and system delta coalescing.
// Layer: Service
// Exports: CodexService message mutation APIs
// Depends on: CodexMessage, JSONValue

import Foundation
import UIKit

extension CodexService {
    // Appends a user message immediately so UI feels instant before server events arrive.
    @discardableResult
    func appendUserMessage(
        threadId: String,
        text: String,
        turnId: String? = nil,
        attachments: [CodexImageAttachment] = [],
        fileMentions: [String] = [],
        skillMentions: [String] = [],
        pluginMentions: [String] = []
    ) -> String {
        let trimmedText = Self.normalizedMessageText(text)
        guard Self.hasMeaningfulHistoryText(trimmedText)
                || !attachments.isEmpty
                || !skillMentions.isEmpty
                || !pluginMentions.isEmpty else {
            return ""
        }

        let message = CodexMessage(
            threadId: threadId,
            role: .user,
            text: trimmedText,
            fileMentions: fileMentions,
            skillMentions: skillMentions,
            pluginMentions: pluginMentions,
            turnId: turnId,
            isStreaming: false,
            deliveryState: .pending,
            attachments: attachments
        )
        appendMessage(message)
        return message.id
    }

    // Upserts a confirmed user row mirrored from a desktop-origin rollout so
    // reopened threads can display the remote prompt immediately without
    // disturbing the phone-native pending-send path.
    func appendConfirmedMirroredUserMessage(
        threadId: String,
        turnId: String?,
        text: String,
        fileMentions: [String] = [],
        attachments: [CodexImageAttachment] = [],
        itemId: String? = nil,
        createdAt: Date? = nil
    ) {
        let trimmedText = Self.normalizedMessageText(text)
        guard Self.hasMeaningfulHistoryText(trimmedText) else {
            return
        }

        // `opencode run` can leave its server title at the generated timestamp.
        // Use the first mirrored prompt as a lightweight sidebar preview; a
        // later real session title still takes precedence over this fallback.
        if let threadIndex = threadIndex(for: threadId),
           threads[threadIndex].runtimeProvider == .opencode,
           threads[threadIndex].displayTitle == CodexThread.defaultDisplayTitle,
           threads[threadIndex].preview?.isEmpty != false {
            let firstLine = trimmedText.components(separatedBy: .newlines).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !firstLine.isEmpty {
                threads[threadIndex].preview = String(firstLine.prefix(100))
            }
        }

        let normalizedItemId = Self.normalizedHistoryIdentifier(itemId)
        let nativeReply = CodexAsyncUserInputProjection.nativeReply(from: trimmedText)
        let localReplyID = nativeReply?.localResponseID(in: messagesByThread[threadId] ?? [])
        if let existingIndex = messagesByThread[threadId]?.lastIndex(where: { candidate in
            guard candidate.role == .user else {
                return false
            }
            if let normalizedItemId,
               Self.normalizedHistoryIdentifier(candidate.itemId) == normalizedItemId {
                return true
            }
            if candidate.id == localReplyID { return true }
            return Self.userMessageMatchesTextForHistory(candidate, text: trimmedText)
                && Self.mirroredUserTurnIdentityAllowsMerge(candidate.turnId, turnId)
        }) {
            var didMutate = false
            if messagesByThread[threadId]?[existingIndex].deliveryState != .confirmed {
                messagesByThread[threadId]?[existingIndex].deliveryState = .confirmed
                didMutate = true
            }
            if let turnId {
                let existingTurnId = messagesByThread[threadId]?[existingIndex].turnId
                if existingTurnId == nil
                    || (Self.isSyntheticDesktopTurnIdentifier(existingTurnId)
                        && !Self.isSyntheticDesktopTurnIdentifier(turnId)) {
                    messagesByThread[threadId]?[existingIndex].turnId = turnId
                    didMutate = true
                }
            }
            if let normalizedItemId {
                let existingItemId = Self.normalizedHistoryIdentifier(messagesByThread[threadId]?[existingIndex].itemId)
                if existingItemId == nil
                    || (Self.isSyntheticDesktopUserItemIdentifier(existingItemId)
                        && !Self.isSyntheticDesktopUserItemIdentifier(normalizedItemId)) {
                    messagesByThread[threadId]?[existingIndex].itemId = normalizedItemId
                    didMutate = true
                }
            }
            if (messagesByThread[threadId]?[existingIndex].fileMentions.isEmpty ?? true), !fileMentions.isEmpty {
                messagesByThread[threadId]?[existingIndex].fileMentions = fileMentions
                didMutate = true
            }
            if let existing = messagesByThread[threadId]?[existingIndex].attachments {
                let updated = CodexImageAttachment.mergingHistory(existing, with: attachments)
                if existing != updated {
                    messagesByThread[threadId]?[existingIndex].attachments = updated
                    didMutate = true
                }
            }
            if let createdAt,
               CodexTimestampParser.isTrustworthyServerDate(createdAt),
               let existingCreatedAt = messagesByThread[threadId]?[existingIndex].createdAt,
               (!CodexTimestampParser.isTrustworthyServerDate(existingCreatedAt)
                    || abs(existingCreatedAt.timeIntervalSince(createdAt)) > 0.5) {
                messagesByThread[threadId]?[existingIndex].createdAt = createdAt
                didMutate = true
            }
            if nativeReply == nil, moveMirroredOpeningUserBeforeTurnOutputIfNeeded(
                threadId: threadId,
                turnId: turnId,
                messageIndex: existingIndex
            ) {
                didMutate = true
            }
            guard didMutate else {
                return
            }
            messagesByThread[threadId]?.sortByOrderIndexIfNeeded()
            persistMessages()
            updateCurrentOutput(for: threadId)
            return
        }

        let orderIndex = nativeReply == nil ? reserveMirroredOpeningUserOrderIndex(threadId: threadId, turnId: turnId) : nil
        appendMessage(
            CodexMessage(
                threadId: threadId,
                role: .user,
                text: trimmedText,
                fileMentions: fileMentions,
                createdAt: createdAt ?? Date(),
                turnId: turnId,
                itemId: normalizedItemId,
                deliveryState: .confirmed,
                attachments: attachments,
                orderIndex: orderIndex
            )
        )
    }

    // Desktop rollout mirrors can deliver assistant output before the opening user event.
    // Reserve the first same-turn slot so the phone timeline matches the Mac transcript.
    private func reserveMirroredOpeningUserOrderIndex(threadId: String, turnId: String?) -> Int? {
        guard let turnAnchor = mirroredOpeningUserAnchor(threadId: threadId, turnId: turnId) else {
            return nil
        }

        guard let indices = messagesByThread[threadId]?.indices else {
            return turnAnchor
        }

        for index in indices {
            guard let currentOrder = messagesByThread[threadId]?[index].orderIndex,
                  currentOrder >= turnAnchor else {
                continue
            }
            messagesByThread[threadId]?[index].orderIndex = currentOrder + 1
        }
        // Only this thread's indices moved; other threads cannot raise the max.
        CodexMessageOrderCounter.seed(fromThreadMessages: messagesByThread[threadId] ?? [])
        return turnAnchor
    }

    // Repositions an already-created mirrored opener without moving real steer prompts.
    private func moveMirroredOpeningUserBeforeTurnOutputIfNeeded(
        threadId: String,
        turnId: String?,
        messageIndex: Int
    ) -> Bool {
        guard let threadMessages = messagesByThread[threadId],
              threadMessages.indices.contains(messageIndex),
              let turnAnchor = mirroredOpeningUserAnchor(
                threadId: threadId,
                turnId: turnId,
                existingMessageID: threadMessages[messageIndex].id
              ),
              threadMessages[messageIndex].orderIndex > turnAnchor else {
            return false
        }

        let previousOrder = threadMessages[messageIndex].orderIndex
        for index in threadMessages.indices where index != messageIndex {
            guard let currentOrder = messagesByThread[threadId]?[index].orderIndex,
                  currentOrder >= turnAnchor,
                  currentOrder < previousOrder else {
                continue
            }
            messagesByThread[threadId]?[index].orderIndex = currentOrder + 1
        }
        messagesByThread[threadId]?[messageIndex].orderIndex = turnAnchor
        return true
    }

    // Returns the first output slot only when this turn has no other user row.
    // Multiple user rows mean an in-turn steer, where chronological order is intentional.
    private func mirroredOpeningUserAnchor(
        threadId: String,
        turnId: String?,
        existingMessageID: String? = nil
    ) -> Int? {
        guard let turnId, !turnId.isEmpty,
              let threadMessages = messagesByThread[threadId] else {
            return nil
        }

        var firstOutputOrder: Int?
        for message in threadMessages where message.turnId == turnId {
            if message.id == existingMessageID {
                continue
            }
            if message.role == .user {
                return nil
            }
            firstOutputOrder = min(firstOutputOrder ?? message.orderIndex, message.orderIndex)
        }
        return firstOutputOrder
    }

    // Appends a system message in the current thread timeline.
    func appendSystemMessage(
        threadId: String,
        text: String,
        turnId: String? = nil,
        itemId: String? = nil,
        kind: CodexMessageKind = .chat,
        isStreaming: Bool = false
    ) {
        let trimmedText = Self.normalizedMessageText(text)
        let effectiveIsStreaming = isStreaming && !isApplyingReplayedBridgeEvent
        guard Self.hasMeaningfulHistoryText(trimmedText) || effectiveIsStreaming else {
            return
        }
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]

        if kind == .fileChange,
           let resolvedTurnId, !resolvedTurnId.isEmpty,
           var threadMessages = messagesByThread[threadId] {
            let incomingPathKeys = normalizedFileChangePathKeys(from: trimmedText)
            let isSnapshotPayload = isFileChangeSnapshotPayload(trimmedText)

            var targetIndex: Int?
            if !incomingPathKeys.isEmpty {
                targetIndex = threadMessages.indices.reversed().first(where: { index in
                    let candidate = threadMessages[index]
                    guard candidate.role == .system,
                          candidate.kind == .fileChange,
                          (candidate.turnId == resolvedTurnId
                              || (candidate.turnId == nil
                                  && turnlessFileChangeRowBelongsToTurn(candidate, threadId: threadId, turnId: resolvedTurnId))) else {
                        return false
                    }
                    let candidatePathKeys = normalizedFileChangePathKeys(from: candidate.text)
                    return !candidatePathKeys.isDisjoint(with: incomingPathKeys)
                })
            } else if isSnapshotPayload,
                      let existingID = uniqueFileChangeMessageIDForTurn(
                          threadId: threadId,
                          turnId: resolvedTurnId,
                          allowsTurnlessFallback: true
                      ) {
                targetIndex = threadMessages.firstIndex(where: { $0.id == existingID })
            }

            if targetIndex == nil {
                targetIndex = threadMessages.indices.reversed().first(where: { index in
                    let candidate = threadMessages[index]
                    return candidate.role == .system
                        && candidate.kind == .fileChange
                        && candidate.turnId == resolvedTurnId
                        && candidate.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit
                        && Self.normalizedMessageText(candidate.text) == trimmedText
                })
            }

            if let targetIndex {
                let existingText = threadMessages[targetIndex].text
                let nextText: String
                if isSnapshotPayload {
                    nextText = trimmedText
                } else {
                    nextText = mergeAssistantDelta(existingText: existingText, incomingDelta: trimmedText)
                }
                threadMessages[targetIndex].text = nextText
                threadMessages[targetIndex].isStreaming = effectiveIsStreaming
                threadMessages[targetIndex].turnId = resolvedTurnId
                if threadMessages[targetIndex].itemId == nil {
                    threadMessages[targetIndex].itemId = itemId
                }
                pruneDuplicateSystemRows(
                    in: &threadMessages,
                    keepIndex: targetIndex,
                    kind: .fileChange,
                    turnId: resolvedTurnId,
                    fileChangePathKeys: incomingPathKeys
                )
                // Preserve the row's original timeline slot. The render reducer handles
                // trailing file-change cards inside their own turn without crossing later users.
                threadMessages.sortByOrderIndexIfNeeded()
                messagesByThread[threadId] = threadMessages
                persistMessages()
                updateCurrentOutput(for: threadId)
                return
            }
        }

        appendMessage(
            CodexMessage(
                threadId: threadId,
                role: .system,
                kind: kind,
                text: trimmedText,
                turnId: resolvedTurnId,
                itemId: itemId,
                isStreaming: effectiveIsStreaming,
                deliveryState: .confirmed
            )
        )
    }

    // Upserts the inline plan card so streamed deltas and final plan text stay on one row.
    func upsertPlanMessage(
        threadId: String,
        turnId: String?,
        itemId: String?,
        text: String? = nil,
        explanation: String? = nil,
        steps: [CodexPlanStep]? = nil,
        isStreaming: Bool,
        planPresentation: CodexPlanPresentation
    ) {
        preparePlanItemIdentityForUpsert(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            planPresentation: planPresentation
        )

        if let itemId, !itemId.isEmpty {
            upsertStreamingSystemItemMessage(
                threadId: threadId,
                turnId: turnId,
                itemId: itemId,
                kind: .plan,
                text: text ?? "",
                isStreaming: isStreaming
            )
        } else if let turnId, !turnId.isEmpty {
            upsertStreamingSystemTurnMessage(
                threadId: threadId,
                turnId: turnId,
                kind: .plan,
                text: text ?? "",
                isStreaming: isStreaming
            )
        } else {
            appendSystemMessage(
                threadId: threadId,
                text: text ?? "",
                turnId: turnId,
                itemId: itemId,
                kind: .plan,
                isStreaming: isStreaming
            )
        }

        guard let messageIndex = findLatestPlanMessageIndex(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            planPresentation: planPresentation
        ) else {
            return
        }

        var planState = messagesByThread[threadId]?[messageIndex].planState ?? CodexPlanState()
        if let explanation {
            let trimmedExplanation = explanation.trimmingCharacters(in: .whitespacesAndNewlines)
            planState.explanation = trimmedExplanation.isEmpty ? nil : trimmedExplanation
        }
        if let steps {
            planState.steps = steps
        }
        messagesByThread[threadId]?[messageIndex].planState = planState
        messagesByThread[threadId]?[messageIndex].planPresentation = resolvedPlanPresentation(
            requested: planPresentation,
            turnId: turnId,
            threadId: threadId
        )
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: messageIndex)
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    // Progress is one mutable plan snapshot per turn. Canonical history can
    // promote its identity while replay still emits an older placeholder/call id,
    // so bind every known alias to the one surviving row without downgrading the
    // canonical todo-list identity.
    private func preparePlanItemIdentityForUpsert(
        threadId: String,
        turnId: String?,
        itemId: String?,
        planPresentation: CodexPlanPresentation
    ) {
        guard let resolvedTurnId = normalizedStreamingItemID(turnId) else {
            return
        }

        let syntheticItemId = syntheticStreamingItemId(turnId: resolvedTurnId, kind: .plan)
        let syntheticKey = streamingItemMessageKey(threadId: threadId, itemId: syntheticItemId)

        guard planPresentation == .progress else {
            // A result-plan item is a separate row. Do not let a progress alias
            // capture it merely because both items belong to the same turn.
            if let mappedID = streamingSystemMessageByItemID[syntheticKey],
               let mappedIndex = findMessageIndex(threadId: threadId, messageId: mappedID),
               messagesByThread[threadId]?[mappedIndex].resolvedPlanPresentation == .progress {
                streamingSystemMessageByItemID.removeValue(forKey: syntheticKey)
            }
            return
        }

        let candidateIndices = messagesByThread[threadId]?.indices.filter { index in
            guard let candidate = messagesByThread[threadId]?[index] else {
                return false
            }
            return candidate.role == .system
                && candidate.kind == .plan
                && normalizedStreamingItemID(candidate.turnId) == resolvedTurnId
                && candidate.resolvedPlanPresentation == .progress
        } ?? []
        guard candidateIndices.count == 1,
              let candidateIndex = candidateIndices.first,
              let candidate = messagesByThread[threadId]?[candidateIndex] else {
            // A synthetic alias owned by a result row (or one ambiguous progress
            // row among several) must not capture this progress update.
            streamingSystemMessageByItemID.removeValue(forKey: syntheticKey)
            return
        }

        let incomingItemId = normalizedStreamingItemID(itemId)
        let existingItemId = normalizedStreamingItemID(candidate.itemId)
        if let existingItemId {
            streamingSystemMessageByItemID[
                streamingItemMessageKey(threadId: threadId, itemId: existingItemId)
            ] = candidate.id
        }
        if let incomingItemId {
            streamingSystemMessageByItemID[
                streamingItemMessageKey(threadId: threadId, itemId: incomingItemId)
            ] = candidate.id
        }
        streamingSystemMessageByItemID[syntheticKey] = candidate.id

        guard let incomingItemId,
              incomingItemId != existingItemId,
              shouldAdoptIncomingProgressPlanItemID(
                existingItemId: existingItemId,
                incomingItemId: incomingItemId
              ) else {
            return
        }
        messagesByThread[threadId]?[candidateIndex].itemId = incomingItemId
    }

    private func shouldAdoptIncomingProgressPlanItemID(
        existingItemId: String?,
        incomingItemId: String
    ) -> Bool {
        guard let existingItemId else {
            return true
        }
        if incomingItemId.hasPrefix("todo-list-") {
            return !existingItemId.hasPrefix("todo-list-")
        }
        return Self.isProvisionalSystemItemIdentifier(existingItemId)
            && !Self.isProvisionalSystemItemIdentifier(incomingItemId)
    }

    // Completes a streamed plan without creating a placeholder or replacing its
    // meaningful delta text when the terminal lifecycle payload is empty.
    @discardableResult
    func finalizeExistingPlanMessage(
        threadId: String,
        turnId: String?,
        itemId: String?
    ) -> Bool {
        guard let messageIndex = findLatestPlanMessageIndex(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            planPresentation: .resultStreaming
        ),
        let message = messagesByThread[threadId]?[messageIndex],
        message.role == .system,
        message.kind == .plan else {
            return false
        }

        messagesByThread[threadId]?[messageIndex].isStreaming = false
        messagesByThread[threadId]?[messageIndex].planPresentation = resolvedPlanPresentation(
            requested: .resultCompletedItem,
            turnId: turnId,
            threadId: threadId
        )
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: messageIndex)

        // One row can be reachable through both a synthetic turn key and a real
        // item key, so clear every alias once its lifecycle is complete.
        streamingSystemMessageByItemID = streamingSystemMessageByItemID.filter { _, messageID in
            messageID != message.id
        }
        persistMessages()
        updateCurrentOutput(for: threadId)
        return true
    }

    // Keeps multi-agent orchestration events on a single structured timeline row.
    func upsertSubagentActionMessage(
        threadId: String,
        turnId: String?,
        itemId: String?,
        action: CodexSubagentAction,
        isStreaming: Bool
    ) {
        let summaryText = action.summaryText
        registerSubagentThreads(action: action, parentThreadId: threadId)
        let resolvedItemId = resolvedSubagentActionItemId(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            action: action
        )

        if let resolvedItemId, !resolvedItemId.isEmpty {
            upsertStreamingSystemItemMessage(
                threadId: threadId,
                turnId: turnId,
                itemId: resolvedItemId,
                kind: .subagentAction,
                text: summaryText,
                isStreaming: isStreaming
            )
        } else {
            appendSystemMessage(
                threadId: threadId,
                text: summaryText,
                turnId: turnId,
                itemId: resolvedItemId,
                kind: .subagentAction,
                isStreaming: isStreaming
            )
        }

        guard let messageIndex = findLatestSubagentActionMessageIndex(
            threadId: threadId,
            turnId: turnId,
            itemId: resolvedItemId
        ) else {
            return
        }

        messagesByThread[threadId]?[messageIndex].text = summaryText
        messagesByThread[threadId]?[messageIndex].subagentAction = action
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    private func resolvedSubagentActionItemId(
        threadId: String,
        turnId: String?,
        itemId: String?,
        action: CodexSubagentAction
    ) -> String? {
        if let itemId = normalizedStreamingItemID(itemId) {
            if let turnId = normalizedStreamingItemID(turnId), !turnId.isEmpty {
                rebindMatchingSyntheticSubagentActionMessageIfNeeded(
                    threadId: threadId,
                    turnId: turnId,
                    realItemId: itemId,
                    action: action
                )
            }
            return itemId
        }

        guard let turnId = normalizedStreamingItemID(turnId), !turnId.isEmpty else {
            return nil
        }

        if let existingItemId = matchingSubagentActionMessage(
            threadId: threadId,
            turnId: turnId,
            action: action
        )?.itemId {
            return existingItemId
        }

        return nextSyntheticSubagentActionItemId(threadId: threadId, turnId: turnId)
    }

    private func matchingSubagentActionMessage(
        threadId: String,
        turnId: String,
        action: CodexSubagentAction
    ) -> CodexMessage? {
        let incomingPrompt = normalizedIdentifier(action.prompt)
        let incomingModel = normalizedIdentifier(action.model)

        return messagesByThread[threadId]?.reversed().first(where: { candidate in
            guard candidate.role == .system,
                  candidate.kind == .subagentAction,
                  candidate.turnId == turnId,
                  let candidateAction = candidate.subagentAction,
                  candidateAction.normalizedTool == action.normalizedTool else {
                return false
            }

            guard candidate.isStreaming,
                  candidate.text == action.summaryText else {
                return false
            }

            let candidatePrompt = normalizedIdentifier(candidateAction.prompt)
            let candidateModel = normalizedIdentifier(candidateAction.model)
            if let incomingPrompt, incomingPrompt == candidatePrompt {
                return true
            }
            if incomingPrompt == nil,
               let incomingModel,
               incomingModel == candidateModel {
                return true
            }

            return false
        })
    }

    private func nextSyntheticSubagentActionItemId(threadId: String, turnId: String) -> String {
        let prefix = syntheticSubagentActionItemIdPrefix(turnId: turnId)
        let existingCount = messagesByThread[threadId]?.reduce(into: 0) { count, candidate in
            guard candidate.role == .system,
                  candidate.kind == .subagentAction,
                  candidate.turnId == turnId,
                  candidate.itemId?.hasPrefix(prefix) == true else {
                return
            }
            count += 1
        } ?? 0

        return "\(prefix)\(existingCount + 1)"
    }

    private func rebindMatchingSyntheticSubagentActionMessageIfNeeded(
        threadId: String,
        turnId: String,
        realItemId: String,
        action: CodexSubagentAction
    ) {
        let realKey = streamingItemMessageKey(threadId: threadId, itemId: realItemId)
        guard streamingSystemMessageByItemID[realKey] == nil,
              let existing = matchingSubagentActionMessage(threadId: threadId, turnId: turnId, action: action),
              let existingItemId = normalizedStreamingItemID(existing.itemId),
              existingItemId.hasPrefix(syntheticSubagentActionItemIdPrefix(turnId: turnId)),
              let messageIndex = findMessageIndex(threadId: threadId, messageId: existing.id) else {
            return
        }

        let existingKey = streamingItemMessageKey(threadId: threadId, itemId: existingItemId)
        messagesByThread[threadId]?[messageIndex].itemId = realItemId
        if let existingMessageId = streamingSystemMessageByItemID[existingKey] {
            streamingSystemMessageByItemID[realKey] = existingMessageId
            streamingSystemMessageByItemID.removeValue(forKey: existingKey)
        }
    }

    // Adds or refreshes an inline structured question card for plan mode clarification requests.
    func upsertStructuredUserInputPrompt(
        threadId: String,
        turnId: String?,
        itemId: String,
        request: CodexStructuredUserInputRequest
    ) {
        let fallbackText = request.questions
            .map { question in
                let header = question.header.trimmingCharacters(in: .whitespacesAndNewlines)
                let prompt = question.question.trimmingCharacters(in: .whitespacesAndNewlines)
                if header.isEmpty {
                    return prompt
                }
                return "\(header)\n\(prompt)"
            }
            .joined(separator: "\n\n")

        if let existingIndex = messagesByThread[threadId]?.indices.reversed().first(where: { index in
            let candidate = messagesByThread[threadId]?[index]
            return candidate?.role == .system
                && candidate?.kind == .userInputPrompt
                && candidate?.structuredUserInputRequest?.requestID == request.requestID
        }) {
            messagesByThread[threadId]?[existingIndex].text = fallbackText
            messagesByThread[threadId]?[existingIndex].turnId = turnId ?? messagesByThread[threadId]?[existingIndex].turnId
            messagesByThread[threadId]?[existingIndex].itemId = itemId
            messagesByThread[threadId]?[existingIndex].structuredUserInputRequest = request
            persistMessages()
            updateCurrentOutput(for: threadId)
            return
        }

        appendMessage(
            CodexMessage(
                threadId: threadId,
                role: .system,
                kind: .userInputPrompt,
                text: fallbackText,
                turnId: turnId,
                itemId: itemId,
                structuredUserInputRequest: request
            )
        )
    }

    // Removes resolved inline prompt cards once the server confirms the request lifecycle ended.
    func removeStructuredUserInputPrompt(requestID: JSONValue, threadIdHint: String? = nil) {
        let threadIDs = threadIdHint.map { [$0] } ?? Array(messagesByThread.keys)
        var didMutate = false

        for threadId in threadIDs {
            guard var threadMessages = messagesByThread[threadId] else {
                continue
            }

            let previousCount = threadMessages.count
            threadMessages.removeAll { message in
                message.kind == .userInputPrompt
                    && message.structuredUserInputRequest?.requestID == requestID
            }

            if threadMessages.count != previousCount {
                messagesByThread[threadId] = threadMessages
                didMutate = true
            }
        }

        guard didMutate else {
            return
        }

        persistMessages()
        if let activeThreadId {
            updateCurrentOutput(for: activeThreadId)
        }
    }

    // Clears all unresolved structured prompts in a thread when the user exits native plan mode.
    func removeAllStructuredUserInputPrompts(threadId: String) {
        guard var threadMessages = messagesByThread[threadId] else {
            return
        }

        let previousCount = threadMessages.count
        threadMessages.removeAll { message in
            message.kind == .userInputPrompt
        }

        guard threadMessages.count != previousCount else {
            return
        }

        messagesByThread[threadId] = threadMessages
        persistMessages()
        if let activeThreadId {
            updateCurrentOutput(for: activeThreadId)
        }
    }

    // Persists a hidden push-reset marker across all threads bound to the same repo.
    func appendHiddenPushResetMarkers(
        threadId: String,
        workingDirectory: String?,
        branch: String,
        remote: String?
    ) {
        let normalizedThreadID = threadId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedThreadID.isEmpty else {
            return
        }

        let normalizedWorkingDirectory = normalizeWorkingDirectoryForPushReset(workingDirectory)
        let relatedThreadIDs: [String]
        if let normalizedWorkingDirectory {
            relatedThreadIDs = threads
                .filter { normalizeWorkingDirectoryForPushReset($0.gitWorkingDirectory) == normalizedWorkingDirectory }
                .map(\.id)
        } else {
            relatedThreadIDs = []
        }

        let targetThreadIDs = Set(relatedThreadIDs + [normalizedThreadID])
        for targetThreadID in targetThreadIDs {
            appendSystemMessage(
                threadId: targetThreadID,
                text: TurnSessionDiffResetMarker.text(branch: branch, remote: remote),
                itemId: TurnSessionDiffResetMarker.manualPushItemID
            )
        }
    }

    // Appends one concise activity line into the active thinking row for a turn.
    func appendThinkingActivityLine(
        threadId: String,
        turnId: String?,
        line: String
    ) {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLine.isEmpty else {
            return
        }
        let isTurnActive = isTurnActiveForThinkingActivity(threadId: threadId, turnId: turnId)

        let existingMessages = messagesByThread[threadId] ?? []
        let targetIndex = thinkingActivityTargetIndex(
            in: existingMessages,
            turnId: turnId
        )

        // Late activity lines can arrive after turn/completed without turnId.
        // If there is no existing thinking row to merge into, ignore them instead
        // of creating a new trailing thinking block below the final assistant reply.
        let hasExplicitTurnId = turnId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if !isTurnActive, targetIndex == nil, !hasExplicitTurnId {
            return
        }

        if let targetIndex {
            var threadMessages = existingMessages
            guard threadMessages[targetIndex].text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
                return
            }
            let existingText = Self.normalizedMessageText(threadMessages[targetIndex].text)
            guard !containsCaseInsensitiveLine(trimmedLine, in: existingText) else {
                return
            }

            let updatedText = existingText.isEmpty
                ? trimmedLine
                : "\(existingText)\n\(trimmedLine)"
            threadMessages[targetIndex].text = updatedText
            threadMessages[targetIndex].isStreaming = threadMessages[targetIndex].isStreaming || isTurnActive
            if threadMessages[targetIndex].turnId == nil, let turnId, !turnId.isEmpty {
                threadMessages[targetIndex].turnId = turnId
            }
            messagesByThread[threadId] = threadMessages
            persistMessages()
            updateStreamingSystemOutput(
                for: threadId,
                messageId: threadMessages[targetIndex].id,
                rawMessageIndex: targetIndex
            )
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: trimmedLine,
            turnId: turnId,
            kind: .thinking,
            isStreaming: isTurnActive
        )
    }

    // Routes generic technical activity through its own compact system row instead of thinking.
    func appendToolActivityLine(
        threadId: String,
        turnId: String?,
        line: String
    ) {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLine.isEmpty else {
            return
        }

        let isTurnActive = isTurnActiveForThinkingActivity(threadId: threadId, turnId: turnId)
        let existingMessages = messagesByThread[threadId] ?? []
        let targetIndex = toolActivityTargetIndex(in: existingMessages, turnId: turnId)

        let hasExplicitTurnId = turnId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if !isTurnActive, targetIndex == nil, !hasExplicitTurnId {
            return
        }

        if let targetIndex {
            var threadMessages = existingMessages
            let existingText = threadMessages[targetIndex].text
            let mergedText = mergeToolActivityText(
                existing: existingText,
                incoming: trimmedLine
            )
            guard mergedText != existingText else {
                return
            }

            threadMessages[targetIndex].text = mergedText
            threadMessages[targetIndex].isStreaming = threadMessages[targetIndex].isStreaming || isTurnActive
            if threadMessages[targetIndex].turnId == nil, let turnId, !turnId.isEmpty {
                threadMessages[targetIndex].turnId = turnId
            }
            messagesByThread[threadId] = threadMessages
            persistMessages()
            updateCurrentOutput(for: threadId)
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: trimmedLine,
            turnId: turnId,
            kind: .toolActivity,
            isStreaming: isTurnActive
        )
    }

    // Reuses only the latest tool-activity row inside the current system segment so
    // late legacy events do not rewrite rows that now sit above assistant content.
    func toolActivityTargetIndex(in messages: [CodexMessage], turnId: String?) -> Int? {
        for index in messages.indices.reversed() {
            let candidate = messages[index]
            if candidate.role == .assistant || candidate.role == .user {
                break
            }

            guard candidate.role == .system, candidate.kind == .toolActivity else {
                continue
            }

            if let turnId, !turnId.isEmpty {
                if candidate.turnId == turnId || candidate.turnId == nil {
                    return index
                }
                continue
            }

            if candidate.isStreaming {
                return index
            }
        }

        return nil
    }

    private func normalizeWorkingDirectoryForPushReset(_ rawValue: String?) -> String? {
        guard let rawValue else {
            return nil
        }

        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if trimmed == "/" {
            return trimmed
        }

        var normalized = trimmed
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }

        return normalized.isEmpty ? "/" : normalized
    }

    // Creates/updates a streaming system item message (thinking/toolActivity/fileChange/commandExecution).
    func upsertStreamingSystemItemMessage(
        threadId: String,
        turnId: String?,
        itemId: String,
        kind: CodexMessageKind,
        text: String,
        isStreaming: Bool
    ) {
        let effectiveIsStreaming = isStreaming && !isApplyingReplayedBridgeEvent
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]
        let key = streamingItemMessageKey(threadId: threadId, itemId: itemId)
        let syntheticItemId = resolvedTurnId.map { syntheticStreamingItemId(turnId: $0, kind: kind) }
        let syntheticKey = syntheticItemId.map { streamingItemMessageKey(threadId: threadId, itemId: $0) }
        let incomingFileChangePathKeys = kind == .fileChange
            ? normalizedFileChangePathKeys(from: text)
            : Set<String>()
        let incomingCommandKey = kind == .commandExecution
            ? commandExecutionPreviewKey(from: text)
            : nil
        let incomingToolActivityKey = kind == .toolActivity
            ? toolActivityPreviewKey(from: text)
            : nil
        if let mappedID = streamingSystemMessageByItemID[key],
           findMessageIndex(threadId: threadId, messageId: mappedID) == nil {
            streamingSystemMessageByItemID.removeValue(forKey: key)
        }
        if let syntheticKey,
           let mappedID = streamingSystemMessageByItemID[syntheticKey],
           findMessageIndex(threadId: threadId, messageId: mappedID) == nil {
            streamingSystemMessageByItemID.removeValue(forKey: syntheticKey)
        }
        let messageID: String?
        if let existingMessageID = streamingSystemMessageByItemID[key] {
            messageID = existingMessageID
        } else if let normalizedIncomingItemID = normalizedStreamingItemID(itemId),
                  let persistedMessage = messagesByThread[threadId]?
                    .filter({ candidate in
                        guard candidate.role == .system,
                              candidate.kind == kind || candidate.kind == .chat,
                              let candidateItemID = normalizedStreamingItemID(candidate.itemId) else {
                            return false
                        }
                        return candidateItemID == normalizedIncomingItemID
                    })
                    .min(by: { $0.orderIndex < $1.orderIndex }) {
            // Process relaunch clears the in-memory item lookup, but persisted
            // provider identity is still exact. Rehydrate it before any semantic
            // fallback so replayed completions update the original row in place.
            streamingSystemMessageByItemID[key] = persistedMessage.id
            if let syntheticKey {
                streamingSystemMessageByItemID[syntheticKey] = persistedMessage.id
            }
            messageID = persistedMessage.id
        } else if let syntheticKey,
                  kind != .commandExecution,
                  let migratedMessageID = streamingSystemMessageByItemID[syntheticKey],
                  canReuseSyntheticSystemItemAlias(
                    threadId: threadId,
                    messageId: migratedMessageID,
                    incomingItemId: itemId,
                    kind: kind
                  ) {
            // Rebind the synthetic turn key to the real item id once the server starts sending it.
            streamingSystemMessageByItemID[key] = migratedMessageID
            streamingSystemMessageByItemID.removeValue(forKey: syntheticKey)
            messageID = migratedMessageID
        } else if kind == .commandExecution,
                  let resolvedTurnId, !resolvedTurnId.isEmpty,
                  let incomingCommandKey {
            let matchingRows = (messagesByThread[threadId] ?? []).filter { candidate in
                guard candidate.role == .system,
                      candidate.kind == .commandExecution,
                      candidate.turnId == resolvedTurnId,
                      Self.isProvisionalSystemItemIdentifier(candidate.itemId)
                        || Self.isProvisionalSystemItemIdentifier(itemId),
                      let candidateKey = commandExecutionPreviewKey(from: candidate.text) else {
                    return false
                }
                return candidateKey == incomingCommandKey
            }
            if matchingRows.count == 1, let existingMessageID = matchingRows.first?.id {
                streamingSystemMessageByItemID[key] = existingMessageID
                if let syntheticKey {
                    streamingSystemMessageByItemID[syntheticKey] = existingMessageID
                }
                messageID = existingMessageID
            } else {
                messageID = nil
            }
        } else if kind == .toolActivity,
                  let resolvedTurnId, !resolvedTurnId.isEmpty,
                  let incomingToolActivityKey {
            let matchingRows = (messagesByThread[threadId] ?? []).filter { candidate in
                guard candidate.role == .system,
                      candidate.kind == .toolActivity,
                      candidate.turnId == resolvedTurnId,
                      let candidateKey = toolActivityPreviewKey(from: candidate.text),
                      canReuseLiveToolActivityRow(candidate, incomingItemId: itemId) else {
                    return false
                }
                return candidateKey == incomingToolActivityKey
            }

            if matchingRows.count == 1, let existingMessageID = matchingRows.first?.id {
                streamingSystemMessageByItemID[key] = existingMessageID
                if let syntheticKey {
                    streamingSystemMessageByItemID[syntheticKey] = existingMessageID
                }
                messageID = existingMessageID
            } else {
                messageID = nil
            }
        } else if kind == .fileChange,
                  let resolvedTurnId, !resolvedTurnId.isEmpty,
                  !incomingFileChangePathKeys.isEmpty,
                  let existingMessageID = messagesByThread[threadId]?.reversed().first(where: { candidate in
                      guard candidate.role == .system,
                            candidate.kind == .fileChange,
                            (candidate.turnId == resolvedTurnId
                                || (candidate.turnId == nil
                                    && turnlessFileChangeRowBelongsToTurn(candidate, threadId: threadId, turnId: resolvedTurnId))) else {
                          return false
                      }
                      let candidateKeys = normalizedFileChangePathKeys(from: candidate.text)
                      return !candidateKeys.isDisjoint(with: incomingFileChangePathKeys)
                  })?.id {
            // Some runtimes emit multiple file-change item ids for the same file in one turn.
            // Rebind them to one UI row keyed by path to avoid duplicate "Edited/Diff/Push" cards.
            streamingSystemMessageByItemID[key] = existingMessageID
            if let syntheticKey {
                streamingSystemMessageByItemID[syntheticKey] = existingMessageID
            }
            messageID = existingMessageID
        } else if kind == .fileChange,
                  let resolvedTurnId, !resolvedTurnId.isEmpty,
                  incomingFileChangePathKeys.isEmpty,
                  isFileChangeSnapshotPayload(text),
                  let existingMessageID = uniqueFileChangeMessageIDForTurn(
                      threadId: threadId,
                      turnId: resolvedTurnId,
                      allowsTurnlessFallback: true
                  ) {
            // Fallback: if payload has no extractable path and there's only one file-change row
            // in this turn, treat it as the same row instead of creating duplicates.
            streamingSystemMessageByItemID[key] = existingMessageID
            if let syntheticKey {
                streamingSystemMessageByItemID[syntheticKey] = existingMessageID
            }
            messageID = existingMessageID
        } else if kind == .thinking,
                  let resolvedTurnId, !resolvedTurnId.isEmpty,
                  let existingMessageID = uniqueProvisionalThinkingRowID(
                      threadId: threadId,
                      turnId: resolvedTurnId
                  ) {
            // Rollout mirrors aggregate a turn's reasoning under one synthetic
            // "rollout-thinking:" id while IPC mirrors stream real per-item ids.
            // When the live sources alternate mid-turn, rebind instead of
            // stacking a second "Thinking..." row for the same turn.
            streamingSystemMessageByItemID[key] = existingMessageID
            if let syntheticKey {
                streamingSystemMessageByItemID[syntheticKey] = existingMessageID
            }
            messageID = existingMessageID
        } else {
            messageID = nil
        }

        if let messageID,
           let index = findMessageIndex(threadId: threadId, messageId: messageID) {
            let incoming = text
            let incomingTrimmed = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
            let isFileChangeSnapshot = kind == .fileChange
                && isFileChangeSnapshotPayload(incomingTrimmed)
            if !incomingTrimmed.isEmpty {
                let existing = messagesByThread[threadId]?[index].text ?? ""
                let existingTrimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
                if kind == .commandExecution {
                    // Command status rows are snapshots ("running" -> "completed"), not deltas.
                    messagesByThread[threadId]?[index].text = incomingTrimmed
                } else if kind == .toolActivity {
                    messagesByThread[threadId]?[index].text = mergeToolActivityText(
                        existing: existing,
                        incoming: incoming
                    )
                } else {
                    if isStreamingPlaceholder(incomingTrimmed, for: kind)
                        && !existingTrimmed.isEmpty
                        && !isStreamingPlaceholder(existingTrimmed, for: kind) {
                        // Ignore completion placeholders when we already have real streamed content.
                    } else if isStreamingPlaceholder(existingTrimmed, for: kind) {
                        // Replace placeholder labels with real content.
                        messagesByThread[threadId]?[index].text = incoming
                    } else if !effectiveIsStreaming || isFileChangeSnapshot {
                        // Completed item payloads are authoritative snapshots; replace streamed deltas.
                        messagesByThread[threadId]?[index].text = incoming
                    } else {
                        let merged = mergeAssistantDelta(existingText: existing, incomingDelta: incoming)
                        messagesByThread[threadId]?[index].text = merged
                    }
                }
            }

            messagesByThread[threadId]?[index].kind = kind
            messagesByThread[threadId]?[index].isStreaming = effectiveIsStreaming
            if let resolvedTurnId, messagesByThread[threadId]?[index].turnId == nil {
                messagesByThread[threadId]?[index].turnId = resolvedTurnId
            }
            if let syntheticItemId,
               messagesByThread[threadId]?[index].itemId == syntheticItemId {
                messagesByThread[threadId]?[index].itemId = itemId
            } else if messagesByThread[threadId]?[index].itemId == nil {
                messagesByThread[threadId]?[index].itemId = itemId
            } else if kind == .thinking,
                      Self.isProvisionalThinkingIdentifier(messagesByThread[threadId]?[index].itemId),
                      !Self.isProvisionalThinkingIdentifier(itemId) {
                // Adopt the real reasoning identity so a later real section opens
                // its own row instead of overwriting this one through the fallback.
                messagesByThread[threadId]?[index].itemId = itemId
            } else if kind == .commandExecution,
                      Self.isProvisionalSystemItemIdentifier(messagesByThread[threadId]?[index].itemId),
                      !Self.isProvisionalSystemItemIdentifier(itemId) {
                messagesByThread[threadId]?[index].itemId = itemId
            }
            if var threadMessages = messagesByThread[threadId],
               let refreshedIndex = threadMessages.indices.first(where: { threadMessages[$0].id == messageID }) {
                let keepID = threadMessages[refreshedIndex].id
                var finalRawIndex: Int?
                if let resolvedTurnId {
                    if kind == .fileChange {
                        pruneDuplicateSystemRows(
                            in: &threadMessages,
                            keepIndex: refreshedIndex,
                            kind: .fileChange,
                            turnId: resolvedTurnId,
                            fileChangePathKeys: incomingFileChangePathKeys,
                            isAuthoritativeFileChangeSnapshot: isFileChangeSnapshot
                        )
                    } else if kind == .commandExecution,
                              let incomingCommandKey {
                        pruneDuplicateSystemRows(
                            in: &threadMessages,
                            keepIndex: refreshedIndex,
                            kind: .commandExecution,
                            turnId: resolvedTurnId,
                            commandKey: incomingCommandKey
                        )
                    } else if kind == .toolActivity,
                              let incomingToolActivityKey {
                        pruneDuplicateSystemRows(
                            in: &threadMessages,
                            keepIndex: refreshedIndex,
                            kind: .toolActivity,
                            turnId: resolvedTurnId,
                            toolActivityKey: incomingToolActivityKey
                        )
                    }
                }
                if let normalizedIncomingItemID = normalizedStreamingItemID(itemId) {
                    let duplicateRows = threadMessages.filter { candidate in
                        guard candidate.id != keepID,
                              candidate.role == .system,
                              candidate.kind == kind || candidate.kind == .chat,
                              let candidateItemID = normalizedStreamingItemID(candidate.itemId) else {
                            return false
                        }
                        return candidateItemID == normalizedIncomingItemID
                    }
                    if let keepIndex = threadMessages.firstIndex(where: { $0.id == keepID }) {
                        let shouldSalvageDuplicateText = incomingTrimmed.isEmpty
                            || isStreamingPlaceholder(incomingTrimmed, for: kind)
                        for duplicate in duplicateRows {
                            if shouldSalvageDuplicateText,
                               duplicate.text.utf8.count > threadMessages[keepIndex].text.utf8.count {
                                threadMessages[keepIndex].text = duplicate.text
                            }
                            let keeperPlanCount = threadMessages[keepIndex].planState?.steps.count ?? 0
                            let duplicatePlanCount = duplicate.planState?.steps.count ?? 0
                            if duplicate.planState != nil,
                               (threadMessages[keepIndex].planState == nil
                                || duplicatePlanCount > keeperPlanCount) {
                                threadMessages[keepIndex].planState = duplicate.planState
                                threadMessages[keepIndex].planPresentation = duplicate.planPresentation
                                threadMessages[keepIndex].proposedPlan = duplicate.proposedPlan
                            }
                            if threadMessages[keepIndex].attachments.isEmpty,
                               !duplicate.attachments.isEmpty {
                                threadMessages[keepIndex].attachments = duplicate.attachments
                            }
                        }
                    }
                    threadMessages.removeAll { candidate in
                        guard candidate.id != keepID,
                              candidate.role == .system,
                              candidate.kind == kind || candidate.kind == .chat,
                              let candidateItemID = normalizedStreamingItemID(candidate.itemId) else {
                            return false
                        }
                        return candidateItemID == normalizedIncomingItemID
                    }
                }
                if let finalIndex = threadMessages.indices.first(where: { threadMessages[$0].id == keepID }) {
                    // Keep refreshed file-change rows anchored to their original turn.
                    // Intra-turn rendering still trails them after the assistant answer.
                    finalRawIndex = finalIndex
                }
                threadMessages.sortByOrderIndexIfNeeded()
                finalRawIndex = threadMessages.indices.first(where: { threadMessages[$0].id == keepID }) ?? finalRawIndex
                messagesByThread[threadId] = threadMessages
                persistMessages()
                if kind == .thinking, effectiveIsStreaming, let finalRawIndex {
                    updateStreamingSystemOutput(for: threadId, messageId: keepID, rawMessageIndex: finalRawIndex)
                } else {
                    updateCurrentOutput(for: threadId)
                }
                return
            }
            persistMessages()
            updateCurrentOutput(for: threadId)
            return
        }

        let initialText = text
        let initialTrimmed = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackText: String
        if !initialTrimmed.isEmpty {
            fallbackText = initialText
        } else {
            fallbackText = streamingPlaceholderText(for: kind)
        }

        let message = CodexMessage(
            threadId: threadId,
            role: .system,
            kind: kind,
            text: fallbackText,
            turnId: resolvedTurnId,
            itemId: itemId,
            isStreaming: effectiveIsStreaming,
            deliveryState: .confirmed
        )

        streamingSystemMessageByItemID[key] = message.id
        appendMessage(message)
    }

    private func normalizedFileChangePathKeys(from text: String) -> Set<String> {
        guard text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return []
        }
        let inlineTotalsRegex = try? NSRegularExpression(
            pattern: #"\s*[+\u{FF0B}]\s*\d+\s*[-\u{2212}\u{2013}\u{2014}\u{FE63}\u{FF0D}]\s*\d+\s*$"#
        )
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var keys: Set<String> = []

        for line in lines {
            var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if trimmed.lowercased().hasPrefix("path:") {
                let rawPath = trimmed.dropFirst("Path:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                keys.formUnion(normalizedFileChangePathAliases(from: rawPath))
                continue
            }

            if trimmed.hasPrefix("+++ ") || trimmed.hasPrefix("--- ") {
                let rawPath = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                keys.formUnion(normalizedFileChangePathAliases(from: rawPath))
                continue
            }

            if trimmed.hasPrefix("diff --git ") {
                let components = trimmed.split(separator: " ", omittingEmptySubsequences: true)
                if components.count >= 4 {
                    keys.formUnion(normalizedFileChangePathAliases(from: String(components[3])))
                }
                continue
            }

            let lowercased = trimmed.lowercased()
            let actionVerbs = [
                "edited ",
                "updated ",
                "added ",
                "created ",
                "deleted ",
                "removed ",
                "renamed ",
                "moved ",
            ]
            if let verb = actionVerbs.first(where: { lowercased.hasPrefix($0) }) {
                var rawPath = String(trimmed.dropFirst(verb.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let inlineTotalsRegex {
                    let range = NSRange(location: 0, length: (rawPath as NSString).length)
                    rawPath = inlineTotalsRegex.stringByReplacingMatches(
                        in: rawPath,
                        range: range,
                        withTemplate: ""
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                keys.formUnion(normalizedFileChangePathAliases(from: rawPath))
            }
        }

        return keys
    }

    private func normalizedFileChangePathAliases(from rawPath: String) -> Set<String> {
        guard let normalized = normalizeFileChangePathKey(rawPath) else {
            return Set<String>()
        }

        var aliases: Set<String> = [normalized]
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
        if let workspaceIndex = components.firstIndex(where: { $0 == "workspace" }),
           components.count > workspaceIndex + 2 {
            let relative = components[(workspaceIndex + 2)...].joined(separator: "/")
            if !relative.isEmpty {
                aliases.insert(relative)
            }
        }
        return aliases
    }

    private func normalizeFileChangePathKey(_ rawPath: String) -> String? {
        var normalized = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty { return nil }
        if normalized == "/dev/null" { return nil }

        normalized = normalized.replacingOccurrences(of: "`", with: "")
        normalized = normalized.replacingOccurrences(of: "\"", with: "")
        normalized = normalized.replacingOccurrences(of: "'", with: "")
        if normalized.hasPrefix("("), normalized.hasSuffix(")"), normalized.count > 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }

        if normalized.hasPrefix("a/") || normalized.hasPrefix("b/") {
            normalized = String(normalized.dropFirst(2))
        }
        if normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }
        if let range = normalized.range(
            of: #":\d+(?::\d+)?$"#,
            options: .regularExpression
        ) {
            normalized.removeSubrange(range)
        }

        while let last = normalized.last, ",.;".contains(last) {
            normalized.removeLast()
        }

        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return normalized.lowercased()
    }

    private func commandExecutionPreviewKey(from text: String) -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count >= 2 else {
            return nil
        }
        let phase = tokens[0].lowercased()
        guard phase == "running"
            || phase == "completed"
            || phase == "failed"
            || phase == "stopped" else {
            return nil
        }
        let command = tokens.dropFirst().joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return command.isEmpty ? nil : command
    }

    // Uses normalized visible lines so live/history tool rows can rebind without
    // relying on fragile placeholder text or raw item ids.
    private func toolActivityPreviewKey(from text: String) -> String? {
        let lines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter {
                !$0.isEmpty
                    && !isStreamingPlaceholder($0, for: .toolActivity)
            }
            .map { $0.lowercased() }

        guard !lines.isEmpty else {
            return nil
        }

        return lines.joined(separator: "\n")
    }

    // A stable reasoning id that misses exact lookup may only adopt one clearly
    // provisional row. Two stable sections, or multiple provisional candidates,
    // are distinct/ambiguous and must not overwrite one another.
    private func uniqueProvisionalThinkingRowID(
        threadId: String,
        turnId: String
    ) -> String? {
        let candidates = (messagesByThread[threadId] ?? []).filter { message in
            message.role == .system
                && message.kind == .thinking
                && message.turnId == turnId
                && Self.isProvisionalThinkingIdentifier(message.itemId)
        }
        guard candidates.count == 1, let candidate = candidates.first else {
            return nil
        }
        return candidate.id
    }

    // A turn-scoped synthetic alias can bridge a provisional reasoning row to a
    // real id, but it must never redirect one stable reasoning section into a
    // different stable item. Command rows use their stricter semantic fallback.
    private func canReuseSyntheticSystemItemAlias(
        threadId: String,
        messageId: String,
        incomingItemId: String,
        kind: CodexMessageKind
    ) -> Bool {
        guard kind == .thinking else {
            return true
        }
        guard let index = findMessageIndex(threadId: threadId, messageId: messageId),
              let candidate = messagesByThread[threadId]?[index],
              candidate.role == .system,
              candidate.kind == .thinking || candidate.kind == .chat else {
            return false
        }

        let candidateItemId = normalizedStreamingItemID(candidate.itemId)
        let incomingItemId = normalizedStreamingItemID(incomingItemId)
        if let candidateItemId, let incomingItemId, candidateItemId == incomingItemId {
            return true
        }
        guard Self.isProvisionalThinkingIdentifier(candidateItemId) else {
            return false
        }
        let provisionalCandidates = (messagesByThread[threadId] ?? []).filter { message in
            message.role == .system
                && message.kind == .thinking
                && message.turnId == candidate.turnId
                && Self.isProvisionalThinkingIdentifier(message.itemId)
        }
        return provisionalCandidates.count == 1 && provisionalCandidates[0].id == candidate.id
    }

    // Allows text-based reuse only for provisional rows; stable item ids must stay distinct.
    private func canReuseLiveToolActivityRow(_ candidate: CodexMessage, incomingItemId: String) -> Bool {
        let candidateItemId = normalizedStreamingItemID(candidate.itemId)
        let incomingItemId = normalizedStreamingItemID(incomingItemId)

        if let candidateItemId, let incomingItemId, candidateItemId == incomingItemId {
            return true
        }

        return !Self.hasStableToolActivityIdentity(candidateItemId)
    }

    private func isFileChangeSnapshotPayload(_ text: String) -> Bool {
        guard text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("status:") {
            return true
        }

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var hasPath = false
        var hasKind = false
        var hasTotals = false
        var hasDiffFence = false
        var hasDiffHeader = false

        for line in lines {
            let candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = candidate.lowercased()
            if lower.hasPrefix("path:") { hasPath = true }
            if lower.hasPrefix("kind:") { hasKind = true }
            if lower.hasPrefix("totals:") { hasTotals = true }
            if candidate.hasPrefix("```diff") || candidate == "```" { hasDiffFence = true }
            if candidate.hasPrefix("diff --git ")
                || candidate.hasPrefix("+++ ")
                || candidate.hasPrefix("--- ")
                || candidate.hasPrefix("@@ ") {
                hasDiffHeader = true
            }
        }

        if hasPath && hasKind {
            return true
        }
        if hasPath && (hasTotals || hasDiffFence || hasDiffHeader) {
            return true
        }
        if hasDiffFence && hasDiffHeader {
            return true
        }

        return false
    }

    // Coalesces generic tool activity lines so the timeline keeps one stable row per tool item.
    func mergeToolActivityText(existing: String, incoming: String) -> String {
        let existingTrimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingTrimmed = incoming.trimmingCharacters(in: .whitespacesAndNewlines)

        if incomingTrimmed.isEmpty {
            return existingTrimmed
        }
        if existingTrimmed.isEmpty || isStreamingPlaceholder(existingTrimmed, for: .toolActivity) {
            return incomingTrimmed
        }
        if isStreamingPlaceholder(incomingTrimmed, for: .toolActivity) {
            return existingTrimmed
        }

        let incomingLines = incomingTrimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !incomingLines.isEmpty else {
            return existingTrimmed
        }

        var mergedLines = existingTrimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // A later line for the same tool descriptor supersedes the earlier one,
        // so a live row shows "Wrote to terminal" instead of stacking the start
        // line and its completion as two separate entries.
        for line in incomingLines where !mergedLines.contains(where: {
            $0.caseInsensitiveCompare(line) == .orderedSame
        }) {
            if let existingIndex = mergedLines.firstIndex(where: { candidate in
                   let existingTokens = candidate.split(whereSeparator: \.isWhitespace)
                   let incomingTokens = line.split(whereSeparator: \.isWhitespace)
                   guard existingTokens.count >= 2, incomingTokens.count >= 2 else {
                       return false
                   }
                   return existingTokens.dropFirst().joined(separator: " ")
                       .caseInsensitiveCompare(incomingTokens.dropFirst().joined(separator: " ")) == .orderedSame
               }) {
                mergedLines[existingIndex] = line
            } else {
                mergedLines.append(line)
            }
        }

        return mergedLines.isEmpty ? incomingTrimmed : mergedLines.joined(separator: "\n")
    }

    private func uniqueFileChangeMessageIDForTurn(
        threadId: String,
        turnId: String,
        allowsTurnlessFallback: Bool = false
    ) -> String? {
        let candidates = (messagesByThread[threadId] ?? []).filter { candidate in
            candidate.role == .system
                && candidate.kind == .fileChange
                && (
                    candidate.turnId == turnId
                        || (allowsTurnlessFallback
                            && candidate.turnId == nil
                            && turnlessFileChangeRowBelongsToTurn(candidate, threadId: threadId, turnId: turnId))
                )
        }
        guard candidates.count == 1 else {
            return nil
        }
        return candidates[0].id
    }

    // A turnless file-change row is claimable inside one contiguous turn block.
    // Before the opening turn row lands, only a single bootstrap row may bind.
    // The shared rule lives in turnlessFileChangeRowIsClaimable (History).
    private func turnlessFileChangeRowBelongsToTurn(
        _ candidate: CodexMessage,
        threadId: String,
        turnId: String
    ) -> Bool {
        guard let messages = messagesByThread[threadId],
              let candidateIndex = messages.firstIndex(where: { $0.id == candidate.id }) else {
            return false
        }
        return Self.turnlessFileChangeRowIsClaimable(
            in: messages,
            candidateIndex: candidateIndex,
            turnId: turnId,
            turnBlockRange: Self.contiguousTurnBlockRange(in: messages, turnId: turnId)
        )
    }

    private func pruneDuplicateSystemRows(
        in threadMessages: inout [CodexMessage],
        keepIndex: Int,
        kind: CodexMessageKind,
        turnId: String,
        fileChangePathKeys: Set<String> = Set<String>(),
        isAuthoritativeFileChangeSnapshot: Bool = false,
        commandKey: String? = nil,
        toolActivityKey: String? = nil
    ) {
        guard threadMessages.indices.contains(keepIndex) else { return }
        let keepID = threadMessages[keepIndex].id
        let keepText = Self.normalizedMessageText(threadMessages[keepIndex].text)
        // Turnless rows outside this turn block belong to adjacent turns; an
        // authoritative snapshot must not delete those repeated path tables.
        let turnBlockRange = Self.contiguousTurnBlockRange(in: threadMessages, turnId: turnId)
        let prunableTurnlessIDs = Set(threadMessages.indices.compactMap { index -> String? in
            guard let turnBlockRange,
                  turnBlockRange.contains(index),
                  threadMessages[index].turnId == nil else {
                return nil
            }
            return threadMessages[index].id
        })

        threadMessages.removeAll { candidate in
            guard candidate.id != keepID,
                  candidate.role == .system,
                  candidate.kind == kind else {
                return false
            }

            if kind == .fileChange {
                let sameTurn = candidate.turnId == turnId
                let canPruneTurnlessFallback = isAuthoritativeFileChangeSnapshot
                    && candidate.turnId == nil
                    && prunableTurnlessIDs.contains(candidate.id)
                guard sameTurn || canPruneTurnlessFallback else {
                    return false
                }

                if !fileChangePathKeys.isEmpty {
                    let candidateKeys = normalizedFileChangePathKeys(from: candidate.text)
                    if isAuthoritativeFileChangeSnapshot {
                        return candidateKeys.isSubset(of: fileChangePathKeys)
                    }
                    return !candidateKeys.isDisjoint(with: fileChangePathKeys)
                }
                guard candidate.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit,
                      keepText.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
                    return false
                }
                return Self.normalizedMessageText(candidate.text) == keepText
            }

            guard candidate.turnId == turnId else {
                return false
            }

            if kind == .commandExecution, let commandKey {
                return commandExecutionPreviewKey(from: candidate.text) == commandKey
            }

            if kind == .toolActivity, let toolActivityKey {
                return toolActivityPreviewKey(from: candidate.text) == toolActivityKey
            }

            return false
        }
    }

    // Appends deltas to an existing system item message.
    func appendStreamingSystemItemDelta(
        threadId: String,
        turnId: String?,
        itemId: String,
        kind: CodexMessageKind,
        delta: String
    ) {
        // Preserve token-leading spaces from server deltas (for example Markdown words split by stream).
        guard !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        enqueueStreamingSystemItemDelta(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            kind: kind,
            delta: delta
        )
    }

    // Buffers reasoning/system deltas so thinking rows do not force one UI refresh per token.
    private func enqueueStreamingSystemItemDelta(
        threadId: String,
        turnId: String?,
        itemId: String,
        kind: CodexMessageKind,
        delta: String
    ) {
        let key = streamingItemMessageKey(threadId: threadId, itemId: itemId)
        let shouldFlushInitialDeltaQuickly = streamingSystemMessageByItemID[key] == nil
        let isReplay = isApplyingReplayedBridgeEvent
        if pendingSystemDeltasByKey[key] == nil {
            pendingSystemDeltasByKey[key] = PendingSystemStreamingDeltas(
                threadId: threadId,
                turnId: turnId,
                itemId: itemId,
                kind: kind,
                isReplay: isReplay,
                deltas: []
            )
        } else {
            let existingIsReplay = pendingSystemDeltasByKey[key]?.isReplay ?? true
            pendingSystemDeltasByKey[key]?.isReplay = existingIsReplay && isReplay
        }
        pendingSystemDeltasByKey[key]?.deltas.append(delta)

        guard systemDeltaFlushTasksByKey[key] == nil else { return }
        let flushDelay = shouldFlushInitialDeltaQuickly
            ? StreamingDeltaCoalescingPolicy.initialFlushDelayNanoseconds
            : StreamingDeltaCoalescingPolicy.flushDelayNanoseconds
        systemDeltaFlushTasksByKey[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: flushDelay)
            guard !Task.isCancelled else { return }
            await Self.deferFlushWhileInteractionIsActive()
            guard !Task.isCancelled else { return }
            self?.flushPendingSystemDeltas(forKey: key)
        }
    }

    private func applyStreamingSystemDeltas(_ pending: PendingSystemStreamingDeltas) {
        let previousReplayScope = isApplyingReplayedBridgeEvent
        isApplyingReplayedBridgeEvent = pending.isReplay
        defer { isApplyingReplayedBridgeEvent = previousReplayScope }

        upsertStreamingSystemItemMessage(
            threadId: pending.threadId,
            turnId: pending.turnId,
            itemId: pending.itemId,
            kind: pending.kind,
            text: pending.deltas.joined(),
            isStreaming: !pending.isReplay
        )
    }

    func flushPendingSystemDeltas(threadId: String, itemId: String) {
        flushPendingSystemDeltas(forKey: streamingItemMessageKey(threadId: threadId, itemId: itemId))
    }

    func flushPendingSystemDeltasForTurn(threadId: String, turnId: String?) {
        let keys = pendingSystemDeltasByKey
            .filter { _, pending in
                guard pending.threadId == threadId else { return false }
                guard let turnId else { return true }
                return pending.turnId == turnId
            }
            .map(\.key)
        for key in keys {
            flushPendingSystemDeltas(forKey: key)
        }
    }

    private func flushPendingSystemDeltas(forKey key: String) {
        systemDeltaFlushTasksByKey[key]?.cancel()
        systemDeltaFlushTasksByKey.removeValue(forKey: key)
        guard let pending = pendingSystemDeltasByKey.removeValue(forKey: key) else {
            return
        }
        applyStreamingSystemDeltas(pending)
    }

    func flushAllPendingStreamingDeltas() {
        flushPendingAssistantDeltas()
        for key in Array(pendingSystemDeltasByKey.keys) {
            flushPendingSystemDeltas(forKey: key)
        }
    }

    func cancelPendingStreamingDeltaFlushes(for threadId: String) {
        let assistantStreamIDs = pendingAssistantDeltaContextByStreamID
            .filter { $0.value.threadId == threadId }
            .map(\.key)
        for streamID in assistantStreamIDs {
            pendingAssistantDeltaByStreamID.removeValue(forKey: streamID)
            pendingAssistantDeltaContextByStreamID.removeValue(forKey: streamID)
            pendingAssistantDeltaStreamOrder.removeAll { $0 == streamID }
        }
        if pendingAssistantDeltaByStreamID.isEmpty {
            pendingAssistantDeltaFlushTask?.cancel()
            pendingAssistantDeltaFlushTask = nil
        }

        let systemKeys = pendingSystemDeltasByKey
            .filter { $0.value.threadId == threadId }
            .map(\.key)
        for key in systemKeys {
            systemDeltaFlushTasksByKey[key]?.cancel()
            systemDeltaFlushTasksByKey.removeValue(forKey: key)
            pendingSystemDeltasByKey.removeValue(forKey: key)
        }
    }

    func cancelAllPendingStreamingDeltaFlushes() {
        pendingAssistantDeltaFlushTask?.cancel()
        pendingAssistantDeltaFlushTask = nil
        pendingAssistantDeltaByStreamID.removeAll()
        pendingAssistantDeltaContextByStreamID.removeAll()
        pendingAssistantDeltaStreamOrder.removeAll()
        systemDeltaFlushTasksByKey.values.forEach { $0.cancel() }
        systemDeltaFlushTasksByKey.removeAll()
        pendingSystemDeltasByKey.removeAll()
    }

    // Merges a late reasoning delta into an existing thinking row without reopening streaming state.
    // Returns true when a matching row was found and updated.
    func mergeLateReasoningDeltaIfPossible(
        threadId: String,
        turnId: String?,
        itemId: String?,
        delta: String
    ) -> Bool {
        let trimmedDelta = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDelta.isEmpty,
              var threadMessages = messagesByThread[threadId] else {
            return false
        }

        let normalizedTurnId = turnId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedItemId = itemId?.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetIndex: Int? = {
            if let normalizedItemId, !normalizedItemId.isEmpty {
                if let index = threadMessages.indices.reversed().first(where: { index in
                    let candidate = threadMessages[index]
                    return candidate.role == .system
                        && candidate.kind == .thinking
                        && candidate.itemId == normalizedItemId
                }) {
                    return index
                }
            }

            if let normalizedTurnId, !normalizedTurnId.isEmpty {
                let provisionalMatches = threadMessages.indices.filter { index in
                    let candidate = threadMessages[index]
                    return candidate.role == .system
                        && candidate.kind == .thinking
                        && candidate.turnId == normalizedTurnId
                        && Self.isProvisionalThinkingIdentifier(candidate.itemId)
                }
                if provisionalMatches.count == 1 {
                    return provisionalMatches[0]
                }
            }

            return nil
        }()

        guard let targetIndex else {
            return false
        }

        let existingText = threadMessages[targetIndex].text
        threadMessages[targetIndex].text = mergeAssistantDelta(
            existingText: existingText,
            incomingDelta: delta
        )
        threadMessages[targetIndex].isStreaming = false
        if threadMessages[targetIndex].turnId == nil,
           let normalizedTurnId, !normalizedTurnId.isEmpty {
            threadMessages[targetIndex].turnId = normalizedTurnId
        }
        if let normalizedItemId, !normalizedItemId.isEmpty,
           Self.isProvisionalThinkingIdentifier(threadMessages[targetIndex].itemId) {
            threadMessages[targetIndex].itemId = normalizedItemId
        }

        messagesByThread[threadId] = threadMessages
        persistMessages()
        updateCurrentOutput(for: threadId)
        return true
    }

    // Uses a stable synthetic item id when server deltas miss itemId.
    func appendStreamingSystemTurnDelta(
        threadId: String,
        turnId: String,
        kind: CodexMessageKind,
        delta: String
    ) {
        appendStreamingSystemItemDelta(
            threadId: threadId,
            turnId: turnId,
            itemId: syntheticStreamingItemId(turnId: turnId, kind: kind),
            kind: kind,
            delta: delta
        )
    }

    // Upserts synthetic turn-based stream entries when no itemId exists.
    func upsertStreamingSystemTurnMessage(
        threadId: String,
        turnId: String,
        kind: CodexMessageKind,
        text: String,
        isStreaming: Bool
    ) {
        upsertStreamingSystemItemMessage(
            threadId: threadId,
            turnId: turnId,
            itemId: syntheticStreamingItemId(turnId: turnId, kind: kind),
            kind: kind,
            text: text,
            isStreaming: isStreaming
        )
    }

    // Finalizes a system item message when the item completes.
    func completeStreamingSystemItemMessage(
        threadId: String,
        turnId: String?,
        itemId: String,
        kind: CodexMessageKind,
        text: String?
    ) {
        flushPendingSystemDeltas(threadId: threadId, itemId: itemId)
        let key = streamingItemMessageKey(threadId: threadId, itemId: itemId)
        let completedMessageID = streamingSystemMessageByItemID[key]
        upsertStreamingSystemItemMessage(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            kind: kind,
            text: text ?? "",
            isStreaming: false
        )

        if let messageID = completedMessageID ?? streamingSystemMessageByItemID[key],
           let index = findMessageIndex(threadId: threadId, messageId: messageID) {
            messagesByThread[threadId]?[index].isStreaming = false
            messagesByThread[threadId]?[index].kind = kind

            if kind == .toolActivity,
               let finalText = messagesByThread[threadId]?[index].text,
               isStreamingPlaceholder(finalText, for: .toolActivity) {
                messagesByThread[threadId]?.removeAll { $0.id == messageID }
                updateCurrentOutput(for: threadId)
            }

            persistMessages()
        }

        if let completedMessageID = completedMessageID ?? streamingSystemMessageByItemID[key] {
            streamingSystemMessageByItemID = streamingSystemMessageByItemID.filter { _, value in
                value != completedMessageID
            }
        } else {
            streamingSystemMessageByItemID.removeValue(forKey: key)
        }
    }

    // Completes synthetic turn-based stream entries when no itemId exists.
    func completeStreamingSystemTurnMessage(
        threadId: String,
        turnId: String,
        kind: CodexMessageKind,
        text: String?
    ) {
        completeStreamingSystemItemMessage(
            threadId: threadId,
            turnId: turnId,
            itemId: syntheticStreamingItemId(turnId: turnId, kind: kind),
            kind: kind,
            text: text
        )
    }

}
