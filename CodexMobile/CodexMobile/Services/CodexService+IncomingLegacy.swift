// FILE: CodexService+IncomingLegacy.swift
// Purpose: Handles legacy Codex event envelopes, patch/command fallbacks, and structured item lifecycle.
// Layer: Service
// Exports: CodexService legacy and structured item handlers
// Depends on: RPCMessage

import Foundation

extension CodexService {
    // Supports legacy codex/event envelopes where `msg.type == "turn_diff"` and payload uses unified_diff.
    func handleLegacyCodexEnvelopeEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        guard let paramsObject,
              let msgObject = paramsObject["msg"]?.objectValue else {
            return false
        }

        let eventType = msgObject["type"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let eventType else { return false }

        if eventType == "turn_diff" {
            var normalizedParams = paramsObject
            if normalizedParams["event"] == nil {
                normalizedParams["event"] = .object(msgObject)
            }

            if normalizedParams["diff"] == nil, let unified = msgObject["unified_diff"]?.stringValue {
                normalizedParams["diff"] = .string(unified)
            }

            if normalizedParams["turnId"] == nil {
                if let turnId = firstStringValue(in: msgObject, keys: ["turnId", "turn_id", "id"]) {
                    normalizedParams["turnId"] = .string(turnId)
                }
            }

            if normalizedParams["threadId"] == nil {
                if let threadId = firstStringValue(
                    in: msgObject,
                    keys: ["threadId", "thread_id", "conversationId", "conversation_id"]
                ) {
                    normalizedParams["threadId"] = .string(threadId)
                }
            }

            handleTurnDiffUpdated(normalizedParams)
            return true
        }

        if eventType == "patch_apply_begin" || eventType == "patch_apply_end" {
            return handleLegacyPatchApplyPayload(
                eventType: eventType,
                payload: msgObject,
                paramsObject: paramsObject
            )
        }

        return handleLegacyCodexEventType(
            eventType: eventType,
            payload: msgObject,
            paramsObject: paramsObject
        )
    }

    func handleLegacyCodexNamedEvent(
        method: String,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        guard method.hasPrefix("codex/event/"),
              let paramsObject else {
            return false
        }

        let eventType = method
            .replacingOccurrences(of: "codex/event/", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !eventType.isEmpty else {
            return false
        }

        let payload = paramsObject["msg"]?.objectValue
            ?? paramsObject["event"]?.objectValue
            ?? paramsObject

        if eventType == "turn_diff" {
            var normalizedParams = paramsObject
            if normalizedParams["event"] == nil {
                normalizedParams["event"] = .object(payload)
            }
            if normalizedParams["diff"] == nil,
               let unified = firstStringValue(in: payload, keys: ["unified_diff", "diff"]) {
                normalizedParams["diff"] = .string(unified)
            }
            handleTurnDiffUpdated(normalizedParams)
            return true
        }

        if eventType == "patch_apply_begin" || eventType == "patch_apply_end" {
            return handleLegacyPatchApplyPayload(
                eventType: eventType,
                payload: payload,
                paramsObject: paramsObject
            )
        }

        return handleLegacyCodexEventType(
            eventType: eventType,
            payload: payload,
            paramsObject: paramsObject
        )
    }

    func handleLegacyCodexEventType(
        eventType: String,
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        switch eventType {
        case "exec_command_begin", "exec_command_output_delta", "exec_command_end":
            return handleLegacyCommandExecutionEvent(
                eventType: eventType,
                payload: payload,
                paramsObject: paramsObject
            )
        case "token_count":
            return handleLegacyTokenCountEvent(
                payload: payload,
                paramsObject: paramsObject
            )
        case "background_event", "read", "search", "list_files":
            return handleEssentialActivityEvent(
                eventType: eventType,
                payload: payload,
                paramsObject: paramsObject
            )
        case "image_generation_end":
            return handleImageGenerationEndEvent(
                payload: payload,
                paramsObject: paramsObject
            )
        default:
            return false
        }
    }

    private func handleImageGenerationEndEvent(
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        let imagePath = firstNonEmptyString([
            firstStringValue(in: payload, keys: ["saved_path", "savedPath", "path", "file_path"]),
            firstStringValue(in: paramsObject, keys: ["saved_path", "savedPath", "path", "file_path"])
        ])
        guard let imagePath, Self.isGeneratedImagePath(imagePath) else {
            debugRuntimeLog("generated image event dropped reason=missing-path event=image_generation_end")
            return false
        }

        var normalizedParams = paramsObject ?? [:]
        if normalizedParams["event"] == nil {
            normalizedParams["event"] = .object(payload)
        }

        let turnId = extractTurnID(from: normalizedParams)
        guard let threadId = resolveThreadID(from: normalizedParams, turnIdHint: turnId) else {
            debugRuntimeLog("generated image event dropped reason=missing-thread event=image_generation_end path=\(imagePath.pathDisplayName)")
            return false
        }

        let itemId = firstNonEmptyString([
            firstStringValue(in: payload, keys: ["call_id", "callId", "id"]),
            firstStringValue(in: paramsObject, keys: ["itemId", "item_id", "call_id", "callId"])
        ])
        appendGeneratedImageReference(
            threadId: threadId,
            turnId: turnId,
            itemId: itemId,
            imagePath: imagePath,
            isInspection: payload["imageView"]?.boolValue == true || paramsObject?["imageView"]?.boolValue == true
        )
        debugRuntimeLog("generated image event appended thread=\(threadId) turn=\(turnId ?? "") item=\(itemId ?? "") path=\(imagePath.pathDisplayName)")
        return true
    }

    // Accepts legacy Codex token_count events, even when the runtime omits thread ids.
    private func handleLegacyTokenCountEvent(
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        var normalizedParams = paramsObject ?? [:]
        if normalizedParams["event"] == nil {
            normalizedParams["event"] = .object(payload)
        }

        if normalizedParams["threadId"] == nil,
           let threadId = firstStringValue(
            in: payload,
            keys: ["threadId", "thread_id", "conversationId", "conversation_id"]
           ) {
            normalizedParams["threadId"] = .string(threadId)
        }

        if normalizedParams["turnId"] == nil,
           let turnId = firstStringValue(in: payload, keys: ["turnId", "turn_id", "id"]) {
            normalizedParams["turnId"] = .string(turnId)
        }

        let usageObject = payload["info"]?.objectValue
            ?? payload["usage"]?.objectValue
            ?? payload
        let usage = extractContextWindowUsageFromTokenCountPayload(payload)
            ?? extractContextWindowUsage(from: usageObject)
        guard let usage else {
            return false
        }

        let turnId = extractTurnID(from: normalizedParams)
        guard let threadId = resolveContextUsageThreadID(
            from: normalizedParams,
            turnIdHint: turnId
        ) else {
            return false
        }

        if let turnId {
            threadIdByTurnID[turnId] = threadId
        }
        contextWindowUsageByThread[threadId] = usage
        return true
    }

    func handleLegacyPatchApplyMethod(
        method: String,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        guard let paramsObject else { return false }
        let eventType: String
        if method.hasSuffix("patch_apply_begin") {
            eventType = "patch_apply_begin"
        } else if method.hasSuffix("patch_apply_end") {
            eventType = "patch_apply_end"
        } else {
            return false
        }

        let payload = paramsObject["event"]?.objectValue
            ?? paramsObject["msg"]?.objectValue
            ?? paramsObject
        return handleLegacyPatchApplyPayload(
            eventType: eventType,
            payload: payload,
            paramsObject: paramsObject
        )
    }

    private func handleLegacyPatchApplyPayload(
        eventType: String,
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        guard eventType == "patch_apply_begin" || eventType == "patch_apply_end" else {
            return false
        }

        var normalizedParams = paramsObject ?? [:]
        if normalizedParams["event"] == nil {
            normalizedParams["event"] = .object(payload)
        }

        if normalizedParams["itemId"] == nil,
           let itemId = firstStringValue(in: payload, keys: ["call_id", "callId"]) {
            normalizedParams["itemId"] = .string(itemId)
        }

        if normalizedParams["threadId"] == nil,
           let threadId = firstStringValue(
            in: payload,
            keys: ["threadId", "thread_id", "conversationId", "conversation_id"]
           ) {
            normalizedParams["threadId"] = .string(threadId)
        }

        if normalizedParams["turnId"] == nil,
           let turnId = firstStringValue(in: payload, keys: ["turnId", "turn_id", "id"]) {
            normalizedParams["turnId"] = .string(turnId)
        }

        let isCompleted = (eventType == "patch_apply_end")
        let status: String = {
            if let status = payload["status"]?.stringValue,
               !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return status
            }
            if isCompleted {
                let success = payload["success"]?.boolValue ?? true
                return success ? "completed" : "failed"
            }
            return "inProgress"
        }()

        var syntheticItem: IncomingParamsObject = [
            "type": .string("fileChange"),
            "status": .string(status),
        ]
        if let changes = payload["changes"] {
            syntheticItem["changes"] = changes
        }

        _ = handleStructuredItemLifecycle(
            itemObject: syntheticItem,
            paramsObject: normalizedParams,
            itemType: "filechange",
            isCompleted: isCompleted
        )
        return true
    }

    private func handleLegacyCommandExecutionEvent(
        eventType: String,
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        guard eventType == "exec_command_begin"
            || eventType == "exec_command_output_delta"
            || eventType == "exec_command_end" else {
            return false
        }

        var normalizedParams = paramsObject ?? [:]
        if normalizedParams["event"] == nil {
            normalizedParams["event"] = .object(payload)
        }

        if normalizedParams["itemId"] == nil,
           let itemId = firstStringValue(in: payload, keys: ["call_id", "callId"]) {
            normalizedParams["itemId"] = .string(itemId)
        }

        if normalizedParams["turnId"] == nil,
           let turnId = firstNonEmptyString([
            firstStringValue(in: payload, keys: ["turn_id", "turnId"]),
            firstStringValue(in: paramsObject, keys: ["id"]),
           ]) {
            normalizedParams["turnId"] = .string(turnId)
        }

        if normalizedParams["threadId"] == nil,
           let threadId = firstNonEmptyString([
            firstStringValue(in: payload, keys: ["threadId", "thread_id", "conversationId"]),
            firstStringValue(in: paramsObject, keys: ["conversationId"]),
           ]) {
            normalizedParams["threadId"] = .string(threadId)
        }

        let turnId = extractTurnID(from: normalizedParams)
        guard let threadId = resolveThreadID(from: normalizedParams, turnIdHint: turnId) else {
            return false
        }
        if let turnId {
            threadIdByTurnID[turnId] = threadId
        }

        let state = decodeCommandRunViewState(
            payloadObject: payload,
            paramsObject: normalizedParams,
            eventType: eventType
        )
        let itemId = state.itemId
            ?? extractItemID(from: normalizedParams, eventObject: payload)
            ?? firstStringValue(in: payload, keys: ["call_id", "callId"])

        if eventType == "exec_command_output_delta" {
            if let itemId, !itemId.isEmpty {
                // Ensure details entry exists so output is captured.
                if commandExecutionDetailsByItemID[itemId] == nil {
                    upsertCommandExecutionDetails(from: state, threadId: threadId, isCompleted: false)
                }
                appendCommandExecutionOutputToDetails(itemId: itemId, paramsObject: normalizedParams, eventObject: payload)

                let hasExistingRunRow = messagesByThread[threadId]?.contains(where: { message in
                    message.role == .system
                        && message.kind == .commandExecution
                        && message.itemId == itemId
                }) ?? false
                if !hasExistingRunRow {
                    upsertStreamingSystemItemMessage(
                        threadId: threadId,
                        turnId: turnId,
                        itemId: itemId,
                        kind: .commandExecution,
                        text: commandExecutionStatusText(for: state),
                        isStreaming: true
                    )
                }
            }
            return true
        }

        let isCompleted = (eventType == "exec_command_end")
        upsertCommandExecutionDetails(from: state, threadId: threadId, isCompleted: isCompleted)
        let statusText = commandExecutionStatusText(for: state)
        if let itemId, !itemId.isEmpty {
            if isCompleted {
                completeStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .commandExecution,
                    text: statusText
                )
            } else {
                upsertStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .commandExecution,
                    text: statusText,
                    isStreaming: true
                )
            }
        } else if let turnId, !turnId.isEmpty {
            if isCompleted {
                completeStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: .commandExecution,
                    text: statusText
                )
            } else {
                upsertStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: .commandExecution,
                    text: statusText,
                    isStreaming: true
                )
            }
        } else {
            appendSystemMessage(
                threadId: threadId,
                text: statusText,
                turnId: turnId,
                itemId: itemId,
                kind: .commandExecution,
                isStreaming: !isCompleted
            )
        }

        if isCompleted {
            maybeAppendPushResetMarker(from: state, threadId: threadId)
        }

        return true
    }

    private func handleEssentialActivityEvent(
        eventType: String,
        payload: IncomingParamsObject,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        guard let line = essentialActivityLine(for: eventType, payload: payload) else {
            return false
        }

        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return false
        }

        if eventType == "background_event",
           let itemId = firstNonEmptyString([
               firstStringValue(in: payload, keys: ["itemId", "item_id", "call_id", "callId"]),
               firstStringValue(in: paramsObject, keys: ["itemId", "item_id", "call_id", "callId"]),
           ]),
           let rawStatus = firstNonEmptyString([
               firstStringValue(in: payload, keys: ["status"]),
               firstStringValue(in: paramsObject, keys: ["status"]),
           ]) {
            let isCompleted = normalizedToolActivityStatus(
                rawStatus,
                isCompleted: false
            ) != "Running"

            if isCompleted {
                completeStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .toolActivity,
                    text: line
                )
            } else {
                upsertStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .toolActivity,
                    text: line,
                    isStreaming: true
                )
            }
            return true
        }

        appendEssentialActivityLine(threadId: threadId, turnId: turnId, line: line)
        return true
    }

    private func essentialActivityLine(
        for eventType: String,
        payload: IncomingParamsObject
    ) -> String? {
        switch eventType {
        case "background_event":
            let rawMessage = firstNonEmptyString([
                payload["message"]?.stringValue,
                payload["text"]?.stringValue,
                payload["body"]?.stringValue,
                firstString(forKey: "message", in: .object(payload)),
                firstString(forKey: "text", in: .object(payload)),
                firstString(forKey: "body", in: .object(payload)),
            ])
            guard let message = rawMessage?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !message.isEmpty else {
                return nil
            }
            if message.count > 140 {
                return nil
            }
            return message

        case "read":
            if let path = firstNonEmptyString([
                firstString(forKey: "path", in: .object(payload)),
                firstString(forKey: "file_path", in: .object(payload)),
                firstString(forKey: "file", in: .object(payload)),
            ]) {
                return "Read \(path)"
            }
            return "Read file"

        case "search":
            if let query = firstNonEmptyString([
                firstString(forKey: "query", in: .object(payload)),
                firstString(forKey: "pattern", in: .object(payload)),
                firstString(forKey: "regex", in: .object(payload)),
            ]) {
                return "Search \(query)"
            }
            return "Search files"

        case "list_files":
            if let path = firstNonEmptyString([
                firstString(forKey: "path", in: .object(payload)),
                firstString(forKey: "cwd", in: .object(payload)),
            ]) {
                return "List files \(path)"
            }
            return "List files"

        default:
            return nil
        }
    }

    private func appendEssentialActivityLine(threadId: String, turnId: String?, line: String) {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLine.isEmpty else {
            return
        }

        let dedupeKey = "\(threadId)|\(turnId ?? "no-turn")"
        let now = Date()
        if let previous = recentActivityLineByThread[dedupeKey],
           previous.line.caseInsensitiveCompare(trimmedLine) == .orderedSame,
           now.timeIntervalSince(previous.timestamp) <= 4 {
            return
        }
        recentActivityLineByThread[dedupeKey] = CodexRecentActivityLine(line: trimmedLine, timestamp: now)
        appendToolActivityLine(threadId: threadId, turnId: turnId, line: trimmedLine)
    }

    func extractToolCallActivityLines(from delta: String) -> [String] {
        let lines = delta
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return [] }

        let acceptedPrefixes = [
            "running ",
            "read ",
            "search ",
            "searched ",
            "exploring ",
            "list ",
            "listing ",
            "open ",
            "opened ",
            "find ",
            "finding ",
            "edit ",
            "edited ",
            "write ",
            "wrote ",
            "apply ",
            "applied ",
        ]

        var seen: Set<String> = []
        var result: [String] = []
        for line in lines {
            if line.count > 140 { continue }
            if line.contains("```") { continue }
            if line.hasPrefix("{") || line.hasPrefix("[") { continue }
            if looksLikePatchText(line) { continue }

            let normalized = line.lowercased()
            guard acceptedPrefixes.contains(where: { normalized.hasPrefix($0) }) else {
                continue
            }

            if seen.insert(normalized).inserted {
                result.append(line)
            }
        }

        return result
    }

    // Handles non-standard file-change started/completed envelopes without dropping UI updates.
    func handleFileChangeLifecycleFallback(
        _ paramsObject: IncomingParamsObject?,
        isCompleted: Bool
    ) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)

        if let itemObject = extractIncomingItemObject(from: paramsObject, eventObject: eventObject) {
            _ = handleStructuredItemLifecycle(
                itemObject: itemObject,
                paramsObject: paramsObject,
                itemType: "filechange",
                isCompleted: isCompleted
            )
            return
        }

        let payloadObject = eventObject ?? paramsObject
        let body = decodeFileChangeItemBody(payloadObject)
        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return
        }

        if let turnId {
            threadIdByTurnID[turnId] = threadId
        }

        let itemId = extractItemID(from: paramsObject, eventObject: eventObject)
        if let itemId, !itemId.isEmpty {
            if isCompleted {
                completeStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .fileChange,
                    text: body
                )
            } else {
                upsertStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: .fileChange,
                    text: body,
                    isStreaming: true
                )
            }
            return
        }

        if let turnId, !turnId.isEmpty {
            if isCompleted {
                completeStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: .fileChange,
                    text: body
                )
            } else {
                upsertStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: .fileChange,
                    text: body,
                    isStreaming: true
                )
            }
            return
        }

        appendSystemMessage(
            threadId: threadId,
            text: body,
            turnId: turnId,
            kind: .fileChange,
            isStreaming: !isCompleted
        )
    }

    func handleToolCallLifecycleFallback(
        _ paramsObject: IncomingParamsObject?,
        isCompleted: Bool
    ) {
        guard let paramsObject else { return }
        let eventObject = envelopeEventObject(from: paramsObject)

        if let itemObject = extractIncomingItemObject(from: paramsObject, eventObject: eventObject) {
            _ = handleStructuredItemLifecycle(
                itemObject: itemObject,
                paramsObject: paramsObject,
                itemType: "toolcall",
                isCompleted: isCompleted
            )
            return
        }

        let payloadObject = eventObject ?? paramsObject
        _ = handleStructuredItemLifecycle(
            itemObject: payloadObject,
            paramsObject: paramsObject,
            itemType: "toolcall",
            isCompleted: isCompleted
        )
    }

    func handleStructuredItemLifecycle(
        itemObject: IncomingParamsObject,
        paramsObject: IncomingParamsObject?,
        itemType: String,
        isCompleted: Bool
    ) -> Bool {
        guard itemType == "reasoning"
            || itemType == "filechange"
            || isGenericToolCallItemType(itemType)
            || itemType == "commandexecution"
            || itemType == "collabagenttoolcall"
            || itemType == "collabtoolcall"
            || itemType.hasPrefix("collabagentspawn")
            || itemType.hasPrefix("collabwaiting")
            || itemType.hasPrefix("collabclose")
            || itemType.hasPrefix("collabresume")
            || itemType.hasPrefix("collabagentinteraction")
            || itemType == "diff"
            || itemType == "plan"
            || itemType == "todolist"
            || itemType == "enteredreviewmode"
            || itemType == "contextcompaction" else {
            return false
        }

        let turnId = extractTurnID(from: paramsObject)
        guard let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) else {
            return true
        }
        if let turnId {
            threadIdByTurnID[turnId] = threadId
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let itemId = extractItemID(from: paramsObject, eventObject: eventObject, itemObject: itemObject)

        let kind: CodexMessageKind
        let body: String
        var planState: CodexPlanState? = nil
        var isProgressPlanItem = false
        switch itemType {
        case "reasoning":
            kind = .thinking
            let summaries = decodeStringParts(itemObject["summary"])
            body = decodeReasoningItemBody(itemObject, summaries: summaries)
            if isCompleted, let summary = summaries.last {
                recordDisplayIslandReasoning(
                    threadId: threadId,
                    turnId: turnId ?? activeTurnIdByThread[threadId],
                    itemId: itemId,
                    partIndex: nil,
                    text: summary,
                    isSnapshot: true
                )
            }
        case "filechange":
            kind = .fileChange
            body = decodeFileChangeItemBody(itemObject)
        case let toolType where isGenericToolCallItemType(toolType):
            if let resolvedBody = decodeToolCallFileChangeBody(itemObject, isCompleted: isCompleted) {
                kind = .fileChange
                body = resolvedBody
            } else if let resolvedBody = decodeToolCallActivityBody(itemObject, isCompleted: isCompleted) {
                kind = .toolActivity
                body = resolvedBody
            } else {
                return false
            }
        case "commandexecution":
            kind = .commandExecution
            body = decodeCommandExecutionStatusText(itemObject, isCompleted: isCompleted)
        case let collabType where collabType == "collabagenttoolcall"
            || collabType == "collabtoolcall"
            || collabType.hasPrefix("collabagentspawn")
            || collabType.hasPrefix("collabwaiting")
            || collabType.hasPrefix("collabclose")
            || collabType.hasPrefix("collabresume")
            || collabType.hasPrefix("collabagentinteraction"):
            guard let subagentAction = decodeSubagentActionItem(from: itemObject) else {
                return false
            }
            upsertSubagentActionMessage(
                threadId: threadId,
                turnId: turnId,
                itemId: itemId,
                action: subagentAction,
                isStreaming: !isCompleted
            )
            return true
        case "diff":
            guard let resolvedBody = decodeDiffItemBody(itemObject, isCompleted: isCompleted) else {
                return false
            }
            kind = .fileChange
            body = resolvedBody
        case "plan", "todolist":
            kind = .plan
            body = decodePlanItemBody(itemObject)
            planState = decodePlanState(from: itemObject)
            isProgressPlanItem = CodexPlanItemPresentationPolicy.isProgressItem(itemObject)
        case "enteredreviewmode":
            kind = .commandExecution
            let reviewLabel = firstNonEmptyString([
                itemObject["review"]?.stringValue,
                firstString(forKey: "review", in: .object(itemObject)),
            ]) ?? "changes"
            body = "Reviewing \(reviewLabel)..."
        case "contextcompaction":
            if isCompleted { refreshUsageAfterCompaction(threadId: threadId) }
            kind = .commandExecution
            body = isCompleted ? "Context compacted" : "Compacting context…"
        default:
            kind = .fileChange
            body = ""
        }

        if isCompleted,
           kind == .fileChange,
           let turnId,
           let patch = extractChangeSetUnifiedPatch(from: itemObject, itemType: itemType) {
            recordFallbackFileChangePatch(threadId: threadId, turnId: turnId, patch: patch)
        }

        if kind == .plan {
            guard CodexPlanUpdateVisibilityPolicy.shouldApply(
                text: body,
                planState: planState
            ) else {
                if isCompleted, !isProgressPlanItem {
                    finalizeExistingPlanMessage(
                        threadId: threadId,
                        turnId: turnId,
                        itemId: itemId
                    )
                }
                return true
            }
            upsertPlanMessage(
                threadId: threadId,
                turnId: turnId,
                itemId: itemId,
                text: body,
                explanation: planState?.explanation,
                steps: planState?.steps,
                isStreaming: !isCompleted,
                planPresentation: isProgressPlanItem
                    ? .progress
                    : (isCompleted ? .resultCompletedItem : .resultStreaming)
            )
            return true
        }

        if let itemId, !itemId.isEmpty {
            if isCompleted {
                completeStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: kind,
                    text: body
                )
            } else {
                upsertStreamingSystemItemMessage(
                    threadId: threadId,
                    turnId: turnId,
                    itemId: itemId,
                    kind: kind,
                    text: body,
                    isStreaming: true
                )
            }
            return true
        }

        if let turnId, !turnId.isEmpty {
            if isCompleted {
                completeStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: kind,
                    text: body
                )
            } else {
                upsertStreamingSystemTurnMessage(
                    threadId: threadId,
                    turnId: turnId,
                    kind: kind,
                    text: body,
                    isStreaming: true
                )
            }
            return true
        }

        appendSystemMessage(
            threadId: threadId,
            text: body,
            turnId: turnId,
            kind: kind,
            isStreaming: !isCompleted
        )
        return true
    }

    func extractIncomingItemObject(
        from paramsObject: IncomingParamsObject,
        eventObject: IncomingParamsObject?
    ) -> IncomingParamsObject? {
        if let item = paramsObject["item"]?.objectValue {
            return item
        }
        if let item = eventObject?["item"]?.objectValue {
            return item
        }
        if let item = paramsObject["event"]?.objectValue?["item"]?.objectValue {
            return item
        }

        if isLikelyIncomingItemPayload(paramsObject) {
            return paramsObject
        }
        if let eventObject, isLikelyIncomingItemPayload(eventObject) {
            return eventObject
        }
        if let nestedEventObject = paramsObject["event"]?.objectValue,
           isLikelyIncomingItemPayload(nestedEventObject) {
            return nestedEventObject
        }

        return nil
    }

    // Summarizes non-file-changing tool items into a stable system row instead of leaking them into thinking.
    private func decodeToolCallActivityBody(
        _ itemObject: IncomingParamsObject,
        isCompleted: Bool
    ) -> String? {
        let output = extractToolCallOutputText(from: itemObject)
        if let output {
            let activityLines = extractToolCallActivityLines(from: output)
            if !activityLines.isEmpty {
                return activityLines.joined(separator: "\n")
            }
        }

        let descriptor = toolCallDescriptor(from: itemObject)
        let summary = toolActivitySummaryLine(
            descriptor: descriptor,
            rawStatus: firstNonEmptyString([
                itemObject["status"]?.stringValue,
                firstString(forKey: "status", in: .object(itemObject)),
            ]),
            isCompleted: isCompleted
        )
        return summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : summary
    }

    private func isLikelyIncomingItemPayload(_ object: IncomingParamsObject) -> Bool {
        guard let type = object["type"]?.stringValue,
              !normalizedItemType(type).isEmpty else {
            return false
        }
        let itemType = normalizedItemType(type)

        if object["content"] != nil || object["status"] != nil || object["output"] != nil {
            return true
        }
        if object["changes"] != nil || object["files"] != nil || object["diff"] != nil || object["patch"] != nil {
            return true
        }
        if object["result"] != nil || object["payload"] != nil || object["data"] != nil {
            return true
        }
        let hasGeneratedImageIdentityOrPath = object["path"] != nil
            || object["saved_path"] != nil
            || object["savedPath"] != nil
            || object["file_path"] != nil
            || object["id"] != nil
            || object["call_id"] != nil
            || object["callId"] != nil
        if isCompletedGeneratedImageItemType(itemType), hasGeneratedImageIdentityOrPath {
            return true
        }

        return false
    }

    func debugNotificationSummary(method: String, paramsObject: IncomingParamsObject?) -> String {
        let eventObject = paramsObject.flatMap { envelopeEventObject(from: $0) }
        let itemObject = paramsObject.flatMap { extractIncomingItemObject(from: $0, eventObject: eventObject) }
        let itemType = normalizedItemType(itemObject?["type"]?.stringValue ?? "")
        let itemId = extractItemID(from: paramsObject, eventObject: eventObject, itemObject: itemObject) ?? ""
        let nestedItemId = paramsObject?["item"]?.objectValue?["id"]?.stringValue ?? ""
        let eventType = eventObject?["type"]?.stringValue ?? ""
        let pathValue = firstNonEmptyString([
            firstStringValue(in: itemObject, keys: ["saved_path", "savedPath", "path", "file_path"]),
            firstStringValue(in: eventObject, keys: ["saved_path", "savedPath", "path", "file_path"]),
            firstStringValue(in: paramsObject, keys: ["saved_path", "savedPath", "path", "file_path"])
        ])
        let pathName = pathValue.map { $0.pathDisplayName } ?? ""
        let resultLength = [
            itemObject?["result"]?.stringValue?.count,
            eventObject?["result"]?.stringValue?.count,
            paramsObject?["result"]?.stringValue?.count,
        ]
        .compactMap { $0 }
        .first ?? 0
        return "rpc notification \(method) thread=\(paramsObject?["threadId"]?.stringValue ?? "") turn=\(paramsObject?["turnId"]?.stringValue ?? "") item=\(itemId) nestedItem=\(nestedItemId) type=\(itemType) event=\(eventType) path=\(pathName) resultLen=\(resultLength)"
    }

    func debugNotificationItemType(paramsObject: IncomingParamsObject?) -> String {
        let eventObject = paramsObject.flatMap { envelopeEventObject(from: $0) }
        let itemObject = paramsObject.flatMap { extractIncomingItemObject(from: $0, eventObject: eventObject) }
        let itemType = normalizedItemType(itemObject?["type"]?.stringValue ?? "")
        return itemType.isEmpty ? "unknown" : itemType
    }

    func extractItemID(
        from paramsObject: IncomingParamsObject?,
        eventObject: IncomingParamsObject?,
        itemObject: IncomingParamsObject? = nil
    ) -> String? {
        if let itemId = itemObject?["id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = itemObject?["call_id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = itemObject?["callId"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["itemId"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["item_id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["call_id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["callId"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = paramsObject?["item"]?.objectValue?["id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = eventObject?["itemId"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = eventObject?["item_id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = eventObject?["call_id"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = eventObject?["callId"]?.stringValue, !itemId.isEmpty { return itemId }
        if let itemId = eventObject?["item"]?.objectValue?["id"]?.stringValue, !itemId.isEmpty { return itemId }
        return nil
    }

    func extractTextDelta(from paramsObject: IncomingParamsObject) -> String {
        let eventObject = envelopeEventObject(from: paramsObject)

        if let delta = paramsObject["delta"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["textDelta"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["text_delta"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["text"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["summary"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["part"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = eventObject?["delta"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = eventObject?["text"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = eventObject?["summary"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = eventObject?["part"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["event"]?.objectValue?["delta"]?.stringValue, !delta.isEmpty {
            return delta
        }
        if let delta = paramsObject["event"]?.objectValue?["text"]?.stringValue, !delta.isEmpty {
            return delta
        }

        return ""
    }

    private func decodeReasoningItemBody(_ itemObject: IncomingParamsObject, summaries: [String]) -> String {
        let summary = summaries.joined(separator: "\n")
        let content = decodeStringParts(itemObject["content"]).joined(separator: "\n\n")

        var sections: [String] = []
        if !summary.isEmpty {
            sections.append(summary)
        }
        if !content.isEmpty {
            sections.append(content)
        }

        if sections.isEmpty {
            return ""
        }

        return sections.joined(separator: "\n\n")
    }

    private func decodePlanItemBody(_ itemObject: IncomingParamsObject) -> String {
        let decodedText = decodeItemText(from: itemObject)
        if !decodedText.isEmpty {
            return decodedText
        }

        let summary = decodeStringParts(itemObject["summary"]).joined(separator: "\n")
        if !summary.isEmpty {
            return summary
        }

        // The lifecycle coordinator decides whether an empty item should be
        // ignored or used to finalize an existing streamed plan row.
        return ""
    }

    private func decodeFileChangeItemBody(_ itemObject: IncomingParamsObject) -> String {
        let status = itemObject["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedStatus = (status?.isEmpty == false) ? status! : "inProgress"
        var sections: [String] = ["Status: \(normalizedStatus)"]

        let changes = decodeFileChangeEntries(from: itemObject["changes"])
        let renderedChanges = changes.map { entry -> String in
            var chunk = "Path: \(entry.path)\nKind: \(entry.kind)"
            if let totals = entry.inlineTotals {
                chunk += "\nTotals: +\(totals.additions) -\(totals.deletions)"
            }
            if !entry.diff.isEmpty {
                chunk += "\n\n```diff\n\(entry.diff)\n```"
            }
            return chunk
        }

        if !renderedChanges.isEmpty {
            sections.append(renderedChanges.joined(separator: "\n\n---\n\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    // Extracts a single canonical patch for revert tracking; turn/diff remains the authoritative source.
    private func extractChangeSetUnifiedPatch(
        from itemObject: IncomingParamsObject,
        itemType: String
    ) -> String? {
        switch itemType {
        case "diff":
            if let diff = extractToolCallUnifiedDiff(from: itemObject), looksLikePatchText(diff) {
                return normalizedUnifiedPatchPayload(diff)
            }
        case let toolType where isGenericToolCallItemType(toolType):
            if let diff = extractToolCallUnifiedDiff(from: itemObject), looksLikePatchText(diff) {
                return normalizedUnifiedPatchPayload(diff)
            }
            fallthrough
        case "filechange":
            let changes = decodeFileChangeEntries(from: itemObject["changes"])
            if !changes.isEmpty {
                let joinedDiff = changes
                    .map(\.diff)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n")
                if let normalizedPatch = normalizedUnifiedPatchPayload(joinedDiff) {
                    return normalizedPatch
                }
            }
            let diff = decodeChangeDiff(from: itemObject)
            if let normalizedPatch = normalizedUnifiedPatchPayload(diff) {
                return normalizedPatch
            }
        default:
            break
        }

        return nil
    }

    private func decodeToolCallFileChangeBody(
        _ itemObject: IncomingParamsObject,
        isCompleted: Bool
    ) -> String? {
        guard isLikelyFileChangeToolCall(itemObject: itemObject, fallbackText: extractToolCallOutputText(from: itemObject)) else {
            return nil
        }

        let status = normalizedFileChangeStatus(from: itemObject, isCompleted: isCompleted)
        var synthetic = itemObject
        if synthetic["status"] == nil {
            synthetic["status"] = .string(status)
        }
        if synthetic["changes"] == nil, let extractedChanges = extractToolCallChanges(from: itemObject) {
            synthetic["changes"] = extractedChanges
        }

        let changes = decodeFileChangeEntries(from: synthetic["changes"])
        if !changes.isEmpty {
            return decodeFileChangeItemBody(synthetic)
        }

        if let diff = extractToolCallUnifiedDiff(from: itemObject), looksLikePatchText(diff) {
            return renderUnifiedDiffBody(diff, status: status)
        }

        if let output = extractToolCallOutputText(from: itemObject),
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Status: \(status)\n\n" + output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return nil
    }

    private func decodeDiffItemBody(
        _ itemObject: IncomingParamsObject,
        isCompleted: Bool
    ) -> String? {
        let status = normalizedFileChangeStatus(from: itemObject, isCompleted: isCompleted)
        if let diff = extractToolCallUnifiedDiff(from: itemObject), looksLikePatchText(diff) {
            return renderUnifiedDiffBody(diff, status: status)
        }

        if let output = extractToolCallOutputText(from: itemObject),
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Status: \(status)\n\n" + output.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return nil
    }

    func decodeCommandExecutionStatusText(
        _ itemObject: IncomingParamsObject,
        threadId: String? = nil,
        isCompleted: Bool
    ) -> String {
        let state = decodeCommandRunViewState(
            payloadObject: itemObject,
            paramsObject: nil,
            eventType: isCompleted ? "exec_command_end" : "exec_command_begin"
        )
        upsertCommandExecutionDetails(from: state, threadId: threadId, isCompleted: isCompleted)
        return commandExecutionStatusText(for: state)
    }

    func commandExecutionStatusText(for state: CommandRunViewState) -> String {
        "\(state.phase.rawValue) \(state.shortCommand)"
    }

    private func upsertCommandExecutionDetails(
        from state: CommandRunViewState,
        threadId: String? = nil,
        isCompleted: Bool
    ) {
        guard let itemId = state.itemId, !itemId.isEmpty else { return }
        if let threadId {
            adoptManagedWorktreeProjectPathIfNeeded(threadId: threadId, projectPath: state.cwd)
        }
        if var existing = commandExecutionDetailsByItemID[itemId] {
            if state.fullCommand.count > existing.fullCommand.count {
                existing.fullCommand = state.fullCommand
            }
            if let cwd = state.cwd, existing.cwd == nil {
                existing.cwd = cwd
            }
            existing.exitCode = state.exitCode ?? existing.exitCode
            existing.durationMs = state.durationMs ?? existing.durationMs
            commandExecutionDetailsByItemID[itemId] = existing
        } else {
            commandExecutionDetailsByItemID[itemId] = CommandExecutionDetails(
                fullCommand: state.fullCommand,
                cwd: state.cwd,
                exitCode: state.exitCode,
                durationMs: state.durationMs,
                outputTail: ""
            )
        }
    }

    func appendCommandExecutionOutputToDetails(itemId: String?, paramsObject: IncomingParamsObject, eventObject: IncomingParamsObject?) {
        guard let itemId, !itemId.isEmpty else { return }
        guard let chunk = commandExecutionOutputChunk(paramsObject: paramsObject, eventObject: eventObject),
              !chunk.isEmpty else { return }
        guard var details = commandExecutionDetailsByItemID[itemId] else { return }
        details.appendOutput(chunk)
        commandExecutionDetailsByItemID[itemId] = details
    }

    // Mirrors toolbar push resets for successful `git push` commands executed by the agent.
    private func maybeAppendPushResetMarker(from state: CommandRunViewState, threadId: String) {
        guard state.phase == .completed else {
            return
        }

        let normalizedCommand = unwrapShellCommandIfPresent(state.fullCommand)
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard commandContainsGitPush(normalizedCommand) else {
            return
        }

        appendHiddenPushResetMarkers(
            threadId: threadId,
            workingDirectory: state.cwd,
            branch: "",
            remote: nil
        )
    }

    private func commandContainsGitPush(_ command: String) -> Bool {
        guard !command.isEmpty else {
            return false
        }

        let patterns = [
            #"(^|\s|&&|\|\||;)\s*git\s+push(\s|$)"#,
            #"(^|\s|&&|\|\||;)\s*git\s+-c\s+\S+\s+push(\s|$)"#,
            #"(^|\s|&&|\|\||;)\s*git\s+-C\s+\S+\s+push(\s|$)"#,
        ]

        return patterns.contains { pattern in
            command.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func decodeFileChangeEntries(
        from rawChanges: JSONValue?
    ) -> [(path: String, kind: String, diff: String, inlineTotals: (additions: Int, deletions: Int)?)] {
        var changeObjects: [IncomingParamsObject] = []

        if let array = rawChanges?.arrayValue {
            for value in array {
                if let object = value.objectValue {
                    changeObjects.append(object)
                }
            }
        } else if let objectMap = rawChanges?.objectValue {
            for key in objectMap.keys.sorted() {
                guard var object = objectMap[key]?.objectValue else { continue }
                if object["path"] == nil {
                    object["path"] = .string(key)
                }
                changeObjects.append(object)
            }
        }

        return changeObjects.compactMap { changeObject in
            let path = decodeChangePath(from: changeObject)
            let kind = decodeChangeKind(from: changeObject)

            var diff = decodeChangeDiff(from: changeObject)
            let totals = decodeChangeInlineTotals(from: changeObject)
            if diff.isEmpty,
               let content = changeObject["content"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !content.isEmpty {
                diff = synthesizeUnifiedDiffFromContent(content, kind: kind, path: path)
            }

            return (path: path, kind: kind, diff: diff, inlineTotals: totals)
        }
    }

    private func decodeChangePath(from changeObject: IncomingParamsObject) -> String {
        let candidates = [
            changeObject["path"]?.stringValue,
            changeObject["file"]?.stringValue,
            changeObject["file_path"]?.stringValue,
            changeObject["filePath"]?.stringValue,
            changeObject["relative_path"]?.stringValue,
            changeObject["relativePath"]?.stringValue,
            changeObject["new_path"]?.stringValue,
            changeObject["newPath"]?.stringValue,
            changeObject["to"]?.stringValue,
            changeObject["target"]?.stringValue,
            changeObject["name"]?.stringValue,
            changeObject["old_path"]?.stringValue,
            changeObject["oldPath"]?.stringValue,
            changeObject["from"]?.stringValue,
        ]

        for candidate in candidates {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        return "unknown"
    }

    private func decodeChangeKind(from changeObject: IncomingParamsObject) -> String {
        if let kindString = changeObject["kind"]?.stringValue,
           !kindString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return kindString
        }
        if let actionString = changeObject["action"]?.stringValue,
           !actionString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return actionString
        }
        if let kindType = changeObject["kind"]?.objectValue?["type"]?.stringValue,
           !kindType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return kindType
        }
        if let typeString = changeObject["type"]?.stringValue,
           !typeString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return typeString
        }
        return "update"
    }

    private func decodeChangeDiff(from changeObject: IncomingParamsObject) -> String {
        let diff = changeObject["diff"]?.stringValue
            ?? changeObject["unified_diff"]?.stringValue
            ?? changeObject["unifiedDiff"]?.stringValue
            ?? changeObject["patch"]?.stringValue
            ?? changeObject["delta"]?.stringValue
            ?? ""
        return diff.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeChangeInlineTotals(
        from changeObject: IncomingParamsObject
    ) -> (additions: Int, deletions: Int)? {
        let additions = decodeNumericField(
            from: changeObject,
            keys: [
                "additions",
                "lines_added",
                "line_additions",
                "lineAdditions",
                "added",
                "insertions",
                "inserted",
                "num_added",
            ]
        ) ?? 0
        let deletions = decodeNumericField(
            from: changeObject,
            keys: [
                "deletions",
                "lines_deleted",
                "line_deletions",
                "lineDeletions",
                "removed",
                "deleted",
                "num_deleted",
                "num_removed",
            ]
        ) ?? 0

        guard additions > 0 || deletions > 0 else { return nil }
        return (additions: additions, deletions: deletions)
    }

    private func decodeNumericField(
        from object: IncomingParamsObject,
        keys: [String]
    ) -> Int? {
        for key in keys {
            if let intValue = object[key]?.intValue {
                return intValue
            }
            if let doubleValue = object[key]?.doubleValue {
                return Int(doubleValue)
            }
            if let stringValue = object[key]?.stringValue,
               let parsed = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
        }
        return nil
    }

    private func synthesizeUnifiedDiffFromContent(
        _ content: String,
        kind: String,
        path: String
    ) -> String {
        let normalizedKind = kind.lowercased()
        let contentLines = content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        if normalizedKind.contains("add") || normalizedKind.contains("create") {
            var lines: [String] = [
                "diff --git a/\(path) b/\(path)",
                "new file mode 100644",
                "--- /dev/null",
                "+++ b/\(path)",
            ]
            lines.append(contentsOf: contentLines.map { "+\($0)" })
            return lines.joined(separator: "\n")
        }

        if normalizedKind.contains("delete") || normalizedKind.contains("remove") {
            var lines: [String] = [
                "diff --git a/\(path) b/\(path)",
                "deleted file mode 100644",
                "--- a/\(path)",
                "+++ /dev/null",
            ]
            lines.append(contentsOf: contentLines.map { "-\($0)" })
            return lines.joined(separator: "\n")
        }

        return ""
    }

    private func renderUnifiedDiffBody(_ diff: String, status: String) -> String {
        let perFileDiffs = splitUnifiedDiffByFile(diff)
        guard !perFileDiffs.isEmpty else {
            return "Status: \(status)\n\n```diff\n\(diff)\n```"
        }

        let renderedChanges = perFileDiffs.map { change in
            let normalizedPath = normalizeDiffPath(change.path)
            return "Path: \(normalizedPath)\nKind: update\n\n```diff\n\(change.diff)\n```"
        }

        return "Status: \(status)\n\n" + renderedChanges.joined(separator: "\n\n---\n\n")
    }

    private func splitUnifiedDiffByFile(_ diff: String) -> [(path: String, diff: String)] {
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return [] }

        var chunks: [(path: String, diff: String)] = []
        var currentLines: [String] = []
        var currentPath: String?

        func flushChunk() {
            guard !currentLines.isEmpty else { return }
            let fallbackPath = currentPath ?? parsePathFromDiffLines(currentLines) ?? "unknown"
            let chunkText = currentLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !chunkText.isEmpty else {
                currentLines = []
                return
            }

            chunks.append((path: fallbackPath, diff: chunkText))
            currentLines = []
        }

        for line in lines {
            if line.hasPrefix("diff --git "), !currentLines.isEmpty {
                flushChunk()
                currentPath = nil
            }

            if currentPath == nil, let parsed = parsePathFromDiffLine(line) {
                currentPath = parsed
            }
            currentLines.append(line)
        }

        flushChunk()
        return chunks
    }

    private func parsePathFromDiffLines(_ lines: [String]) -> String? {
        for line in lines {
            if let parsed = parsePathFromDiffLine(line) {
                return parsed
            }
        }
        return nil
    }

    private func parsePathFromDiffLine(_ line: String) -> String? {
        if line.hasPrefix("+++ ") {
            let rawPath = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = normalizeDiffPath(rawPath)
            return normalized.isEmpty ? nil : normalized
        }

        if line.hasPrefix("diff --git ") {
            let components = line.split(separator: " ", omittingEmptySubsequences: true)
            if components.count >= 4 {
                let normalized = normalizeDiffPath(String(components[3]))
                return normalized.isEmpty ? nil : normalized
            }
        }

        return nil
    }

    private func normalizeDiffPath(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/dev/null" else { return "unknown" }

        if trimmed.hasPrefix("a/") || trimmed.hasPrefix("b/") {
            return String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    private func decodeStringParts(_ value: JSONValue?) -> [String] {
        guard let value else { return [] }

        switch value {
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        case .array(let values):
            return values
                .compactMap { candidate -> String? in
                    if let text = candidate.stringValue {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }
                    if let object = candidate.objectValue,
                       let text = object["text"]?.stringValue {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return trimmed.isEmpty ? nil : trimmed
                    }
                    return nil
                }
        case .object(let object):
            if let text = object["text"]?.stringValue {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? [] : [trimmed]
            }
            return []
        default:
            return []
        }
    }

    private func normalizedFileChangeStatus(from itemObject: IncomingParamsObject, isCompleted: Bool) -> String {
        let nestedOutput = itemObject["output"]?.objectValue
        let nestedResult = itemObject["result"]?.objectValue
        let nestedPayload = itemObject["payload"]?.objectValue
        let nestedData = itemObject["data"]?.objectValue
        let status = firstNonEmptyString([
            itemObject["status"]?.stringValue,
            nestedOutput?["status"]?.stringValue,
            nestedResult?["status"]?.stringValue,
            nestedPayload?["status"]?.stringValue,
            nestedData?["status"]?.stringValue,
        ])
        if let status {
            return status
        }
        return isCompleted ? "completed" : "inProgress"
    }

    private func extractToolCallChanges(from itemObject: IncomingParamsObject) -> JSONValue? {
        let candidateKeys = [
            "changes",
            "file_changes",
            "fileChanges",
            "files",
            "edits",
            "modified_files",
            "modifiedFiles",
            "patches",
        ]

        if let direct = firstValue(forAnyKey: candidateKeys, in: .object(itemObject)) {
            return direct
        }
        return nil
    }

    private func extractToolCallUnifiedDiff(from itemObject: IncomingParamsObject) -> String? {
        let candidateKeys = ["diff", "unified_diff", "unifiedDiff", "patch"]
        for key in candidateKeys {
            if let value = firstString(forKey: key, in: .object(itemObject)) {
                return value
            }
        }
        return nil
    }

    private func extractToolCallOutputText(from itemObject: IncomingParamsObject) -> String? {
        if let directOutput = itemObject["output"]?.stringValue,
           !directOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return directOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let directResult = itemObject["result"]?.stringValue,
           !directResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return directResult.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let candidateKeys = ["text", "message", "summary", "stdout", "stderr", "output_text", "outputText"]
        var extracted: [String] = []
        for key in candidateKeys {
            if let value = firstString(forKey: key, in: .object(itemObject)),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                extracted.append(value.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        if extracted.isEmpty,
           let contentString = flattenNestedText(from: .object(itemObject)) {
            return contentString
        }

        if extracted.isEmpty {
            return nil
        }

        return extracted.joined(separator: "\n\n")
    }

    func isLikelyFileChangeToolCall(
        itemObject: IncomingParamsObject?,
        fallbackText: String?
    ) -> Bool {
        guard let itemObject,
              isWorkspaceFileMutationToolCall(itemObject) else {
            return false
        }

        let hasStructuredChanges = extractToolCallChanges(from: itemObject) != nil
        let hasDiffPayload = extractToolCallUnifiedDiff(from: itemObject).map(looksLikePatchText) ?? false
        let hasPatchLikeText = looksLikePatchText(fallbackText ?? "")

        return hasStructuredChanges || hasDiffPayload || hasPatchLikeText
    }

    private func toolCallDescriptor(from itemObject: IncomingParamsObject) -> String {
        toolCallIdentityDescriptor(from: itemObject)
    }

    // Bridge-tagged replayed buffer events must never revive running UI; only live
    // events and server turn-state snapshots may mark a thread as running.
    func isReplayedBridgeEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexReplayedEvent"]?.boolValue == true
    }

    // Events synthesized by the bridge from desktop rollout mirroring carry either
    // mirror flag; treat both as one signal.
    func isDesktopMirroredBridgeEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexDesktopMirror"]?.boolValue == true
            || paramsObject?["remodexRolloutLiveMirror"]?.boolValue == true
    }

    // Sidebar-only lifecycle emitted from Litter for a thread the phone has not
    // opened. It may update run badges, but must not trigger eager history sync.
    func isBackgroundDiscoveryBridgeEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexBackgroundDiscovery"]?.boolValue == true
    }

    // Rollout-mirror bootstrap replays the active desktop run as tagged catch-up
    // events, closed by an explicit bootstrap-complete marker.
    func isRolloutBootstrapBridgeEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexRolloutBootstrapReplay"]?.boolValue == true
    }

    func isRolloutBootstrapCompleteEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexRolloutBootstrapComplete"]?.boolValue == true
    }

    // Bridge-sent transient marker that closes a buffered reconnect replay burst.
    func isBufferedReplayCompleteEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexBufferedReplayComplete"]?.boolValue == true
    }

    // A bounded bridge buffer can no longer provide a contiguous event stream.
    // The bridge drops that partial tail; invalidate hydration and advance its
    // declared watermark so canonical history, not orphaned deltas, repairs it.
    func isBufferedReplayGapEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexBufferedReplayGap"]?.boolValue == true
    }

    func isBufferedReplayResetEvent(_ paramsObject: IncomingParamsObject?) -> Bool {
        paramsObject?["remodexBufferedReplayReset"]?.boolValue == true
    }

    func handleBufferedReplayReset(_ paramsObject: IncomingParamsObject?) {
        guard let resetSequence = paramsObject?["resetBridgeOutboundSeqTo"]?.intValue else {
            return
        }
        setBridgeOutboundReplayCursor(to: resetSequence)
        if let replayEpoch = paramsObject?["bridgeReplayEpoch"]?.stringValue {
            setBridgeReplayEpoch(to: replayEpoch)
        }
        markReplayDiscontinuityForCanonicalRefresh()
    }

    func handleBufferedReplayGap(_ paramsObject: IncomingParamsObject?) {
        guard let discardedThrough = paramsObject?["lastDiscardedBridgeOutboundSeq"]?.intValue,
              discardedThrough > lastAppliedBridgeOutboundSeq else {
            return
        }
        advanceBridgeOutboundReplayCursor(to: discardedThrough)
        markReplayDiscontinuityForCanonicalRefresh()
    }

    func markReplayDiscontinuityForCanonicalRefresh() {
        clearHydrationCaches()
        pendingCanonicalHistoryRefreshAfterReplayDiscontinuity = true
        flushPendingReplayDiscontinuityHistoryRefresh()
    }

    func flushPendingReplayDiscontinuityHistoryRefresh() {
        guard pendingCanonicalHistoryRefreshAfterReplayDiscontinuity,
              isConnected,
              isInitialized,
              let threadId = activeThreadId else {
            return
        }
        pendingCanonicalHistoryRefreshAfterReplayDiscontinuity = false
        requestImmediateActiveThreadSync(threadId: threadId, forceHistoryRefresh: true)
    }

    // MARK: - Timeline catch-up burst coalescing

    // Settles a live-mirror batch shortly after its last event: below the
    // bridge's 250ms rollout poll interval so consecutive batches never merge,
    // and above main-actor jitter so one batch settles once.
    static let liveMirrorBatchFlushNanoseconds: UInt64 = 80_000_000

    // While a catch-up burst applies (rollout bootstrap replay, buffered
    // reconnect replay, or a live-mirror batch), refreshThreadTimelineState
    // defers work; one flush happens on the completion marker, with a debounce
    // fallback sized per burst kind for lost markers and live batches.
    //
    // `kind` separates the two burst flavors: replayed history must apply fully
    // closed (no visible per-event churn), but live-mirror micro-bursts only
    // coalesce the reducer rebuild - the assistant/system streaming fast paths
    // keep patching the visible snapshot so mirrored text still streams instead
    // of materializing as one block at settle.
    func beginTimelineCatchUpBurst(
        threadId: String,
        flushFallbackNanoseconds: UInt64 = 500_000_000,
        kind: TimelineCatchUpBurstKind = .replay
    ) {
        timelineCatchUpBurstThreadIDs.insert(threadId)
        if kind == .replay {
            replayCatchUpBurstThreadIDs.insert(threadId)
        }
        // A stray live event mid-replay must not shrink the replay burst's
        // settle window: keep the replay fallback timer as scheduled instead of
        // settling the backlog early on the live micro-burst's short debounce.
        if kind == .liveMirror, replayCatchUpBurstThreadIDs.contains(threadId) {
            return
        }
        scheduleTimelineCatchUpFlushFallback(
            threadId: threadId,
            delayNanoseconds: flushFallbackNanoseconds
        )
    }

    func finishAllTimelineCatchUpBursts() {
        for threadId in Array(timelineCatchUpBurstThreadIDs) {
            finishTimelineCatchUpBurst(threadId: threadId)
        }
    }

    func finishTimelineCatchUpBurst(threadId: String) {
        timelineCatchUpFlushTaskByThreadID[threadId]?.cancel()
        timelineCatchUpFlushTaskByThreadID[threadId] = nil
        guard timelineCatchUpBurstThreadIDs.contains(threadId) else {
            return
        }
        // Coalesced streaming deltas ride 16-50ms flush timers and can outlive the
        // completion marker; apply them while the thread is still burst-gated so
        // the single settle below contains the full catch-up content.
        flushPendingAssistantDeltas(for: threadId)
        flushPendingSystemDeltasForTurn(threadId: threadId, turnId: nil)
        // The gated fast path also skipped its replay-duplicate removal; run the
        // same dedup once over the settled data before rebuilding the snapshot.
        pruneStreamingAssistantReplayRowsAfterCatchUp(threadId: threadId)
        timelineCatchUpBurstThreadIDs.remove(threadId)
        replayCatchUpBurstThreadIDs.remove(threadId)
        // Always rebuild once: fast-path mutations during the burst can bump the
        // message revision without passing through the gated refresh.
        updateCurrentOutput(for: threadId)
    }

    // Debounced from the last observed catch-up event. Firing early is safe but
    // wasteful (the next gated event re-opens the burst and a second settle
    // follows), so windows are sized above realistic main-actor stalls while
    // still settling quickly once the gated stream goes quiet.
    private func scheduleTimelineCatchUpFlushFallback(
        threadId: String,
        delayNanoseconds: UInt64
    ) {
        timelineCatchUpFlushTaskByThreadID[threadId]?.cancel()
        timelineCatchUpFlushTaskByThreadID[threadId] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else {
                return
            }
            self?.finishTimelineCatchUpBurst(threadId: threadId)
        }
    }

    func extractThreadID(from paramsObject: IncomingParamsObject?) -> String? {
        guard let paramsObject else { return nil }

        if let threadId = normalizedIdentifier(paramsObject["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["thread_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["conversationId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["conversation_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["thread"]?.objectValue?["id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["turn"]?.objectValue?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["turn"]?.objectValue?["thread_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["item"]?.objectValue?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(paramsObject["item"]?.objectValue?["thread_id"]?.stringValue) { return threadId }

        let eventObject = envelopeEventObject(from: paramsObject)
        if let threadId = normalizedIdentifier(eventObject?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["thread_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["conversationId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["conversation_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["thread"]?.objectValue?["id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["turn"]?.objectValue?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["turn"]?.objectValue?["thread_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["item"]?.objectValue?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject?["item"]?.objectValue?["thread_id"]?.stringValue) { return threadId }

        guard let eventObject = paramsObject["event"]?.objectValue else { return nil }
        if let threadId = normalizedIdentifier(eventObject["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["thread_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["conversationId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["conversation_id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["thread"]?.objectValue?["id"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["turn"]?.objectValue?["threadId"]?.stringValue) { return threadId }
        if let threadId = normalizedIdentifier(eventObject["turn"]?.objectValue?["thread_id"]?.stringValue) { return threadId }

        return nil
    }

    func extractTurnID(from paramsObject: IncomingParamsObject?) -> String? {
        guard let paramsObject else { return nil }

        if let turnId = extractTurnID(from: paramsObject["turn"]) { return turnId }
        if let turnId = normalizedIdentifier(paramsObject["turnId"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(paramsObject["turn_id"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(paramsObject["item"]?.objectValue?["turnId"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(paramsObject["item"]?.objectValue?["turn_id"]?.stringValue) { return turnId }

        let eventObject = envelopeEventObject(from: paramsObject)
        if let turnId = normalizedIdentifier(eventObject?["turnId"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(eventObject?["turn_id"]?.stringValue) { return turnId }
        if let turnId = extractTurnID(from: eventObject?["turn"]) { return turnId }
        if let turnId = normalizedIdentifier(eventObject?["item"]?.objectValue?["turnId"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(eventObject?["item"]?.objectValue?["turn_id"]?.stringValue) { return turnId }

        guard let eventObject = paramsObject["event"]?.objectValue else { return nil }
        if let turnId = normalizedIdentifier(eventObject["turnId"]?.stringValue) { return turnId }
        if let turnId = normalizedIdentifier(eventObject["turn_id"]?.stringValue) { return turnId }
        if let turnId = extractTurnID(from: eventObject["turn"]) { return turnId }

        return nil
    }

    func envelopeEventObject(from paramsObject: IncomingParamsObject?) -> IncomingParamsObject? {
        paramsObject?["msg"]?.objectValue ?? paramsObject?["event"]?.objectValue
    }

    // Turn lifecycle notifications sometimes carry the turn id as top-level `id`.
    // Accept that shape only for turn/started and turn/completed handling.
    func extractTurnIDForTurnLifecycleEvent(from paramsObject: IncomingParamsObject?) -> String? {
        if let turnID = extractTurnID(from: paramsObject) {
            return turnID
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let nestedEventObject = paramsObject?["event"]?.objectValue
        return normalizedIdentifier(
            paramsObject?["id"]?.stringValue
                ?? eventObject?["id"]?.stringValue
                ?? nestedEventObject?["id"]?.stringValue
        )
    }

    func shouldRetryTurnError(from paramsObject: IncomingParamsObject?) -> Bool {
        let eventObject = envelopeEventObject(from: paramsObject)

        let candidates: [JSONValue?] = [
            paramsObject?["willRetry"],
            paramsObject?["will_retry"],
            eventObject?["willRetry"],
            eventObject?["will_retry"],
            paramsObject?["event"]?.objectValue?["willRetry"],
            paramsObject?["event"]?.objectValue?["will_retry"],
        ]

        for candidate in candidates {
            if let parsed = parseBooleanFlag(candidate) {
                return parsed
            }
        }
        return false
    }

    private func parseBooleanFlag(_ value: JSONValue?) -> Bool? {
        guard let value else { return nil }

        if let boolValue = value.boolValue {
            return boolValue
        }

        guard let text = value.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return nil
        }

        if text == "true" || text == "1" || text == "yes" {
            return true
        }
        if text == "false" || text == "0" || text == "no" {
            return false
        }

        return nil
    }

    func normalizedIdentifier(_ candidate: String?) -> String? {
        guard let candidate else {
            return nil
        }

        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // Reuses the same "first meaningful string wins" rule for array-built candidate lists.
    func firstNonEmptyString(_ candidates: [String?]) -> String? {
        for candidate in candidates {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    func hasStreamingMessage(in threadId: String) -> Bool {
        (messagesByThread[threadId] ?? []).contains(where: { $0.isStreaming })
    }

    func resolveThreadID(
        from paramsObject: IncomingParamsObject?,
        turnIdHint: String? = nil
    ) -> String? {
        if let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty {
            if let turnId = turnIdHint ?? extractTurnID(from: paramsObject) {
                threadIdByTurnID[turnId] = threadId
            }
            return threadId
        }

        if let turnId = turnIdHint ?? extractTurnID(from: paramsObject),
           let mappedThreadId = threadIdByTurnID[turnId] {
            return mappedThreadId
        }

        // Conservative fallback: infer only when there is a single unambiguous thread context.
        if activeTurnIdByThread.count == 1,
           let soleRunningThreadId = activeTurnIdByThread.keys.first {
            return soleRunningThreadId
        }
        if threads.count == 1, let soleThreadId = threads.first?.id {
            return soleThreadId
        }
        if threads.isEmpty,
           messagesByThread.keys.count <= 1,
           let activeThreadId {
            return activeThreadId
        }

        return nil
    }

    // Token-count events can be session-scoped, so only fall back when one running thread is unambiguous.
    func resolveContextUsageThreadID(
        from paramsObject: IncomingParamsObject?,
        turnIdHint: String? = nil
    ) -> String? {
        if let resolved = resolveThreadID(from: paramsObject, turnIdHint: turnIdHint) {
            return resolved
        }

        let runtimeScopedCandidates = runningThreadIDs.union(protectedRunningFallbackThreadIDs)
        if runtimeScopedCandidates.count == 1 {
            return runtimeScopedCandidates.first
        }

        return nil
    }

    func extractIncomingMessageText(from itemObject: [String: JSONValue]) -> String {
        let contentItems = itemObject["content"]?.arrayValue ?? []
        var parts: [String] = []

        for content in contentItems {
            guard let object = content.objectValue else { continue }
            let contentType = object["type"]?.stringValue?.lowercased()
            let isTextType = contentType == nil
                || contentType == "text"
                || contentType == "input_text"
                || contentType == "output_text"
                || contentType == "message"
            if contentType == "skill" {
                let skillID = object["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let skillName = object["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = (skillID?.isEmpty == false) ? skillID : skillName
                if let resolved, !resolved.isEmpty {
                    parts.append("$\(resolved)")
                }
                continue
            }

            guard isTextType else { continue }

            if let text = object["text"]?.stringValue, !text.isEmpty {
                parts.append(text)
                continue
            }

            if let delta = object["delta"]?.stringValue, !delta.isEmpty {
                parts.append(delta)
                continue
            }

            if let nestedText = object["data"]?.objectValue?["text"]?.stringValue,
               !nestedText.isEmpty {
                parts.append(nestedText)
            }
        }

        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !joined.isEmpty {
            return joined
        }

        if let directText = itemObject["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !directText.isEmpty {
            return directText
        }

        if let messageText = itemObject["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !messageText.isEmpty {
            return messageText
        }

        return ""
    }

    // Cleans up any server-owned request once app-server confirms the specific request id is resolved.
    func handleServerRequestResolved(_ paramsObject: IncomingParamsObject?) {
        guard let requestID = paramsObject?["requestId"] else {
            return
        }

        let threadId = normalizedResolvedRequestThreadID(paramsObject?["threadId"]?.stringValue)
        removeStructuredUserInputPrompt(requestID: requestID, threadIdHint: threadId)
        removePendingApproval(requestID: requestID)
    }

    // Routes phase notifications from `git/runStackedAction` to the per-call subscriber.
    func handleGitStackedActionProgress(_ paramsObject: IncomingParamsObject?) {
        guard let progressId = paramsObject?["progressId"]?.stringValue,
              let phaseRaw = paramsObject?["phase"]?.stringValue,
              let phase = TurnGitActionPhase(bridgePhase: phaseRaw),
              let statusRaw = paramsObject?["status"]?.stringValue,
              let status = TurnGitActionPhaseStatus(rawValue: statusRaw) else {
            return
        }
        gitStackedActionProgressHandlers[progressId]?(phase, status)
    }

    func registerGitStackedActionProgressHandler(
        progressId: String,
        handler: @escaping (TurnGitActionPhase, TurnGitActionPhaseStatus) -> Void
    ) {
        gitStackedActionProgressHandlers[progressId] = handler
    }

    func unregisterGitStackedActionProgressHandler(progressId: String) {
        gitStackedActionProgressHandlers.removeValue(forKey: progressId)
    }
}

extension CodexService {
    func normalizedResolvedRequestThreadID(_ rawValue: String?) -> String? {
        guard let rawValue else {
            return nil
        }

        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

