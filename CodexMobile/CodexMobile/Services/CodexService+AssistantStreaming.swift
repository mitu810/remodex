// FILE: CodexService+AssistantStreaming.swift
// Purpose: Handles assistant message streaming, completion, replay reconciliation, generated images, and turn completion.
// Layer: Service
// Exports: CodexService assistant streaming APIs
// Depends on: CodexMessage, JSONValue

import Foundation
import UIKit

extension CodexService {
    // Creates a streaming assistant placeholder for a turn/item if missing.
    func beginAssistantMessage(
        threadId: String,
        turnId: String,
        itemId: String? = nil,
        assistantPhase: String? = nil
    ) {
        let turnStreamingKey = streamingMessageKey(threadId: threadId, turnId: turnId)
        let normalizedItemId = normalizedStreamingItemID(itemId)
        let normalizedPhase = normalizedAssistantPhase(assistantPhase)
        let itemStreamingKey = normalizedItemId.map {
            assistantStreamingMessageKey(threadId: threadId, turnId: turnId, itemId: $0)
        }

        if let itemStreamingKey,
           let messageID = streamingAssistantMessageByItemKey[itemStreamingKey],
           let messageIndex = findMessageIndex(threadId: threadId, messageId: messageID) {
            // Item-scoped late events must not steal the turn fallback pointer from
            // a newer assistant item that is still receiving turn-scoped deltas.
            applyAssistantPhaseIfNeeded(
                threadId: threadId,
                messageIndex: messageIndex,
                assistantPhase: normalizedPhase
            )
            return
        }

        if let messageID = streamingAssistantFallbackMessageByTurnID[turnStreamingKey],
           let messageIndex = findMessageIndex(threadId: threadId, messageId: messageID) {
            if let normalizedItemId {
                let existingItemId = normalizedStreamingItemID(messagesByThread[threadId]?[messageIndex].itemId)
                if existingItemId == nil {
                    messagesByThread[threadId]?[messageIndex].itemId = normalizedItemId
                    applyAssistantPhaseIfNeeded(
                        threadId: threadId,
                        messageIndex: messageIndex,
                        assistantPhase: normalizedPhase
                    )
                    if let itemStreamingKey {
                        streamingAssistantMessageByItemKey[itemStreamingKey] = messageID
                    }
                    persistMessages()
                    updateCurrentOutput(for: threadId)
                    return
                }
                if existingItemId == normalizedItemId {
                    applyAssistantPhaseIfNeeded(
                        threadId: threadId,
                        messageIndex: messageIndex,
                        assistantPhase: normalizedPhase
                    )
                    if let itemStreamingKey {
                        streamingAssistantMessageByItemKey[itemStreamingKey] = messageID
                    }
                    return
                }

                // New assistant item started inside the same turn: preserve the previous bubble.
                messagesByThread[threadId]?[messageIndex].isStreaming = false
                streamingAssistantFallbackMessageByTurnID.removeValue(forKey: turnStreamingKey)
                persistMessages()
                updateCurrentOutput(for: threadId)
            } else {
                return
            }
        } else {
            streamingAssistantFallbackMessageByTurnID.removeValue(forKey: turnStreamingKey)
        }

        _ = createAssistantMessage(
            threadId: threadId,
            turnId: turnId,
            itemId: normalizedItemId,
            assistantPhase: normalizedPhase,
            isStreaming: true,
            promoteTurnFallback: true
        )
    }

    // Streams assistant delta chunks into the message linked to a turn.
    func appendAssistantDelta(
        threadId: String,
        turnId: String,
        itemId: String?,
        assistantPhase: String? = nil,
        delta: String,
        isReplay: Bool = false
    ) {
        guard !delta.isEmpty else {
            return
        }

        enqueueAssistantDelta(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            assistantPhase: assistantPhase,
            delta: delta,
            isReplay: isReplay
        )
    }

    // Applies one already-coalesced assistant delta batch to the active timeline.
    func applyAssistantDeltaBatch(
        threadId: String,
        turnId: String,
        itemId: String?,
        assistantPhase: String?,
        delta: String,
        isReplay: Bool = false
    ) {
        guard !delta.isEmpty else {
            return
        }

        // Replayed batches append catch-up text as closed history, not live output.
        let previousReplayScope = isApplyingReplayedBridgeEvent
        isApplyingReplayedBridgeEvent = isReplay
        defer { isApplyingReplayedBridgeEvent = previousReplayScope }

        if applyLateTerminalAssistantDelta(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            assistantPhase: assistantPhase,
            delta: delta
        ) {
            return
        }

        let messageID = ensureStreamingAssistantMessage(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            assistantPhase: assistantPhase,
            createStreamingMessage: !isReplay
        )
        guard let messageID,
              let messageIndex = findMessageIndex(threadId: threadId, messageId: messageID) else {
            return
        }

        let currentText = messagesByThread[threadId]?[messageIndex].text ?? ""
        let nextText = mergeAssistantDelta(
            existingText: currentText,
            incomingDelta: delta
        )
        let didResolveItemId = messagesByThread[threadId]?[messageIndex].itemId == nil && itemId != nil

        guard nextText != currentText
                || !(messagesByThread[threadId]?[messageIndex].isStreaming ?? false)
                || didResolveItemId else {
            return
        }

        messagesByThread[threadId]?[messageIndex].text = nextText
        messagesByThread[threadId]?[messageIndex].isStreaming = !isReplay
        applyAssistantPhaseIfNeeded(
            threadId: threadId,
            messageIndex: messageIndex,
            assistantPhase: assistantPhase
        )
        if messagesByThread[threadId]?[messageIndex].itemId == nil, let itemId {
            messagesByThread[threadId]?[messageIndex].itemId = itemId
        }
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: messageIndex)

        persistMessages()
        updateStreamingAssistantOutput(for: threadId, messageId: messageID, rawMessageIndex: messageIndex)
    }

    // Late replay deltas for a closed turn should patch the closed assistant row, not reopen streaming.
    private func applyLateTerminalAssistantDelta(
        threadId: String,
        turnId: String,
        itemId: String?,
        assistantPhase: String?,
        delta: String
    ) -> Bool {
        let normalizedTurnId = turnId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTurnId.isEmpty,
              turnTerminalState(for: normalizedTurnId, threadId: threadId) != nil,
              activeTurnIdByThread[threadId] != normalizedTurnId,
              var threadMessages = messagesByThread[threadId] else {
            return false
        }

        let normalizedItemId = normalizedStreamingItemID(itemId)
        let targetIndex: Int? = {
            if let normalizedItemId {
                return threadMessages.indices.reversed().first { index in
                    let candidate = threadMessages[index]
                    return candidate.role == .assistant
                        && candidate.turnId == normalizedTurnId
                        && (candidate.itemId == normalizedItemId || candidate.itemId == nil)
                }
            }

            return threadMessages.indices.reversed().first { index in
                let candidate = threadMessages[index]
                return candidate.role == .assistant
                    && candidate.turnId == normalizedTurnId
                    && !candidate.isStreaming
            }
        }()

        guard let targetIndex else {
            // Closed turns must not be reopened by late status/progress replay chunks.
            return true
        }

        let currentText = threadMessages[targetIndex].text
        let nextText = mergeAssistantDelta(existingText: currentText, incomingDelta: delta)
        let didResolveItemId = threadMessages[targetIndex].itemId == nil && normalizedItemId != nil

        guard nextText != currentText || threadMessages[targetIndex].isStreaming || didResolveItemId else {
            return true
        }

        threadMessages[targetIndex].text = nextText
        threadMessages[targetIndex].isStreaming = false
        if threadMessages[targetIndex].assistantPhase == nil, let assistantPhase {
            threadMessages[targetIndex].assistantPhase = normalizedAssistantPhase(assistantPhase)
        }
        if didResolveItemId {
            threadMessages[targetIndex].itemId = normalizedItemId
        }
        messagesByThread[threadId] = threadMessages
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: targetIndex)
        persistMessages()
        updateCurrentOutput(for: threadId)
        return true
    }

    // Finalizes assistant text when item/completed carries the canonical message body.
    func completeAssistantMessage(
        threadId: String,
        turnId: String?,
        itemId: String?,
        sourceItemKey: String? = nil,
        assistantPhase: String? = nil,
        text: String
    ) {
        let trimmedText = Self.normalizedMessageText(text)
        guard Self.hasMeaningfulHistoryText(trimmedText) else {
            return
        }

        let now = Date()
        let normalizedPhase = normalizedAssistantPhase(assistantPhase)
        var resolvedAssistantMessageId: String?
        let explicitTurnId = normalizedStreamingItemID(turnId)
        let explicitItemId = normalizedStreamingItemID(itemId)
        let normalizedSourceItemKey = normalizedStreamingItemID(sourceItemKey)
        let activeTurnIdForThread = activeTurnIdByThread[threadId]
        let hasExplicitIdentity = explicitTurnId != nil || explicitItemId != nil

        if explicitTurnId == nil,
           explicitItemId == nil,
           shouldIgnoreIdentifierlessAssistantCompletion(
               threadId: threadId,
               text: trimmedText,
               activeTurnId: activeTurnIdForThread,
               now: now
           ) {
            return
        }

        if !hasExplicitIdentity,
           activeTurnIdForThread != nil || threadHasActiveOrRunningTurn(threadId) {
            // t3code never assigns turn-less completions to the newest active turn.
            // Late legacy payloads are ambiguous, so do not let them overwrite the current answer.
            assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
            return
        }

        let resolvedTurnId = explicitTurnId
            ?? explicitItemId.flatMap { knownAssistantTurnId(threadId: threadId, itemId: $0) }
            ?? (explicitItemId == nil ? nil : activeTurnIdForThread)
        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }
        flushPendingAssistantDeltas(for: threadId, turnId: resolvedTurnId, itemId: explicitItemId)

        // The bridge can replay one assistant item as a JSONL/rollout row and later as an
        // item with Codex's provider id. The alias is generated per turn, so it is safe to use
        // as an exact source identity here and avoids text-only reconciliation across handoffs.
        if let normalizedSourceItemKey,
           let resolvedTurnId {
            let eligibleAliasIndices = (messagesByThread[threadId] ?? []).indices.filter { index in
                let candidate = messagesByThread[threadId]![index]
                return candidate.role == .assistant
                    && candidate.turnId == resolvedTurnId
                    && candidate.sourceItemKey == normalizedSourceItemKey
                    && Self.sourceItemIdentityAllowsReconcile(candidate.itemId, explicitItemId)
            }
            if eligibleAliasIndices.count == 1, let aliasMatchIndex = eligibleAliasIndices.first {
                let existingAliasText = messagesByThread[threadId]?[aliasMatchIndex].text ?? ""
                // Buffered/rollout replay is older than a still-streaming local row. Do not let a
                // shorter stale copy replace live text or close its stream just because its source
                // alias matches.
                if isApplyingReplayedBridgeEvent,
                   messagesByThread[threadId]?[aliasMatchIndex].isStreaming == true,
                   existingAliasText.utf8.count > trimmedText.utf8.count {
                    return
                }
                messagesByThread[threadId]?[aliasMatchIndex].text = Self.assistantCompletionTextPreservingImages(
                    existingText: existingAliasText,
                    canonicalText: trimmedText
                )
                messagesByThread[threadId]?[aliasMatchIndex].isStreaming = false
                applyAssistantPhaseIfNeeded(
                    threadId: threadId,
                    messageIndex: aliasMatchIndex,
                    assistantPhase: normalizedPhase
                )
                if let explicitItemId,
                   (messagesByThread[threadId]?[aliasMatchIndex].itemId == nil
                       || messagesByThread[threadId]?[aliasMatchIndex].itemId.map(CodexSyntheticIdentifiers.isMirrorMintedItemID) == true) {
                    promoteAssistantItemIdentity(
                        threadId: threadId,
                        turnId: resolvedTurnId,
                        messageIndex: aliasMatchIndex,
                        providerItemId: explicitItemId
                    )
                }
                refreshDerivedPlanMetadata(threadId: threadId, messageIndex: aliasMatchIndex)
                resolvedAssistantMessageId = messagesByThread[threadId]?[aliasMatchIndex].id
                assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
                if let resolvedAssistantMessageId {
                    persistMessages()
                    noteAssistantMessage(
                        threadId: threadId,
                        turnId: resolvedTurnId,
                        assistantMessageId: resolvedAssistantMessageId
                    )
                    updateCurrentOutput(for: threadId)
                }
                return
            }
        }

        if resolvedTurnId == nil, explicitItemId == nil,
           let fingerprint = assistantCompletionFingerprintByThread[threadId],
           fingerprint.text == trimmedText,
           now.timeIntervalSince(fingerprint.timestamp) <= 45 {
            return
        }

        if let resolvedTurnId,
           let explicitItemId,
           let canonicalFinalMessageId = reconcileCanonicalFinalAnswerReplay(
               threadId: threadId,
               turnId: resolvedTurnId,
               providerItemId: explicitItemId,
               sourceItemKey: normalizedSourceItemKey,
               assistantPhase: normalizedPhase,
               canonicalText: trimmedText
           ) {
            assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
            _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                threadId: threadId,
                turnId: resolvedTurnId,
                assistantMessageId: canonicalFinalMessageId
            )
            persistMessages()
            noteAssistantMessage(
                threadId: threadId,
                turnId: resolvedTurnId,
                assistantMessageId: canonicalFinalMessageId
            )
            updateCurrentOutput(for: threadId)
            return
        }

        if let replayTerminalMessageId = absorbAssistantBlockReplayCompletion(
            threadId: threadId,
            turnId: resolvedTurnId,
            itemId: explicitItemId,
            text: trimmedText
        ) {
            applyAssistantPhaseIfNeeded(
                threadId: threadId,
                messageId: replayTerminalMessageId,
                assistantPhase: normalizedPhase
            )
            if let replayTerminalMessageIndex = findMessageIndex(
                threadId: threadId,
                messageId: replayTerminalMessageId
            ) {
                applyAssistantSourceItemKeyIfNeeded(
                    threadId: threadId,
                    messageIndex: replayTerminalMessageIndex,
                    sourceItemKey: normalizedSourceItemKey
                )
            }
            assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
            _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                threadId: threadId,
                turnId: resolvedTurnId,
                assistantMessageId: replayTerminalMessageId
            )
            persistMessages()
            if let resolvedTurnId {
                noteAssistantMessage(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    assistantMessageId: replayTerminalMessageId
                )
            }
            updateCurrentOutput(for: threadId)
            return
        }

        if let resolvedTurnId,
           let imagePreviewIndex = imagePreviewAssistantCompletionIndex(
               threadId: threadId,
               turnId: resolvedTurnId,
               itemId: explicitItemId,
               text: trimmedText
           ) {
            let existingText = messagesByThread[threadId]?[imagePreviewIndex].text ?? ""
            messagesByThread[threadId]?[imagePreviewIndex].text = Self.assistantCompletionTextPreservingImages(
                existingText: existingText,
                canonicalText: trimmedText
            )
            messagesByThread[threadId]?[imagePreviewIndex].isStreaming = false
            applyAssistantPhaseIfNeeded(
                threadId: threadId,
                messageIndex: imagePreviewIndex,
                assistantPhase: normalizedPhase
            )
            if messagesByThread[threadId]?[imagePreviewIndex].itemId == nil, let explicitItemId {
                messagesByThread[threadId]?[imagePreviewIndex].itemId = explicitItemId
            }
            applyAssistantSourceItemKeyIfNeeded(
                threadId: threadId,
                messageIndex: imagePreviewIndex,
                sourceItemKey: normalizedSourceItemKey
            )
            refreshDerivedPlanMetadata(threadId: threadId, messageIndex: imagePreviewIndex)
            let messageId = messagesByThread[threadId]?[imagePreviewIndex].id
            assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
            if let messageId {
                _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    assistantMessageId: messageId
                )
                persistMessages()
                noteAssistantMessage(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    assistantMessageId: messageId
                )
                updateCurrentOutput(for: threadId)
            }
            return
        }

        if let resolvedTurnId,
           explicitItemId == nil,
           let duplicateIndex = completedAssistantMessageIndices(
               threadId: threadId,
               turnId: resolvedTurnId
           ).last(where: { index in
               Self.normalizedMessageText(messagesByThread[threadId]?[index].text ?? "") == trimmedText
           }) {
            messagesByThread[threadId]?[duplicateIndex].isStreaming = false
            applyAssistantPhaseIfNeeded(
                threadId: threadId,
                messageIndex: duplicateIndex,
                assistantPhase: normalizedPhase
            )
            applyAssistantSourceItemKeyIfNeeded(
                threadId: threadId,
                messageIndex: duplicateIndex,
                sourceItemKey: normalizedSourceItemKey
            )
            refreshDerivedPlanMetadata(threadId: threadId, messageIndex: duplicateIndex)
            assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
            if let resolvedAssistantMessageId = messagesByThread[threadId]?[duplicateIndex].id {
                _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    assistantMessageId: resolvedAssistantMessageId
                )
                persistMessages()
                noteAssistantMessage(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    assistantMessageId: resolvedAssistantMessageId
                )
                updateCurrentOutput(for: threadId)
            }
            return
        }

        if let resolvedTurnId,
           explicitItemId == nil,
           !threadHasActiveOrRunningTurn(threadId) {
            let completedAssistantIndices = completedAssistantMessageIndices(
                threadId: threadId,
                turnId: resolvedTurnId
            )

            if completedAssistantIndices.count == 1,
               let targetIndex = completedAssistantIndices.first {
                let currentAssistant = messagesByThread[threadId]?[targetIndex]
                if let currentAssistant,
                   Self.shouldReplaceClosedAssistantMessage(
                        currentAssistant,
                        with: CodexMessage(
                            threadId: threadId,
                            role: .assistant,
                            text: trimmedText,
                            turnId: resolvedTurnId,
                            itemId: nil,
                            isStreaming: false,
                            deliveryState: .confirmed,
                            orderIndex: currentAssistant.orderIndex
                        )
                   ) {
                    messagesByThread[threadId]?[targetIndex].text = Self.assistantCompletionTextPreservingImages(
                        existingText: currentAssistant.text,
                        canonicalText: trimmedText
                    )
                    messagesByThread[threadId]?[targetIndex].isStreaming = false
                    applyAssistantPhaseIfNeeded(
                        threadId: threadId,
                        messageIndex: targetIndex,
                        assistantPhase: normalizedPhase
                    )
                    if messagesByThread[threadId]?[targetIndex].turnId == nil {
                        messagesByThread[threadId]?[targetIndex].turnId = resolvedTurnId
                    }
                    applyAssistantSourceItemKeyIfNeeded(
                        threadId: threadId,
                        messageIndex: targetIndex,
                        sourceItemKey: normalizedSourceItemKey
                    )
                    refreshDerivedPlanMetadata(threadId: threadId, messageIndex: targetIndex)
                    resolvedAssistantMessageId = messagesByThread[threadId]?[targetIndex].id
                }
                assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
                if let resolvedAssistantMessageId {
                    _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                        threadId: threadId,
                        turnId: resolvedTurnId,
                        assistantMessageId: resolvedAssistantMessageId
                    )
                    persistMessages()
                    noteAssistantMessage(
                        threadId: threadId,
                        turnId: resolvedTurnId,
                        assistantMessageId: resolvedAssistantMessageId
                    )
                    updateCurrentOutput(for: threadId)
                }
                return
            }

            if !completedAssistantIndices.isEmpty {
                // Late legacy completions without item identity are ambiguous once a closed
                // turn already has assistant bubbles. Ignore them instead of appending a duplicate.
                assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)
                return
            }
        }

        if let resolvedTurnId,
           let messageID = ensureStreamingAssistantMessage(
               threadId: threadId,
               turnId: resolvedTurnId,
               itemId: explicitItemId,
               assistantPhase: normalizedPhase,
               promoteTurnFallback: explicitItemId == nil,
               createStreamingMessage: explicitItemId == nil
           ),
           let messageIndex = findMessageIndex(threadId: threadId, messageId: messageID) {
            let existingText = messagesByThread[threadId]?[messageIndex].text ?? ""
            let completedText = Self.assistantCompletionTextPreservingImages(
                existingText: existingText,
                canonicalText: trimmedText
            )

            if !Self.hasMeaningfulHistoryText(existingText) {
                messagesByThread[threadId]?[messageIndex].text = completedText
            } else if existingText != completedText {
                messagesByThread[threadId]?[messageIndex].text = completedText
            }

            messagesByThread[threadId]?[messageIndex].isStreaming = false
            applyAssistantPhaseIfNeeded(
                threadId: threadId,
                messageIndex: messageIndex,
                assistantPhase: normalizedPhase
            )
            if messagesByThread[threadId]?[messageIndex].itemId == nil, let explicitItemId {
                messagesByThread[threadId]?[messageIndex].itemId = explicitItemId
            }
            if messagesByThread[threadId]?[messageIndex].turnId == nil {
                messagesByThread[threadId]?[messageIndex].turnId = resolvedTurnId
            }
            applyAssistantSourceItemKeyIfNeeded(
                threadId: threadId,
                messageIndex: messageIndex,
                sourceItemKey: normalizedSourceItemKey
            )
            refreshDerivedPlanMetadata(threadId: threadId, messageIndex: messageIndex)
            resolvedAssistantMessageId = messagesByThread[threadId]?[messageIndex].id
        } else {
            if let explicitItemId,
               let existingItemIndex = messagesByThread[threadId]?.lastIndex(where: { candidate in
                   candidate.role == .assistant && candidate.itemId == explicitItemId
               }) {
                let existingText = messagesByThread[threadId]?[existingItemIndex].text ?? ""
                messagesByThread[threadId]?[existingItemIndex].text = Self.assistantCompletionTextPreservingImages(
                    existingText: existingText,
                    canonicalText: trimmedText
                )
                messagesByThread[threadId]?[existingItemIndex].isStreaming = false
                applyAssistantPhaseIfNeeded(
                    threadId: threadId,
                    messageIndex: existingItemIndex,
                    assistantPhase: normalizedPhase
                )
                if messagesByThread[threadId]?[existingItemIndex].turnId == nil {
                    messagesByThread[threadId]?[existingItemIndex].turnId = resolvedTurnId
                }
                applyAssistantSourceItemKeyIfNeeded(
                    threadId: threadId,
                    messageIndex: existingItemIndex,
                    sourceItemKey: normalizedSourceItemKey
                )
                refreshDerivedPlanMetadata(threadId: threadId, messageIndex: existingItemIndex)
                resolvedAssistantMessageId = messagesByThread[threadId]?[existingItemIndex].id
            } else if let duplicateIndex = messagesByThread[threadId]?.lastIndex(where: { candidate in
                candidate.role == .assistant
                    && Self.normalizedMessageText(candidate.text) == trimmedText
                    && (
                        candidate.isStreaming
                            || (resolvedTurnId != nil && candidate.turnId == resolvedTurnId)
                            || (explicitItemId != nil && candidate.itemId == explicitItemId)
                    )
            }) {
                // Drop duplicated completion payloads that carry the same final assistant text.
                messagesByThread[threadId]?[duplicateIndex].isStreaming = false
                applyAssistantPhaseIfNeeded(
                    threadId: threadId,
                    messageIndex: duplicateIndex,
                    assistantPhase: normalizedPhase
                )
                if messagesByThread[threadId]?[duplicateIndex].itemId == nil, let explicitItemId {
                    messagesByThread[threadId]?[duplicateIndex].itemId = explicitItemId
                }
                if messagesByThread[threadId]?[duplicateIndex].turnId == nil {
                    messagesByThread[threadId]?[duplicateIndex].turnId = resolvedTurnId
                }
                applyAssistantSourceItemKeyIfNeeded(
                    threadId: threadId,
                    messageIndex: duplicateIndex,
                    sourceItemKey: normalizedSourceItemKey
                )
                refreshDerivedPlanMetadata(threadId: threadId, messageIndex: duplicateIndex)
                resolvedAssistantMessageId = messagesByThread[threadId]?[duplicateIndex].id
            } else {
                let newMessage = CodexMessage(
                    id: Self.stableAssistantMessageID(threadId: threadId, turnId: resolvedTurnId, itemId: explicitItemId) ?? UUID().uuidString,
                    threadId: threadId,
                    role: .assistant,
                    assistantPhase: normalizedPhase,
                    text: trimmedText,
                    turnId: resolvedTurnId,
                    itemId: explicitItemId,
                    sourceItemKey: normalizedSourceItemKey,
                    isStreaming: false,
                    deliveryState: .confirmed
                )
                appendMessage(newMessage)
                resolvedAssistantMessageId = newMessage.id
            }
        }

        assistantCompletionFingerprintByThread[threadId] = (text: trimmedText, timestamp: now)

        if let resolvedAssistantMessageId {
            _ = mergeGeneratedImageArtifactsIntoAssistantMessage(
                threadId: threadId,
                turnId: resolvedTurnId,
                assistantMessageId: resolvedAssistantMessageId
            )
        }

        persistMessages()
        if let resolvedAssistantMessageId {
            noteAssistantMessage(
                threadId: threadId,
                turnId: resolvedTurnId,
                assistantMessageId: resolvedAssistantMessageId
            )
        }
        updateCurrentOutput(for: threadId)
    }

    // Keep the bridge alias once it has been proven for this row. It is intentionally
    // write-once: a different alias in the same turn is a distinct assistant item.
    func applyAssistantSourceItemKeyIfNeeded(
        threadId: String,
        messageIndex: Int,
        sourceItemKey: String?
    ) {
        guard let sourceItemKey,
              !sourceItemKey.isEmpty,
              messagesByThread[threadId]?[messageIndex].sourceItemKey == nil else {
            return
        }
        messagesByThread[threadId]?[messageIndex].sourceItemKey = sourceItemKey
    }

    // Desktop live mirroring and the canonical completion stream can expose the
    // same final answer under different provider ids. Reconcile only a proven
    // same-turn final row; commentary and distinct completed prose stay separate.
    func reconcileCanonicalFinalAnswerReplay(
        threadId: String,
        turnId: String,
        providerItemId: String,
        sourceItemKey: String?,
        assistantPhase: String?,
        canonicalText: String
    ) -> String? {
        guard Self.isFinalAnswerAssistantPhase(assistantPhase),
              let candidateIndex = messagesByThread[threadId]?.indices.reversed().first(where: { index in
                  guard let candidate = messagesByThread[threadId]?[index],
                        candidate.role == .assistant,
                        candidate.kind == .chat,
                        candidate.turnId == turnId,
                        candidate.itemId != providerItemId else {
                      return false
                  }

                  let textMatches = Self.assistantFinalReplayTextsMatch(
                      candidate.text,
                      canonicalText
                  )
                  if Self.isFinalAnswerAssistantPhase(candidate.assistantPhase) {
                      return candidate.isStreaming || textMatches
                  }

                  let hasProvisionalIdentity = candidate.itemId.map {
                      CodexSyntheticIdentifiers.isMirrorMintedItemID($0)
                  } ?? true
                  return candidate.assistantPhase == nil
                      && textMatches
                      && (candidate.isStreaming || hasProvisionalIdentity)
              }),
              let existingText = messagesByThread[threadId]?[candidateIndex].text,
              let messageId = messagesByThread[threadId]?[candidateIndex].id else {
            return nil
        }

        messagesByThread[threadId]?[candidateIndex].text = Self.assistantCompletionTextPreservingImages(
            existingText: existingText,
            canonicalText: canonicalText
        )
        messagesByThread[threadId]?[candidateIndex].isStreaming = false
        applyAssistantPhaseIfNeeded(
            threadId: threadId,
            messageIndex: candidateIndex,
            assistantPhase: assistantPhase
        )
        applyAssistantSourceItemKeyIfNeeded(
            threadId: threadId,
            messageIndex: candidateIndex,
            sourceItemKey: sourceItemKey
        )
        promoteAssistantItemIdentity(
            threadId: threadId,
            turnId: turnId,
            messageIndex: candidateIndex,
            providerItemId: providerItemId
        )
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: candidateIndex)
        return messageId
    }

    private static func assistantFinalReplayTextsMatch(_ existing: String, _ incoming: String) -> Bool {
        guard existing.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit,
              incoming.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return existing == incoming
        }
        return existing.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            == incoming.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // A canonical provider id replaces a synthetic or source-rotated live id. Move every live
    // lookup and queued delta in the same mutation so a late chunk cannot revive a second row.
    func promoteAssistantItemIdentity(
        threadId: String,
        turnId: String,
        messageIndex: Int,
        providerItemId: String
    ) {
        guard let oldItemId = messagesByThread[threadId]?[messageIndex].itemId,
              oldItemId != providerItemId else {
            messagesByThread[threadId]?[messageIndex].itemId = providerItemId
            return
        }
        messagesByThread[threadId]?[messageIndex].itemId = providerItemId

        let oldLookupKey = assistantStreamingMessageKey(
            threadId: threadId,
            turnId: turnId,
            itemId: oldItemId
        )
        let newLookupKey = assistantStreamingMessageKey(
            threadId: threadId,
            turnId: turnId,
            itemId: providerItemId
        )
        if let messageID = streamingAssistantMessageByItemKey.removeValue(forKey: oldLookupKey) {
            streamingAssistantMessageByItemKey[newLookupKey] = messageID
        }

        migratePendingAssistantDelta(
            threadId: threadId,
            turnId: turnId,
            sourceItemId: oldItemId,
            destinationItemId: providerItemId
        )
    }

    // Renders image-generation artifacts as assistant image previews without embedding image bytes.
    func appendGeneratedImageReference(
        threadId: String,
        turnId: String?,
        itemId: String?,
        imagePath: String,
        isInspection: Bool = false
    ) {
        let trimmedPath = imagePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            return
        }

        let resolvedTurnId = normalizedStreamingItemID(turnId) ?? activeTurnIdByThread[threadId]
        let resolvedItemId = normalizedStreamingItemID(itemId)
        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }
        if isInspection {
            guard !messages(for: threadId).contains(where: {
                $0.role == .system && $0.turnId == resolvedTurnId
                    && (resolvedItemId == nil || $0.itemId == resolvedItemId)
                    && $0.attachments.contains(where: { $0.sourceURL == trimmedPath })
            }) else { return }
            appendMessage(CodexMessage(
                threadId: threadId,
                role: .system,
                text: String(localized: "Image inspected"),
                turnId: resolvedTurnId,
                itemId: resolvedItemId,
                attachments: [CodexImageAttachment(thumbnailBase64JPEG: "", sourceURL: trimmedPath)]
            ))
            return
        }

        let markdown = "![Generated image](\(Self.markdownImagePath(trimmedPath)))"
        if var threadMessages = messagesByThread[threadId],
           let mergeTarget = generatedImageMergeTarget(
               in: threadMessages,
               turnId: resolvedTurnId,
               itemId: resolvedItemId,
               imagePath: trimmedPath,
               markdown: markdown
            ) {
            let existingIndex = mergeTarget.index
            var existing = threadMessages[existingIndex]
            if existing.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit,
               !existing.text.contains(trimmedPath),
               !existing.text.contains(markdown) {
                existing.text = !Self.hasMeaningfulHistoryText(existing.text)
                    ? markdown
                    : "\(existing.text)\n\n\(markdown)"
            }
            existing.isStreaming = false
            if existing.turnId == nil {
                existing.turnId = resolvedTurnId
            }
            if mergeTarget.canAdoptImageItemId, existing.itemId == nil {
                existing.itemId = resolvedItemId
            }
            threadMessages[existingIndex] = existing
            messagesByThread[threadId] = threadMessages
            refreshDerivedPlanMetadata(threadId: threadId, messageIndex: existingIndex)
        } else {
            let message = CodexMessage(
                id: Self.stableAssistantMessageID(threadId: threadId, turnId: resolvedTurnId, itemId: resolvedItemId)
                    ?? UUID().uuidString,
                threadId: threadId,
                role: .assistant,
                text: markdown,
                turnId: resolvedTurnId,
                itemId: resolvedItemId,
                isStreaming: false,
                deliveryState: .confirmed
            )
            appendMessage(message)
            return
        }

        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    private struct GeneratedImageMergeTarget {
        let index: Int
        let canAdoptImageItemId: Bool
    }

    private func generatedImageMergeTarget(
        in threadMessages: [CodexMessage],
        turnId: String?,
        itemId: String?,
        imagePath: String,
        markdown: String
    ) -> GeneratedImageMergeTarget? {
        if let sameItemIndex = threadMessages.indices.reversed().first(where: { index in
            let candidate = threadMessages[index]
            return candidate.role == .assistant && itemId != nil && candidate.itemId == itemId
        }) {
            return GeneratedImageMergeTarget(index: sameItemIndex, canAdoptImageItemId: true)
        }

        if let sameImageIndex = threadMessages.indices.reversed().first(where: { index in
            let candidate = threadMessages[index]
            return candidate.role == .assistant
                && candidate.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit
                && (candidate.text.contains(imagePath) || candidate.text.contains(markdown))
        }) {
            return GeneratedImageMergeTarget(index: sameImageIndex, canAdoptImageItemId: false)
        }

        // Late image-generation events can arrive after the final prose item, so attach them
        // to the visible assistant answer without stealing that row's item-scoped identity.
        guard let turnId else {
            return nil
        }
        guard let fallbackIndex = threadMessages.indices.reversed().first(where: { index in
            let candidate = threadMessages[index]
            return candidate.role == .assistant
                && candidate.kind == .chat
                && candidate.turnId == turnId
                && Self.isFinalAnswerAssistantPhase(candidate.assistantPhase)
                && !candidate.isStreaming
                && !Self.isGeneratedImageArtifactOnly(candidate.text)
                && Self.hasMeaningfulHistoryText(candidate.text)
        }) else {
            return nil
        }
        return GeneratedImageMergeTarget(index: fallbackIndex, canAdoptImageItemId: false)
    }

    // Folds image-generation artifact rows into the final assistant text for the same turn.
    private func mergeGeneratedImageArtifactsIntoAssistantMessage(
        threadId: String,
        turnId: String?,
        assistantMessageId: String
    ) -> Bool {
        guard let resolvedTurnId = turnId,
              var threadMessages = messagesByThread[threadId],
              let targetIndex = threadMessages.firstIndex(where: { $0.id == assistantMessageId }) else {
            return false
        }

        let artifactMessages = threadMessages.filter { candidate in
            candidate.id != assistantMessageId
                && candidate.role == .assistant
                && candidate.turnId == resolvedTurnId
                && Self.isGeneratedImageArtifactOnly(candidate.text)
        }
        guard !artifactMessages.isEmpty else {
            return false
        }

        var targetMessage = threadMessages[targetIndex]
        guard targetMessage.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return false
        }
        var mergedText = Self.normalizedMessageText(targetMessage.text)
        for artifact in artifactMessages {
            let artifactText = Self.normalizedMessageText(artifact.text)
            guard Self.hasMeaningfulHistoryText(artifactText), !mergedText.contains(artifactText) else {
                continue
            }
            mergedText = mergedText.isEmpty ? artifactText : "\(mergedText)\n\n\(artifactText)"
        }
        targetMessage.text = mergedText
        targetMessage.isStreaming = false
        if targetMessage.turnId == nil {
            targetMessage.turnId = resolvedTurnId
        }

        let artifactIds = Set(artifactMessages.map(\.id))
        threadMessages.removeAll { artifactIds.contains($0.id) }
        guard let updatedTargetIndex = threadMessages.firstIndex(where: { $0.id == assistantMessageId }) else {
            return false
        }
        threadMessages[updatedTargetIndex] = targetMessage
        messagesByThread[threadId] = threadMessages
        refreshDerivedPlanMetadata(threadId: threadId, messageIndex: updatedTargetIndex)
        return true
    }

    private static func isGeneratedImageArtifactOnly(_ text: String) -> Bool {
        let imageReferences = AssistantMarkdownImageReferenceParser.references(in: text)
        guard !imageReferences.isEmpty,
              imageReferences.allSatisfy(\.isCodexGeneratedImage) else {
            return false
        }

        return AssistantMarkdownImageReferenceParser
            .visibleTextRemovingImageSyntax(from: text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    private static func isFinalAnswerAssistantPhase(_ phase: String?) -> Bool {
        phase == "final_answer"
    }

    @discardableResult
    func applyAssistantPhaseIfNeeded(
        threadId: String,
        messageId: String,
        assistantPhase: String?
    ) -> Bool {
        guard let messageIndex = findMessageIndex(threadId: threadId, messageId: messageId) else {
            return false
        }
        return applyAssistantPhaseIfNeeded(
            threadId: threadId,
            messageIndex: messageIndex,
            assistantPhase: assistantPhase
        )
    }

    @discardableResult
    func applyAssistantPhaseIfNeeded(
        threadId: String,
        messageIndex: Int,
        assistantPhase: String?
    ) -> Bool {
        guard let phase = normalizedAssistantPhase(assistantPhase),
              messagesByThread[threadId]?.indices.contains(messageIndex) == true,
              messagesByThread[threadId]?[messageIndex].role == .assistant else {
            return false
        }

        let currentPhase = messagesByThread[threadId]?[messageIndex].assistantPhase
        guard currentPhase == nil || Self.isFinalAnswerAssistantPhase(phase) else {
            return false
        }

        messagesByThread[threadId]?[messageIndex].assistantPhase = phase
        return true
    }

    // Canonical item completions replace prose, but turn-scoped image previews may
    // already be visible in the same bubble and must survive that replacement.
    private static func assistantCompletionTextPreservingImages(
        existingText: String,
        canonicalText: String
    ) -> String {
        let trimmedCanonicalText = Self.normalizedMessageText(canonicalText)
        guard existingText.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit,
              trimmedCanonicalText.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return trimmedCanonicalText
        }
        let existingImageReferences = AssistantMarkdownImageReferenceParser.references(in: existingText)
            .filter(\.isCodexGeneratedImage)
        guard !existingImageReferences.isEmpty else {
            return trimmedCanonicalText
        }

        var preservedText = trimmedCanonicalText
        let canonicalImagePaths = Set(
            AssistantMarkdownImageReferenceParser.references(in: trimmedCanonicalText).map(\.path)
        )
        var appendedImagePaths = canonicalImagePaths

        for reference in existingImageReferences where !appendedImagePaths.contains(reference.path) {
            let altText = reference.altText.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = altText.isEmpty ? "Generated image" : altText
            let markdown = "![\(label)](\(Self.markdownImagePath(reference.path)))"
            preservedText = preservedText.isEmpty ? markdown : "\(preservedText)\n\n\(markdown)"
            appendedImagePaths.insert(reference.path)
        }

        return preservedText
    }

    // Suppresses completion replays that resend the whole assistant block already shown around tool rows.
    private func absorbAssistantBlockReplayCompletion(
        threadId: String,
        turnId: String?,
        itemId: String?,
        text: String
    ) -> String? {
        guard var threadMessages = messagesByThread[threadId] else {
            return nil
        }

        if let exactReplayIndex = AssistantReplayDeduper.exactReplayMessageIndex(
            in: threadMessages,
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            text: text
        ) {
            var didMutate = false
            if threadMessages[exactReplayIndex].isStreaming {
                threadMessages[exactReplayIndex].isStreaming = false
                didMutate = true
            }
            if threadMessages[exactReplayIndex].turnId == nil, let turnId {
                threadMessages[exactReplayIndex].turnId = turnId
                didMutate = true
            }
            if didMutate {
                messagesByThread[threadId] = threadMessages
            }
            return threadMessages[exactReplayIndex].id
        }

        if let imageMergedReplay = imageMergedReplayMessage(
            in: threadMessages,
            threadId: threadId,
            turnId: turnId,
            text: text
        ) {
            let existingText = threadMessages[imageMergedReplay.index].text
            let canonicalText = Self.canonicalTextRemovingReplayedImagePreview(
                text,
                previewText: imageMergedReplay.previewText
            )
            threadMessages[imageMergedReplay.index].text = Self.assistantCompletionTextPreservingImages(
                existingText: existingText,
                canonicalText: canonicalText
            )
            threadMessages[imageMergedReplay.index].isStreaming = false
            if threadMessages[imageMergedReplay.index].turnId == nil, let turnId {
                threadMessages[imageMergedReplay.index].turnId = turnId
            }
            messagesByThread[threadId] = threadMessages
            refreshDerivedPlanMetadata(threadId: threadId, messageIndex: imageMergedReplay.index)
            return threadMessages[imageMergedReplay.index].id
        }

        guard let assistantIndices = AssistantReplayDeduper.blockReplayMessageIndices(
            in: threadMessages,
            threadId: threadId,
            turnId: turnId,
            text: text
        ),
        let terminalIndex = assistantIndices.last else {
            return nil
        }

        var didMutate = false
        for index in assistantIndices where threadMessages[index].isStreaming {
            threadMessages[index].isStreaming = false
            didMutate = true
        }
        if threadMessages[terminalIndex].turnId == nil, let turnId {
            threadMessages[terminalIndex].turnId = turnId
            didMutate = true
        }
        if didMutate {
            messagesByThread[threadId] = threadMessages
        }
        return threadMessages[terminalIndex].id
    }

    // Image generation can finish on a preparatory assistant row before the final
    // completion replays that same prose plus the terminal answer.
    private func imageMergedReplayMessage(
        in messages: [CodexMessage],
        threadId: String,
        turnId: String?,
        text: String
    ) -> (index: Int, previewText: String)? {
        guard text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return nil
        }
        let replayText = Self.normalizedMessageText(text)
        guard !replayText.isEmpty else {
            return nil
        }

        let normalizedTurnId = normalizedStreamingItemID(turnId)
        for index in messages.indices.reversed() {
            let candidate = messages[index]
            guard candidate.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
                continue
            }
            let imageReferences = AssistantMarkdownImageReferenceParser.references(in: candidate.text)
            guard candidate.role == .assistant,
                  candidate.threadId == threadId,
                  Self.hasMeaningfulHistoryText(candidate.text),
                  !imageReferences.isEmpty,
                  imageReferences.allSatisfy(\.isCodexGeneratedImage) else {
                continue
            }

            if let normalizedTurnId,
               let candidateTurnId = normalizedStreamingItemID(candidate.turnId),
               candidateTurnId != normalizedTurnId {
                continue
            }

            let candidateTextWithoutImages = AssistantMarkdownImageReferenceParser
                .visibleTextRemovingImageSyntax(from: candidate.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard candidateTextWithoutImages.count >= 24 else {
                continue
            }

            if replayText.contains(Self.normalizedMessageText(candidateTextWithoutImages)) {
                return (index, candidateTextWithoutImages)
            }
        }
        return nil
    }

    private static func canonicalTextRemovingReplayedImagePreview(_ text: String, previewText: String) -> String {
        guard text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit,
              previewText.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return Self.normalizedMessageText(text)
        }
        let trimmedText = Self.normalizedMessageText(text)
        let trimmedPreview = Self.normalizedMessageText(previewText)
        guard !trimmedText.isEmpty,
              !trimmedPreview.isEmpty,
              let range = trimmedText.range(of: trimmedPreview) else {
            return trimmedText
        }

        let prunedText = (trimmedText[..<range.lowerBound] + trimmedText[range.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prunedText.isEmpty ? trimmedText : prunedText
    }

    private func imagePreviewAssistantCompletionIndex(
        threadId: String,
        turnId: String,
        itemId: String?,
        text: String
    ) -> Int? {
        guard itemId == nil else {
            return nil
        }
        guard text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
            return nil
        }

        let normalizedText = Self.normalizedMessageText(text)
        guard !normalizedText.isEmpty,
              let threadMessages = messagesByThread[threadId] else {
            return nil
        }

        return threadMessages.indices.reversed().first { index in
            let candidate = threadMessages[index]
            guard candidate.text.utf8.count <= MessageTextProcessingPolicy.largeTextByteLimit else {
                return false
            }
            let imageReferences = AssistantMarkdownImageReferenceParser.references(in: candidate.text)
            guard candidate.role == .assistant,
                  candidate.threadId == threadId,
                  candidate.turnId == turnId,
                  !candidate.isStreaming,
                  Self.normalizedMessageText(candidate.text) != normalizedText,
                  !imageReferences.isEmpty,
                  imageReferences.allSatisfy(\.isCodexGeneratedImage) else {
                return false
            }

            if let itemId,
               let candidateItemId = normalizedStreamingItemID(candidate.itemId),
               candidateItemId == itemId {
                return false
            }

            return true
        }
    }

    func removeAssistantStreamingLookups(messageId: String) {
        streamingAssistantFallbackMessageByTurnID = streamingAssistantFallbackMessageByTurnID.filter { $0.value != messageId }
        streamingAssistantMessageByItemKey = streamingAssistantMessageByItemKey.filter { $0.value != messageId }
    }

    // The live fast path removes a streaming assistant row as soon as its text turns
    // out to replay an already-present terminal row (see updateStreamingAssistantOutput).
    // During a catch-up burst that fast path is gated, so the settle runs one bounded
    // pass with the same semantics before the snapshot rebuild.
    func pruneStreamingAssistantReplayRowsAfterCatchUp(threadId: String) {
        guard let messages = messagesByThread[threadId], !messages.isEmpty else {
            return
        }

        var nextMessages = messages
        var removedMessageIDs: [String] = []
        // Newest-first keeps earlier indices valid while removing.
        for index in nextMessages.indices.reversed() {
            let message = nextMessages[index]
            guard message.role == .assistant, message.isStreaming else {
                continue
            }
            guard let terminalMessageId = assistantReplayTargetMessageId(
                in: nextMessages,
                threadId: threadId,
                turnId: message.turnId,
                itemId: message.itemId,
                text: message.text,
                excludingMessageID: message.id
            ) else {
                continue
            }

            nextMessages.remove(at: index)
            removedMessageIDs.append(message.id)
            if let turnId = message.turnId {
                noteAssistantMessage(
                    threadId: threadId,
                    turnId: turnId,
                    assistantMessageId: terminalMessageId
                )
            }
        }

        guard !removedMessageIDs.isEmpty else {
            return
        }
        messagesByThread[threadId] = nextMessages
        for messageId in removedMessageIDs {
            removeAssistantStreamingLookups(messageId: messageId)
        }
        persistMessages()
    }

    func assistantReplayTargetMessageId(
        in messages: [CodexMessage],
        threadId: String,
        turnId: String?,
        itemId: String?,
        text: String,
        excludingMessageID: String
    ) -> String? {
        if let exactReplayIndex = AssistantReplayDeduper.exactReplayMessageIndex(
            in: messages,
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            text: text,
            excludingMessageID: excludingMessageID
        ) {
            return messages[exactReplayIndex].id
        }

        guard let replayIndices = AssistantReplayDeduper.blockReplayMessageIndices(
            in: messages,
            threadId: threadId,
            turnId: turnId,
            text: text,
            excludingMessageID: excludingMessageID
        ) else {
            return nil
        }
        return replayIndices.last.map { messages[$0].id }
    }

    func knownAssistantTurnId(threadId: String, itemId: String) -> String? {
        messagesByThread[threadId]?.reversed().first(where: { message in
            message.role == .assistant
                && message.itemId == itemId
                && !(message.turnId ?? "").isEmpty
        })?.turnId
    }

    // Supplies a stable, non-actionable identity while the runtime has not yet
    // attached a canonical turn id. This lets turn-less item deltas share one
    // timeline row without making Stop send a synthetic id to app-server.
    func provisionalIDLessTurnID(for threadId: String, startsNewRun: Bool) -> String {
        if !startsNewRun, let existing = provisionalIDLessTurnIDByThread[threadId] {
            return existing
        }
        let provisionalTurnID = CodexSyntheticIdentifiers.provisionalIDLessTurnID()
        provisionalIDLessTurnIDByThread[threadId] = provisionalTurnID
        threadIdByTurnID[provisionalTurnID] = threadId
        return provisionalTurnID
    }

    // Canonical lifecycle can arrive after item output. Rebind the provisional
    // rows and volatile lookup keys before later deltas use the real identity.
    func promoteProvisionalIDLessTurnIfNeeded(threadId: String, canonicalTurnID: String) {
        guard let provisionalTurnID = provisionalIDLessTurnIDByThread.removeValue(forKey: threadId),
              provisionalTurnID != canonicalTurnID else {
            return
        }

        flushPendingAssistantDeltas(for: threadId, turnId: provisionalTurnID)
        flushPendingSystemDeltasForTurn(threadId: threadId, turnId: provisionalTurnID)

        if var threadMessages = messagesByThread[threadId] {
            var didMutate = false
            for index in threadMessages.indices where threadMessages[index].turnId == provisionalTurnID {
                threadMessages[index].turnId = canonicalTurnID
                didMutate = true
            }
            if didMutate {
                messagesByThread[threadId] = threadMessages
                persistMessages()
                updateCurrentOutput(for: threadId)
            }
        }

        let provisionalTurnKey = streamingMessageKey(threadId: threadId, turnId: provisionalTurnID)
        let canonicalTurnKey = streamingMessageKey(threadId: threadId, turnId: canonicalTurnID)
        if let messageID = streamingAssistantFallbackMessageByTurnID.removeValue(forKey: provisionalTurnKey) {
            streamingAssistantFallbackMessageByTurnID[canonicalTurnKey] = messageID
        }
        let provisionalItemPrefix = "\(provisionalTurnKey)|item:"
        let provisionalItemKeys = streamingAssistantMessageByItemKey.keys.filter {
            $0.hasPrefix(provisionalItemPrefix)
        }
        for provisionalKey in provisionalItemKeys {
            guard let messageID = streamingAssistantMessageByItemKey.removeValue(forKey: provisionalKey) else {
                continue
            }
            let itemSuffix = provisionalKey.dropFirst(provisionalTurnKey.count)
            streamingAssistantMessageByItemKey[canonicalTurnKey + itemSuffix] = messageID
        }
        threadIdByTurnID.removeValue(forKey: provisionalTurnID)
        threadIdByTurnID[canonicalTurnID] = threadId
    }

    func markMessageDeliveryState(
        threadId: String,
        messageId: String,
        state: CodexMessageDeliveryState,
        turnId: String? = nil
    ) {
        guard !messageId.isEmpty,
              let messageIndex = findMessageIndex(threadId: threadId, messageId: messageId) else {
            return
        }

        messagesByThread[threadId]?[messageIndex].deliveryState = state
        if let turnId, messagesByThread[threadId]?[messageIndex].turnId == nil {
            messagesByThread[threadId]?[messageIndex].turnId = turnId
        }
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    func confirmLatestPendingUserMessage(threadId: String, turnId: String) {
        guard !turnId.isEmpty,
              var threadMessages = messagesByThread[threadId] else {
            return
        }

        guard let index = threadMessages.indices.reversed().first(where: { idx in
            let candidate = threadMessages[idx]
            return candidate.role == .user
                && candidate.deliveryState == .pending
                && (candidate.turnId == nil || candidate.turnId == turnId)
        }) else {
            return
        }

        threadMessages[index].deliveryState = .confirmed
        threadMessages[index].turnId = turnId
        messagesByThread[threadId] = threadMessages
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    func removeLatestFailedUserMessage(
        threadId: String,
        matchingText: String,
        matchingAttachments: [CodexImageAttachment] = []
    ) {
        let normalizedText = Self.normalizedMessageText(matchingText)
        let matchingAttachmentSignature = matchingAttachments
            .map(\.stableIdentityKey)
            .joined(separator: "|")

        guard (!normalizedText.isEmpty || !matchingAttachmentSignature.isEmpty),
              var threadMessages = messagesByThread[threadId] else {
            return
        }

        guard let index = threadMessages.indices.reversed().first(where: { index in
            let message = threadMessages[index]
            let messageAttachmentSignature = message.attachments
                .map(\.stableIdentityKey)
                .joined(separator: "|")
            let matchesText = normalizedText.isEmpty
                || Self.historyTextsMatch(message.text, matchingText)
            let matchesAttachments = matchingAttachmentSignature.isEmpty
                || messageAttachmentSignature == matchingAttachmentSignature
            return message.role == .user
                && message.deliveryState == .failed
                && matchesText
                && matchesAttachments
        }) else {
            return
        }

        threadMessages.remove(at: index)
        messagesByThread[threadId] = threadMessages
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    // Removes a known optimistic user row when text matching is not reliable, such as mention-only sends.
    @discardableResult
    func removeUserMessage(threadId: String, messageId: String) -> Bool {
        guard !messageId.isEmpty,
              var threadMessages = messagesByThread[threadId],
              let index = findMessageIndex(threadId: threadId, messageId: messageId),
              threadMessages.indices.contains(index),
              threadMessages[index].role == .user else {
            return false
        }

        threadMessages.remove(at: index)
        messagesByThread[threadId] = threadMessages
        messageIndexCacheByThread[threadId] = nil
        persistMessages()
        updateCurrentOutput(for: threadId)
        return true
    }

    // Marks streaming assistant state complete once turn/completed arrives.
    func markTurnCompleted(threadId: String, turnId: String?) {
        let resolvedTurnId = turnId
            ?? activeTurnIdByThread[threadId]
            ?? provisionalIDLessTurnIDByThread[threadId]
        promoteDisplacedActiveTurnIfNeeded(
            threadId: threadId,
            completedTurnId: resolvedTurnId
        )
        let currentActiveTurnId = activeTurnIdByThread[threadId]
        flushPendingAssistantDeltas(for: threadId, turnId: resolvedTurnId)
        flushPendingSystemDeltasForTurn(threadId: threadId, turnId: resolvedTurnId)

        // Desktop can report a late terminal event for turn A after turn B has
        // already become the thread's active turn. Completing A must not clear
        // B's running badge and then wait for a later state probe to restore it.
        let completesCurrentThreadRun = turnCompletionMatchesCurrentThreadRun(
            threadId: threadId,
            completedTurnId: resolvedTurnId,
            currentActiveTurnId: currentActiveTurnId
        )
        if completesCurrentThreadRun {
            clearRunningState(for: threadId)
            clearRunningThreadWatch(threadId)
        }
        let shouldFinalizePlanSteps: Bool = {
            if let resolvedTurnId {
                return turnTerminalState(for: resolvedTurnId, threadId: threadId) == .completed
            }
            return latestTurnTerminalStateByThread[threadId] == .completed
        }()

        if let resolvedTurnId {
            clearAssistantStreamingState(threadId: threadId, turnId: resolvedTurnId)
        }

        if let resolvedTurnId,
           currentActiveTurnId == resolvedTurnId {
            setActiveTurnID(nil, for: threadId)
        } else if resolvedTurnId == nil {
            setActiveTurnID(nil, for: threadId)
        }

        if let resolvedTurnId,
           activeTurnId == resolvedTurnId {
            activeTurnId = nil
        }

        updateBackgroundRunGraceTask()

        // Some servers never emit explicit item/completed for reasoning/fileChange.
        // Close both turn-bound and orphan system stream rows, but keep reasoning content visible.
        if var threadMessages = messagesByThread[threadId] {
            var didMutate = false
            let belongsToCompletedTurn: (CodexMessage) -> Bool = { message in
                if let resolvedTurnId {
                    return message.turnId == resolvedTurnId
                        || (completesCurrentThreadRun && message.turnId == nil)
                }
                return completesCurrentThreadRun && message.isStreaming
            }

            for index in threadMessages.indices where threadMessages[index].role == .system
                && threadMessages[index].isStreaming {
                let belongsToTurn = belongsToCompletedTurn(threadMessages[index])
                guard belongsToTurn else { continue }
                threadMessages[index].isStreaming = false
                if var review = threadMessages[index].autoApprovalReview,
                   review.status == .inProgress {
                    review.status = .aborted
                    review.completedAtMs = Int(Date().timeIntervalSince1970 * 1_000)
                    threadMessages[index].autoApprovalReview = review
                }
                didMutate = true
            }

            for index in threadMessages.indices where threadMessages[index].role == .system
                && threadMessages[index].kind == .plan {
                let belongsToTurn = belongsToCompletedTurn(threadMessages[index])
                guard belongsToTurn else { continue }

                switch threadMessages[index].resolvedPlanPresentation {
                case .resultCompletedItem:
                    let nextPresentation: CodexPlanPresentation = shouldFinalizePlanSteps ? .resultReady : .resultClosed
                    if threadMessages[index].planPresentation != nextPresentation {
                        threadMessages[index].planPresentation = nextPresentation
                    }
                    refreshDerivedPlanMetadata(in: &threadMessages, index: index)
                    didMutate = true
                case .resultStreaming:
                    if threadMessages[index].planPresentation != .resultClosed {
                        threadMessages[index].planPresentation = .resultClosed
                        threadMessages[index].proposedPlan = nil
                        didMutate = true
                    }
                default:
                    break
                }
            }

            // Successful completions can land before the server publishes a final
            // "all steps completed" plan snapshot, so normalize stale progress steps here.
            if shouldFinalizePlanSteps {
                let fallbackPlanIndex: Int? = {
                    guard resolvedTurnId == nil else { return nil }
                    return threadMessages.indices.reversed().first(where: { index in
                        let candidate = threadMessages[index]
                        return candidate.role == .system
                            && candidate.kind == .plan
                            && candidate.resolvedPlanPresentation == .progress
                            && candidate.planState?.steps.contains(where: { $0.status != .completed }) == true
                    })
                }()

                for index in threadMessages.indices where threadMessages[index].role == .system
                    && threadMessages[index].kind == .plan {
                    let belongsToTurn = belongsToCompletedTurn(threadMessages[index])
                        || fallbackPlanIndex == index
                    guard belongsToTurn,
                          threadMessages[index].resolvedPlanPresentation == .progress,
                          let planState = threadMessages[index].planState,
                          !planState.steps.isEmpty,
                          planState.steps.contains(where: { $0.status != .completed }) else {
                        continue
                    }

                    threadMessages[index].planState = CodexPlanState(
                        explanation: planState.explanation,
                        steps: planState.steps.map { step in
                            CodexPlanStep(id: step.id, step: step.step, status: .completed)
                        }
                    )
                    didMutate = true
                }
            }

            let priorCount = threadMessages.count
            if let resolvedTurnId {
                threadMessages.removeAll {
                    $0.role == .system
                        && $0.kind == .thinking
                        && ($0.turnId == resolvedTurnId
                            || (completesCurrentThreadRun && $0.turnId == nil))
                        && shouldPruneThinkingRowAfterTurnCompletion($0)
                }
            } else if completesCurrentThreadRun {
                threadMessages.removeAll {
                    $0.role == .system
                        && $0.kind == .thinking
                        && shouldPruneThinkingRowAfterTurnCompletion($0)
                }
            }
            if threadMessages.count != priorCount {
                didMutate = true
            }

            if didMutate {
                messagesByThread[threadId] = threadMessages
            }
        }

        let completedThreadItemKeyPrefix = "\(threadId)|item:"
        streamingSystemMessageByItemID = streamingSystemMessageByItemID.filter { key, messageId in
            guard key.hasPrefix(completedThreadItemKeyPrefix) else {
                return true
            }
            guard let index = findMessageIndex(threadId: threadId, messageId: messageId),
                  let message = messagesByThread[threadId]?[index] else {
                return false
            }
            guard message.role == .system else {
                return true
            }
            if message.kind == .thinking {
                if let resolvedTurnId {
                    return message.turnId != resolvedTurnId
                        && (!completesCurrentThreadRun || message.turnId != nil)
                }
                return !completesCurrentThreadRun
            }
            if let resolvedTurnId {
                return message.turnId != resolvedTurnId
                    && (!completesCurrentThreadRun || message.turnId != nil)
            }
            return !completesCurrentThreadRun || !message.isStreaming
        }

        // Keep turn->thread mapping after completion to support late-arriving
        // notifications (e.g. turn/diff/updated emitted right after turn/completed).
        persistMessages()
        updateCurrentOutput(for: threadId)
    }

    // Promotes an older overlapping run when the newest identified turn finishes.
    // The snapshot refresh remains authoritative, but this prevents the running UI
    // and Stop control from dropping during the recovery round trip.
    @discardableResult
    func promoteDisplacedActiveTurnIfNeeded(threadId: String, completedTurnId: String?) -> Bool {
        guard let completedTurnId else {
            return false
        }

        displacedActiveTurnIDsByThread[threadId]?.remove(completedTurnId)
        guard activeTurnIdByThread[threadId] == completedTurnId,
              let promotedTurnId = displacedActiveTurnIDsByThread[threadId]?.popFirst() else {
            if displacedActiveTurnIDsByThread[threadId]?.isEmpty == true {
                displacedActiveTurnIDsByThread.removeValue(forKey: threadId)
            }
            return false
        }

        if displacedActiveTurnIDsByThread[threadId]?.isEmpty == true {
            displacedActiveTurnIDsByThread.removeValue(forKey: threadId)
        }
        setActiveTurnID(promotedTurnId, for: threadId)
        threadIdByTurnID[promotedTurnId] = threadId
        markThreadAsRunning(threadId)
        setProtectedRunningFallback(false, for: threadId)
        if activeTurnId == completedTurnId {
            activeTurnId = promotedTurnId
        }
        return true
    }

    // An identified completion displaced by a newer id-less start belongs to the
    // older run even though there is temporarily no current active turn id.
    func turnCompletionMatchesCurrentThreadRun(
        threadId: String,
        completedTurnId: String?,
        currentActiveTurnId: String?
    ) -> Bool {
        guard let completedTurnId else {
            return true
        }
        if let currentActiveTurnId {
            return completedTurnId == currentActiveTurnId
        }
        if supersededTurnIDsByIDLessRunByThread[threadId]?.contains(completedTurnId) == true,
           (protectedRunningFallbackThreadIDs.contains(threadId)
                || pendingReconnectRunContinuityThreadIDs.contains(threadId)) {
            return false
        }
        return true
    }

    // Converts all pending streaming bubbles to completed state after transport failures.
    func finalizeAllStreamingState(preserveRunLifecycle: Bool = false) {
        flushAllPendingStreamingDeltas()
        var didMutate = false

        let preservedThreadIDs: Set<String> = preserveRunLifecycle
            ? runningThreadIDs
                .union(protectedRunningFallbackThreadIDs)
                .union(activeTurnIdByThread.keys)
            : []

        for threadId in messagesByThread.keys {
            guard var threadMessages = messagesByThread[threadId] else { continue }

            if preservedThreadIDs.contains(threadId) {
                continue
            }

            var localChanged = false
            for index in threadMessages.indices where threadMessages[index].isStreaming {
                threadMessages[index].isStreaming = false
                if var review = threadMessages[index].autoApprovalReview,
                   review.status == .inProgress {
                    review.status = .aborted
                    review.completedAtMs = Int(Date().timeIntervalSince1970 * 1_000)
                    threadMessages[index].autoApprovalReview = review
                }
                localChanged = true
            }

            if localChanged {
                messagesByThread[threadId] = threadMessages
                didMutate = true
            }
        }

        // A reconnect can re-announce the same in-flight turn after these
        // volatile running flags are cleared. Preserve one continuity claim so
        // its start event does not look like a brand-new run generation.
        pendingReconnectRunContinuityThreadIDs.formUnion(runningThreadIDs)
        pendingReconnectRunContinuityThreadIDs.formUnion(protectedRunningFallbackThreadIDs)
        pendingReconnectRunContinuityThreadIDs.formUnion(activeTurnIdByThread.keys)

        if !preserveRunLifecycle {
            activeTurnId = nil
            activeTurnIdByThread.removeAll()
            threadsPendingCompletionHaptic.removeAll()
            clearAllRunningState()
            displacedActiveTurnIDsByThread.removeAll()
            supersededTurnIDsByIDLessRunByThread.removeAll()
            provisionalIDLessTurnIDByThread.removeAll()
        }
        if preserveRunLifecycle {
            let preservedMessageIDs = Set(preservedThreadIDs.flatMap { threadID in
                (messagesByThread[threadID] ?? []).filter(\.isStreaming).map(\.id)
            })
            streamingAssistantFallbackMessageByTurnID = streamingAssistantFallbackMessageByTurnID.filter {
                preservedMessageIDs.contains($0.value)
            }
            streamingAssistantMessageByItemKey = streamingAssistantMessageByItemKey.filter {
                preservedMessageIDs.contains($0.value)
            }
            streamingSystemMessageByItemID = streamingSystemMessageByItemID.filter {
                preservedMessageIDs.contains($0.value)
            }
        } else {
            streamingAssistantFallbackMessageByTurnID.removeAll()
            streamingAssistantMessageByItemKey.removeAll()
            streamingSystemMessageByItemID.removeAll()
        }
        pendingAssistantDeltaByStreamID.removeAll()
        pendingAssistantDeltaContextByStreamID.removeAll()
        pendingAssistantDeltaStreamOrder.removeAll()
        pendingAssistantDeltaFlushTask?.cancel()
        pendingAssistantDeltaFlushTask = nil
        if !preserveRunLifecycle {
            threadIdByTurnID.removeAll()
        }

        if didMutate {
            persistCurrentMacMessages()
            if let activeThreadId {
                updateCurrentOutput(for: activeThreadId)
            }
        }
    }
}
