// FILE: CodexService+IncomingDeltas.swift
// Purpose: Handles reasoning, file-change, tool-call, command-execution deltas, and turn diffs.
// Layer: Service
// Exports: CodexService delta handlers
// Depends on: RPCMessage

import Foundation

extension CodexService {
    func appendReasoningDelta(
        from paramsObject: IncomingParamsObject?,
        method: String
    ) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)

        let isSummary = method == "item/reasoning/summaryTextDelta" || method == "item/reasoning/summaryPartAdded"
        let summaryIndex = if isSummary {
            paramsObject["summaryIndex"]?.intValue
                ?? paramsObject["summary_index"]?.intValue
                ?? eventObject?["summaryIndex"]?.intValue
                ?? eventObject?["summary_index"]?.intValue
                ?? 0
        } else {
            0
        }
        let embeddedDelta = extractTextDelta(from: paramsObject)
        let delta: String
        if method == "item/reasoning/summaryPartAdded" {
            // A summary part is a separate visible trace. Preserve that boundary
            // while streaming so `<!-- -->**Next summary**` cannot be parsed as
            // disclosure detail before item/completed replaces the snapshot.
            delta = "\(summaryIndex > 0 ? "\n\n" : "")\(embeddedDelta)"
        } else {
            delta = embeddedDelta
        }
        guard !delta.isEmpty else { return }

        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return
        }
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]

        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }

        let isReasoningTurnActive: Bool
        if let resolvedTurnId, !resolvedTurnId.isEmpty {
            if activeTurnIdByThread[threadId] == resolvedTurnId {
                isReasoningTurnActive = true
            } else {
                isReasoningTurnActive = activeTurnIdByThread[threadId] == nil
                    && runningThreadIDs.contains(threadId)
            }
        } else {
            isReasoningTurnActive = activeTurnIdByThread[threadId] != nil
                || runningThreadIDs.contains(threadId)
        }
        if !isReasoningTurnActive {
            let lateItemId = extractItemID(from: paramsObject, eventObject: eventObject)
            _ = mergeLateReasoningDeltaIfPossible(
                threadId: threadId,
                turnId: resolvedTurnId,
                itemId: lateItemId,
                delta: delta
            )
            return
        }

        let itemId = extractItemID(from: paramsObject, eventObject: eventObject)
        if isSummary {
            recordDisplayIslandReasoning(
                threadId: threadId,
                turnId: resolvedTurnId,
                itemId: itemId,
                partIndex: summaryIndex,
                text: embeddedDelta,
                isSnapshot: false
            )
        }
        if let itemId, !itemId.isEmpty {
            appendStreamingSystemItemDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                itemId: itemId,
                kind: .thinking,
                delta: delta
            )
            return
        }

        if let resolvedTurnId, !resolvedTurnId.isEmpty {
            appendStreamingSystemTurnDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                kind: .thinking,
                delta: delta
            )
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: delta,
            turnId: resolvedTurnId,
            kind: .thinking
        )
    }

    func appendFileChangeDelta(from paramsObject: IncomingParamsObject?) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)

        let delta = extractTextDelta(from: paramsObject)
        guard !delta.isEmpty else { return }

        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return
        }
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]

        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }

        let itemId = extractItemID(from: paramsObject, eventObject: eventObject)
        if let itemId, !itemId.isEmpty {
            appendStreamingSystemItemDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                itemId: itemId,
                kind: .fileChange,
                delta: delta
            )
            return
        }

        if let resolvedTurnId, !resolvedTurnId.isEmpty {
            appendStreamingSystemTurnDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                kind: .fileChange,
                delta: delta
            )
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: delta,
            turnId: resolvedTurnId,
            kind: .fileChange
        )
    }

    func appendToolCallDelta(from paramsObject: IncomingParamsObject?) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)
        let itemObject = extractIncomingItemObject(from: paramsObject, eventObject: eventObject)

        let delta = extractTextDelta(from: paramsObject)
        guard !delta.isEmpty else { return }
        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return
        }
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]

        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }

        guard isLikelyFileChangeToolCall(itemObject: itemObject, fallbackText: delta) else {
            let activityLines = extractToolCallActivityLines(from: delta)
            guard !activityLines.isEmpty else {
                return
            }
            let itemId = extractItemID(from: paramsObject, eventObject: eventObject, itemObject: itemObject)
            let activityText = activityLines.joined(separator: "\n")
            if let itemId, !itemId.isEmpty {
                appendStreamingSystemItemDelta(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    itemId: itemId,
                    kind: .toolActivity,
                    delta: activityText
                )
                return
            }
            if let resolvedTurnId, !resolvedTurnId.isEmpty {
                appendStreamingSystemTurnDelta(
                    threadId: threadId,
                    turnId: resolvedTurnId,
                    kind: .toolActivity,
                    delta: activityText
                )
                return
            }
            appendSystemMessage(
                threadId: threadId,
                text: activityText,
                turnId: resolvedTurnId,
                kind: .toolActivity
            )
            return
        }

        let itemId = extractItemID(from: paramsObject, eventObject: eventObject, itemObject: itemObject)
        if let itemId, !itemId.isEmpty {
            appendStreamingSystemItemDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                itemId: itemId,
                kind: .fileChange,
                delta: delta
            )
            return
        }

        if let resolvedTurnId, !resolvedTurnId.isEmpty {
            appendStreamingSystemTurnDelta(
                threadId: threadId,
                turnId: resolvedTurnId,
                kind: .fileChange,
                delta: delta
            )
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: delta,
            turnId: resolvedTurnId,
            kind: .fileChange
        )
    }

    func appendCommandExecutionDelta(from paramsObject: IncomingParamsObject?) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)
        let itemObject = extractIncomingItemObject(from: paramsObject, eventObject: eventObject)
        let payloadObject = itemObject ?? eventObject ?? paramsObject

        guard let context = resolveCommandExecutionMessageContext(
            paramsObject: paramsObject,
            eventObject: eventObject,
            itemObject: itemObject
        ) else {
            return
        }

        if let itemId = context.itemId, !itemId.isEmpty {
            let hasCommandHint = extractCommandExecutionCommand(from: payloadObject) != nil
                || payloadObject["command"] != nil
                || payloadObject["cmd"] != nil
            if !hasCommandHint {
                if existingCommandExecutionRow(threadId: context.threadId, itemId: itemId) != nil {
                    return
                }
            }
        }

        let statusText = decodeCommandExecutionStatusText(
            payloadObject,
            threadId: context.threadId,
            isCompleted: false
        )
        appendCommandExecutionOutputToDetails(itemId: context.itemId, paramsObject: paramsObject, eventObject: eventObject)
        publishCommandExecutionStatus(
            context: context,
            statusText: statusText,
            isStreaming: true
        )
    }

    func handleCommandExecutionTerminalInteraction(from paramsObject: IncomingParamsObject?) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)
        guard let context = resolveCommandExecutionMessageContext(
            paramsObject: paramsObject,
            eventObject: eventObject
        ) else {
            return
        }
        guard let itemId = context.itemId,
              !itemId.isEmpty else {
            return
        }

        let eventType = commandExecutionEventType(eventObject: eventObject, paramsObject: paramsObject)
        let state = decodeCommandRunViewState(
            payloadObject: eventObject ?? paramsObject,
            paramsObject: paramsObject,
            eventType: eventType
        )
        let statusText = commandExecutionStatusText(for: state)
        let existingRunRow = existingCommandExecutionRow(threadId: context.threadId, itemId: itemId)

        if let existingRunRow {
            // Ignore late status-less terminal interaction updates that would regress a completed row.
            if !existingRunRow.isStreaming, state.phase == .running {
                return
            }

            if state.shortCommand.lowercased() != "command" || state.phase != .running {
                publishCommandExecutionStatus(
                    context: context,
                    statusText: statusText,
                    isStreaming: state.phase == .running
                )
            }
            return
        }

        publishCommandExecutionStatus(
            context: context,
            statusText: statusText,
            isStreaming: state.phase == .running
        )
    }

    private func resolveCommandExecutionMessageContext(
        paramsObject: IncomingParamsObject,
        eventObject: IncomingParamsObject?,
        itemObject: IncomingParamsObject? = nil
    ) -> CommandExecutionMessageContext? {
        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return nil
        }
        let resolvedTurnId = turnId ?? activeTurnIdByThread[threadId]
        if let resolvedTurnId {
            threadIdByTurnID[resolvedTurnId] = threadId
        }

        let itemId = extractItemID(
            from: paramsObject,
            eventObject: eventObject,
            itemObject: itemObject
        )
        return CommandExecutionMessageContext(
            threadId: threadId,
            turnId: resolvedTurnId,
            itemId: itemId
        )
    }

    private func commandExecutionEventType(
        eventObject: IncomingParamsObject?,
        paramsObject: IncomingParamsObject
    ) -> String? {
        let rawEventType = firstNonEmptyString([
            eventObject?["type"]?.stringValue,
            eventObject?["event_type"]?.stringValue,
            paramsObject["type"]?.stringValue,
            paramsObject["event_type"]?.stringValue,
        ])
        return rawEventType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func existingCommandExecutionRow(threadId: String, itemId: String) -> CodexMessage? {
        messagesByThread[threadId]?.first(where: { message in
            message.role == .system
                && message.kind == .commandExecution
                && message.itemId == itemId
        })
    }

    private func publishCommandExecutionStatus(
        context: CommandExecutionMessageContext,
        statusText: String,
        isStreaming: Bool
    ) {
        if let itemId = context.itemId, !itemId.isEmpty {
            upsertStreamingSystemItemMessage(
                threadId: context.threadId,
                turnId: context.turnId,
                itemId: itemId,
                kind: .commandExecution,
                text: statusText,
                isStreaming: isStreaming
            )
            return
        }

        if let turnId = context.turnId, !turnId.isEmpty {
            upsertStreamingSystemTurnMessage(
                threadId: context.threadId,
                turnId: turnId,
                kind: .commandExecution,
                text: statusText,
                isStreaming: isStreaming
            )
            return
        }

        appendSystemMessage(
            threadId: context.threadId,
            text: statusText,
            turnId: context.turnId,
            kind: .commandExecution,
            isStreaming: isStreaming
        )
    }

    // Consumes turn-level aggregated diffs only after a real file-change item exists;
    // repo-wide dirty snapshots must not create turn-local change UI or undo state.
    func handleTurnDiffUpdated(_ paramsObject: IncomingParamsObject?) {
        guard let paramsObject else { return }

        let eventObject = envelopeEventObject(from: paramsObject)
        let nestedEventObject = paramsObject["event"]?.objectValue
        let diffCandidate = firstStringValue(in: paramsObject, keys: ["diff", "unified_diff"])
            ?? firstStringValue(in: eventObject, keys: ["diff", "unified_diff"])
            ?? firstStringValue(in: nestedEventObject, keys: ["diff", "unified_diff"])
        guard let diffText = normalizedUnifiedPatchPayload(diffCandidate ?? "") else { return }

        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return
        }
        if let turnId {
            threadIdByTurnID[turnId] = threadId
            if shouldRecordTurnDiffChangeSet(threadId: threadId, turnId: turnId, diff: diffText) {
                recordTurnDiffChangeSet(threadId: threadId, turnId: turnId, diff: diffText)
            }
        }
    }

    private func shouldRecordTurnDiffChangeSet(threadId: String, turnId: String, diff: String) -> Bool {
        let diffPaths = normalizedPatchPaths(from: diff)
        guard !diffPaths.isEmpty else {
            return false
        }

        let fileChangePaths = normalizedFileChangeEvidencePaths(threadId: threadId, turnId: turnId)
        guard !fileChangePaths.isEmpty else {
            return false
        }

        return diffPaths.isSubset(of: fileChangePaths)
    }

    private func normalizedPatchPaths(from diff: String) -> Set<String> {
        Set(AIUnifiedPatchParser.analyze(diff).fileChanges.compactMap {
            normalizedTurnDiffPath($0.path)
        })
    }

    private func normalizedFileChangeEvidencePaths(threadId: String, turnId: String) -> Set<String> {
        let fileChangeMessages = messagesByThread[threadId] ?? []
        return fileChangeMessages.reduce(into: Set<String>()) { paths, message in
            guard message.role == .system,
                  message.kind == .fileChange,
                  message.turnId == turnId else {
                return
            }

            for line in message.text.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmedLine.lowercased().hasPrefix("path:") else { continue }
                let rawPath = String(trimmedLine.dropFirst("Path:".count))
                if let normalizedPath = normalizedTurnDiffPath(rawPath) {
                    paths.insert(normalizedPath)
                }
            }
        }
    }

    private func normalizedTurnDiffPath(_ rawPath: String) -> String? {
        var normalized = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized != "/dev/null" else {
            return nil
        }

        if normalized.hasPrefix("a/") || normalized.hasPrefix("b/") {
            normalized = String(normalized.dropFirst(2))
        }
        if normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }

        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized.lowercased()
    }

}
