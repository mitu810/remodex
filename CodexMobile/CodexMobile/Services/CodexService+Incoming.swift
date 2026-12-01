// FILE: CodexService+Incoming.swift
// Purpose: Inbound message decoding and event routing.
// Layer: Service
// Exports: CodexService inbound handlers
// Depends on: RPCMessage

import Foundation

typealias IncomingParamsObject = [String: JSONValue]

private let desktopIpcActionSource = "desktop-ipc-action-follower"

struct CommandExecutionMessageContext {
    let threadId: String
    let turnId: String?
    let itemId: String?
}

// Off-actor wire message classification and JSON-RPC decoding so transport callbacks
// can parse before dispatching typed results to MainActor.
nonisolated enum WireMessagePreDecoder {
    enum Result: Sendable {
        case message(RPCMessage)
        case decodeFailed
        case invalidUTF8
    }

    struct Classification: Sendable {
        let isSecure: Bool
        let rpcResult: Result?
    }

    private static let secureKindValues = [
        "\"serverHello\"", "\"secureReady\"", "\"secureError\"", "\"encryptedEnvelope\""
    ]

    static func decodeRPCMessage(from text: String) -> Result {
        guard let data = text.data(using: .utf8) else { return .invalidUTF8 }
        do {
            let message = try JSONDecoder().decode(RPCMessage.self, from: data)
            return .message(message)
        } catch {
            return .decodeFailed
        }
    }

    static func classify(_ text: String) -> Classification {
        if text.contains("\"kind\":") {
            for value in secureKindValues {
                if text.contains(value) {
                    return Classification(isSecure: true, rpcResult: nil)
                }
            }
        }
        return Classification(isSecure: false, rpcResult: decodeRPCMessage(from: text))
    }
}

extension CodexService {
    func processIncomingText(_ text: String) {
        guard let payloadData = text.data(using: .utf8) else {
            return
        }

        do {
            let message = try decoder.decode(RPCMessage.self, from: payloadData)
            handleIncomingRPCMessage(message)
        } catch {
            lastErrorMessage = "Unable to decode server payload"
        }
    }

    // Handles a pre-decoded RPC message from off-actor transport paths.
    func handleDecodedRPCResult(_ result: WireMessagePreDecoder.Result, rawText: String) {
        switch result {
        case .message(let message):
            lastRawMessage = rawText
            handleIncomingRPCMessage(message)
        case .decodeFailed:
            lastErrorMessage = "Unable to decode server payload"
        case .invalidUTF8:
            break
        }
    }

    func handleIncomingRPCMessage(_ message: RPCMessage) {
        if let method = message.method {
            let normalizedMethod = normalizedIncomingMethodName(method)
            if let requestID = message.id {
                handleServerRequest(method: normalizedMethod, requestID: requestID, params: message.params)
            } else {
                handleNotification(method: normalizedMethod, params: message.params)
            }
            return
        }

        guard let responseID = message.id else {
            return
        }

        let requestKey = idKey(from: responseID)
        guard let continuation = pendingRequests.removeValue(forKey: requestKey) else {
            return
        }

        if let rpcError = message.error {
            continuation.resume(throwing: CodexServiceError.rpcError(rpcError))
        } else {
            continuation.resume(returning: message)
        }
    }

    // Handles server-initiated RPC requests like approval prompts.
    func handleServerRequest(method: String, requestID: JSONValue, params: JSONValue?) {
        if method == "item/tool/requestUserInput" || method == "tool/requestUserInput" {
            let paramsObject = params?.objectValue
            debugRuntimeLog(
                "rpc request \(method) thread=\(paramsObject?["threadId"]?.stringValue ?? "") turn=\(paramsObject?["turnId"]?.stringValue ?? "") item=\(paramsObject?["itemId"]?.stringValue ?? "")"
            )
            handleStructuredUserInputRequest(
                requestID: requestID,
                paramsObject: paramsObject
            )
            return
        }

        if method == "item/commandExecution/requestApproval"
            || method == "item/fileChange/requestApproval"
            || method.hasSuffix("requestApproval") {
            let paramsObject = params?.objectValue
            let request = CodexApprovalRequest(
                id: idKey(from: requestID),
                requestID: requestID,
                method: method,
                command: paramsObject?["command"]?.stringValue,
                reason: paramsObject?["reason"]?.stringValue,
                threadId: paramsObject?["threadId"]?.stringValue,
                turnId: paramsObject?["turnId"]?.stringValue,
                params: params
            )

            let isDesktopMirroredApproval = paramsObject?["remodexActionSource"]?.stringValue == desktopIpcActionSource
            if selectedAccessMode == .fullAccess && !isDesktopMirroredApproval {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        debugRuntimeLog("auto-approve triggered method=\(method)")
                        try await sendResponse(
                            id: requestID,
                            result: approvalResponseResult(for: request, decision: "accept")
                        )
                    } catch {
                        debugRuntimeLog("auto-approve failed method=\(method): \(error.localizedDescription)")
                        enqueuePendingApproval(request)
                    }
                }
                return
            }

            enqueuePendingApproval(request)
            return
        }

        switch method {
        default:
            Task { [requestID] in
                try? await sendErrorResponse(
                    id: requestID,
                    code: -32601,
                    message: "Unsupported request method: \(method)"
                )
            }
        }
    }

    // Handles stream notifications to keep UI state in sync.
    func handleNotification(method: String, params: JSONValue?) {
        if method == "fs/changed", let id = params?.objectValue?["watchId"]?.stringValue,
           let watcher = followUpConfigWatches[id] {
            watcher.yield(())
            return
        }
        if method == "remodex/runtimeSettings/updated",
           let threadId = params?.objectValue?["threadId"]?.stringValue,
           let value = params?.objectValue?["runtimeSettings"],
           let settings = decodeModel(CodexRuntimeSettings.self, from: value) {
            applyConfirmedRuntimeSettings(settings, threadId: threadId)
            return
        }
        let paramsObject = params?.objectValue
        let previousReplayScope = isApplyingReplayedBridgeEvent
        if isBufferedReplayResetEvent(paramsObject) {
            handleBufferedReplayReset(paramsObject)
            return
        }
        if isBufferedReplayGapEvent(paramsObject) {
            handleBufferedReplayGap(paramsObject)
            return
        }
        // Buffered reconnect replay delivers everything that happened while the
        // phone was away. Rows apply closed/non-streaming, and timeline rebuilds
        // batch into one settle instead of visually replaying the backlog
        // event by event.
        if isReplayedBridgeEvent(paramsObject) {
            isApplyingReplayedBridgeEvent = true
            if let threadId = resolveThreadID(from: paramsObject) {
                beginTimelineCatchUpBurst(threadId: threadId)
            }
        }
        // Rollout bootstrap replay is catch-up history for a run that is still
        // active: rows must apply closed/non-streaming (replay scope), but unlike
        // buffered replay the thread keeps its running state and active turn.
        if isRolloutBootstrapBridgeEvent(paramsObject) {
            isApplyingReplayedBridgeEvent = true
            if let threadId = resolveThreadID(from: paramsObject) {
                beginTimelineCatchUpBurst(threadId: threadId)
            }
        }
        defer { isApplyingReplayedBridgeEvent = previousReplayScope }

        if isRolloutBootstrapCompleteEvent(paramsObject),
           let threadId = resolveThreadID(from: paramsObject) {
            finishTimelineCatchUpBurst(threadId: threadId)
        }

        // Buffered reconnect replay spans threads and carries no threadId; its
        // completion marker settles every open catch-up burst deterministically
        // (the 500ms debounce stays as fallback for lost markers).
        if isBufferedReplayCompleteEvent(paramsObject) {
            finishAllTimelineCatchUpBursts()
            return
        }

        // Live desktop-mirror polls emit multi-event batches (one per rollout poll
        // tick). Coalesce their snapshot rebuilds into one settle per batch: data
        // and streaming semantics apply per event as usual, only the visible
        // timeline rebuild is deferred. Turn boundaries stay outside the gate:
        // turn/completed settles first so a finished turn renders immediately, and
        // turn/started renders ungated so the running indicator appears instantly
        // (the batch's first content event opens the burst right after).
        if isDesktopMirroredBridgeEvent(paramsObject),
           !isApplyingReplayedBridgeEvent,
           let threadId = resolveThreadID(from: paramsObject) {
            switch method {
            case "turn/completed", "turn/started":
                finishTimelineCatchUpBurst(threadId: threadId)
            case "turn/activity":
                break
            default:
                beginTimelineCatchUpBurst(
                    threadId: threadId,
                    flushFallbackNanoseconds: Self.liveMirrorBatchFlushNanoseconds,
                    kind: .liveMirror
                )
            }
        }

        noteDesktopMirroredActivityIfNeeded(method: method, paramsObject: paramsObject)

        switch method {
        case "item/completed":
            if AppEnvironment.verboseDiagnosticsEnabled {
                debugRuntimeLog(
                    debugNotificationSummary(method: method, paramsObject: paramsObject)
                )
            } else {
                recordCompactRuntimeItemCompletion(
                    itemType: debugNotificationItemType(paramsObject: paramsObject)
                )
            }
        case "turn/plan/updated", "item/plan/delta", "serverRequest/resolved":
            debugRuntimeLog(
                debugNotificationSummary(method: method, paramsObject: paramsObject)
            )
        default:
            break
        }

        switch method {
        case "thread/started":
            handleThreadStarted(paramsObject)

        case "thread/name/updated":
            handleThreadNameUpdated(paramsObject)

        case "thread/status/changed":
            handleThreadStatusChanged(paramsObject)

        case "thread/archived":
            handleThreadArchiveStateChanged(paramsObject, isArchived: true)

        case "thread/unarchived":
            handleThreadArchiveStateChanged(paramsObject, isArchived: false)

        case "thread/deleted":
            if let threadId = normalizedIdentifier(extractThreadID(from: paramsObject)) {
                applyRemoteThreadDeletion(threadId: threadId)
            }

        case "thread/replaced":
            handleThreadReplaced(paramsObject)

        case "turn/started":
            handleTurnStarted(paramsObject)

        case "turn/completed":
            handleTurnCompleted(paramsObject)

        case "turn/plan/updated":
            handleTurnPlanUpdated(paramsObject)

        case "item/autoApprovalReview/started",
             "item/autoApprovalReview/completed":
            handleAutoApprovalReviewNotification(paramsObject)

        case "item/agentMessage/delta",
             "codex/event/agent_message_content_delta",
             "codex/event/agent_message_delta":
            appendAgentDelta(from: paramsObject)

        case "codex/event/user_message":
            appendMirroredUserMessage(from: paramsObject)

        case "item/plan/delta":
            appendPlanDelta(from: paramsObject)

        case "item/reasoning/summaryTextDelta",
             "item/reasoning/summaryPartAdded",
             "item/reasoning/textDelta":
            appendReasoningDelta(from: paramsObject, method: method)

        case "item/fileChange/outputDelta":
            appendFileChangeDelta(from: paramsObject)

        case "item/toolCall/outputDelta",
             "item/toolCall/output_delta",
             "item/tool_call/outputDelta",
             "item/tool_call/output_delta":
            appendToolCallDelta(from: paramsObject)

        case "item/commandExecution/outputDelta",
             "item/command_execution/outputDelta":
            appendCommandExecutionDelta(from: paramsObject)

        case "item/commandExecution/terminalInteraction",
             "item/command_execution/terminalInteraction":
            handleCommandExecutionTerminalInteraction(from: paramsObject)

        case "codex/event/exec_command_begin",
             "codex/event/exec_command_output_delta",
             "codex/event/exec_command_end",
             "codex/event/background_event",
             "codex/event/read",
             "codex/event/search",
             "codex/event/list_files",
             "codex/event/image_generation_end":
            if handleLegacyCodexNamedEvent(method: method, paramsObject: paramsObject) {
                return
            }

        case "turn/diff/updated", "codex/event/turn_diff_updated", "codex/event/turn_diff":
            handleTurnDiffUpdated(paramsObject)

        case "codex/event/patch_apply_begin", "codex/event/patch_apply_end":
            if handleLegacyPatchApplyMethod(method: method, paramsObject: paramsObject) {
                return
            }

        case "codex/event":
            if handleLegacyCodexEnvelopeEvent(paramsObject) {
                return
            }

        case "image_generation_end":
            if handleLegacyCodexEventType(
                eventType: "image_generation_end",
                payload: paramsObject ?? [:],
                paramsObject: paramsObject
            ) {
                return
            }

        case "thread/tokenUsage/updated":
            handleThreadTokenUsageUpdated(paramsObject)

        case "thread/compacted":
            if let threadId = extractThreadID(from: paramsObject) {
                refreshUsageAfterCompaction(threadId: threadId)
            }

        case "thread/goal/updated":
            handleThreadGoalUpdated(paramsObject)

        case "thread/goal/cleared":
            handleThreadGoalCleared(paramsObject)

        case "account/updated":
            handleGPTAccountUpdated(paramsObject)

        case "account/login/completed":
            handleGPTLoginCompletedNotification(paramsObject)

        case "account/rateLimits/updated":
            handleRateLimitsUpdated(paramsObject)

        case "item/completed", "codex/event/item_completed", "codex/event/agent_message":
            appendCompletedAgentText(from: paramsObject)

        case "item/started", "codex/event/item_started":
            handleItemStarted(paramsObject)

        case "error", "codex/event/error", "turn/failed":
            handleErrorNotification(paramsObject)

        case "serverRequest/resolved":
            handleServerRequestResolved(paramsObject)

        case "git/stackedAction/progress":
            handleGitStackedActionProgress(paramsObject)

        case "terminal/event":
            handleTerminalEvent(paramsObject)

        default:
            if method.hasPrefix("codex/event/"),
               handleLegacyCodexNamedEvent(method: method, paramsObject: paramsObject) {
                return
            }
            if handleToolCallNotificationFallback(method: method, paramsObject: paramsObject) {
                return
            }
            if handleDiffNotificationFallback(method: method, paramsObject: paramsObject) {
                return
            }
            if handleFileChangeNotificationFallback(method: method, paramsObject: paramsObject) {
                return
            }
        }
    }

    // Mirrored metadata/lifecycle events describe list or prompt state, not live
    // desktop work; they must never mark a thread as running.
    private static let nonActivityDesktopMirrorMethods: Set<String> = [
        "thread/started",
        "thread/archived",
        "thread/unarchived",
        "thread/replaced",
        "thread/name/updated",
        "thread/status/changed",
        "thread/tokenUsage/updated",
        "thread/goal/updated",
        "thread/goal/cleared",
        "serverRequest/resolved",
    ]

    private func noteDesktopMirroredActivityIfNeeded(
        method: String,
        paramsObject: IncomingParamsObject?
    ) {
        if Self.nonActivityDesktopMirrorMethods.contains(method) {
            return
        }

        let isDesktopMirroredEvent = isDesktopMirroredBridgeEvent(paramsObject)
        let isMirrorActivityMethod = method.hasPrefix("item/")
            || method.hasPrefix("codex/event")
            || method == "turn/activity"
            || method == "turn/plan/updated"
            || method == "turn/diff/updated"

        guard (isDesktopMirroredEvent || isMirrorActivityMethod),
              let threadId = resolveThreadID(from: paramsObject) else {
            return
        }

        // Buffered replay of mirror activity is history, not live desktop work;
        // it must never mark the thread as running again.
        if isReplayedBridgeEvent(paramsObject) {
            return
        }

        let mirroredTurnID = extractTurnID(from: paramsObject)
        if shouldIgnoreTerminalDesktopMirroredActivity(
            method: method,
            threadId: threadId,
            turnId: mirroredTurnID
        ) {
            return
        }

        // Completion events prove work finished, not that work is in progress.
        // Idle Desktop turns mirror user prompts through item/completed alone,
        // so letting completions start running UI showed phantom running chats.
        let isCompletionOnlyMirrorMethod = method == "item/completed"
            || method == "codex/event/item_completed"

        if isDesktopMirroredEvent && method != "turn/completed" && !isCompletionOnlyMirrorMethod {
            if !threadHasActiveOrRunningTurn(threadId) {
                markThreadAsRunning(threadId)
            }
            markDesktopMirroredRunning(for: threadId)

            if activeTurnID(for: threadId) == nil, let turnId = mirroredTurnID {
                setActiveTurnID(turnId, for: threadId)
                threadIdByTurnID[turnId] = threadId
                if !isBackgroundDiscoveryBridgeEvent(paramsObject) || threadId == activeThreadId {
                    activeTurnId = turnId
                }
                setProtectedRunningFallback(false, for: threadId)
            } else if activeTurnID(for: threadId) == nil {
                setProtectedRunningFallback(true, for: threadId)
            }
            return
        }

        if isMirrorActivityMethod {
            noteDesktopMirroredRunningActivity(for: threadId)
        }
    }

    // Replay can deliver rollout activity after completion; it should not revive Stop/busy UI.
    private func shouldIgnoreTerminalDesktopMirroredActivity(
        method: String,
        threadId: String,
        turnId: String?
    ) -> Bool {
        guard method != "turn/completed" else {
            return false
        }

        // A re-delivered turn/started for an already-finished turn is replay noise,
        // so the terminal-turn check applies to it as well.
        if let turnId, turnTerminalState(for: turnId, threadId: threadId) != nil {
            return true
        }

        guard method != "turn/started" else {
            return false
        }

        return turnId == nil
            && !threadHasActiveOrRunningTurn(threadId)
            && latestTurnTerminalState(for: threadId) != nil
    }

    // Captures file-change notifications even when the server uses variant method names.
    private func handleFileChangeNotificationFallback(
        method: String,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        let normalizedMethod = method
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")

        guard normalizedMethod.contains("filechange") else {
            return false
        }

        if normalizedMethod.contains("delta") || normalizedMethod.contains("partadded") {
            appendFileChangeDelta(from: paramsObject)
            return true
        }

        if normalizedMethod.contains("started") {
            handleFileChangeLifecycleFallback(paramsObject, isCompleted: false)
            return true
        }

        if normalizedMethod.contains("completed")
            || normalizedMethod.contains("finished")
            || normalizedMethod.contains("done") {
            handleFileChangeLifecycleFallback(paramsObject, isCompleted: true)
            return true
        }

        // Unknown file-change notification shape: try best-effort lifecycle decode.
        handleFileChangeLifecycleFallback(paramsObject, isCompleted: false)
        return true
    }

    // Captures tool-call notifications that carry file-change payloads under generic names.
    private func handleToolCallNotificationFallback(
        method: String,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        let normalizedMethod = method
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")

        guard normalizedMethod.contains("toolcall") else {
            return false
        }

        if normalizedMethod.contains("delta") || normalizedMethod.contains("partadded") {
            appendToolCallDelta(from: paramsObject)
            return true
        }

        if normalizedMethod.contains("started") {
            handleToolCallLifecycleFallback(paramsObject, isCompleted: false)
            return true
        }

        if normalizedMethod.contains("completed")
            || normalizedMethod.contains("finished")
            || normalizedMethod.contains("done") {
            handleToolCallLifecycleFallback(paramsObject, isCompleted: true)
            return true
        }

        handleToolCallLifecycleFallback(paramsObject, isCompleted: false)
        return true
    }

    // Captures diff-centric notifications when servers emit non-standard method aliases.
    private func handleDiffNotificationFallback(
        method: String,
        paramsObject: IncomingParamsObject?
    ) -> Bool {
        let normalizedMethod = method
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")

        let isDiffMethod = normalizedMethod.contains("turndiff")
            || normalizedMethod.contains("/diff/")
            || normalizedMethod.hasPrefix("diff/")
            || normalizedMethod.hasSuffix("/diff")
            || normalizedMethod.contains("itemdiff")
        guard isDiffMethod else {
            return false
        }

        let payloadObject = envelopeEventObject(from: paramsObject) ?? paramsObject
        guard let payloadObject else {
            return false
        }

        _ = handleStructuredItemLifecycle(
            itemObject: payloadObject,
            paramsObject: paramsObject,
            itemType: "diff",
            isCompleted: true
        )
        return true
    }

    private func handleThreadStarted(_ paramsObject: IncomingParamsObject?) {
        guard let paramsObject,
              let threadValue = paramsObject["thread"],
              let thread = decodeModel(CodexThread.self, from: threadValue) else {
            return
        }

        upsertThread(thread, treatAsServerState: true)
        let isDesktopMetadata = isDesktopMirroredBridgeEvent(paramsObject)
        if activeThreadId == nil, !isDesktopMetadata {
            activeThreadId = thread.id
        }
        // Desktop can publish thread metadata for every mounted chat. Refresh
        // history only for the phone's open chat; metadata is not a new run.
        if !isDesktopMetadata || thread.id == activeThreadId {
            requestImmediateSync(threadId: thread.id)
        }
    }

    // Mirrors desktop behavior: when server pushes a thread rename, update local
    // title immediately instead of waiting for the next thread/list refresh.
    private func handleThreadNameUpdated(_ paramsObject: IncomingParamsObject?) {
        guard let paramsObject else {
            return
        }

        guard let threadId = extractThreadID(from: paramsObject)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !threadId.isEmpty else {
            return
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let renameKeys = ["threadName", "thread_name", "name", "title"]
        let hasExplicitRenameField = hasAnyValue(in: paramsObject, keys: renameKeys)
            || hasAnyValue(in: eventObject, keys: renameKeys)
        let threadName = firstStringValue(in: paramsObject, keys: renameKeys)
            ?? firstStringValue(in: eventObject, keys: renameKeys)
        let normalizedThreadName = normalizedIdentifier(threadName)
        guard hasExplicitRenameField,
              !locallyDeletedThreadIDs.contains(threadId),
              canApplyCanonicalThreadName(normalizedThreadName, threadId: threadId) else { return }
        threadNameRevision &+= 1
        if persistedThreadRename(for: threadId) != nil {
            persistThreadRename(nil, for: threadId)
        }

        if let normalizedThreadName {
            if let existingIndex = threadIndex(for: threadId) {
                threads[existingIndex].title = normalizedThreadName
                threads[existingIndex].name = normalizedThreadName
                threads[existingIndex].hasCanonicalName = true
            } else {
                threads.append(
                    CodexThread(
                        id: threadId,
                        title: normalizedThreadName,
                        name: normalizedThreadName
                    )
                )
            }
            threads = sortThreads(threads)
            requestImmediateSync(threadId: threadId)
            return
        }

        // If server explicitly sends an empty/null name, clear local custom title.
        guard let existingIndex = threadIndex(for: threadId) else {
            return
        }

        threads[existingIndex].title = nil
        threads[existingIndex].name = nil
        threads[existingIndex].hasCanonicalName = true
        threads = sortThreads(threads)
        requestImmediateSync(threadId: threadId)
    }

    private func handleTurnStarted(_ paramsObject: IncomingParamsObject?) {
        let threadId = resolveThreadID(from: paramsObject)
        let turnID = extractTurnIDForTurnLifecycleEvent(from: paramsObject)
        let isDesktopMirroredTurn = isDesktopMirroredBridgeEvent(paramsObject)
        let isBackgroundDiscoveryTurn = isBackgroundDiscoveryBridgeEvent(paramsObject)
        let isReplayedEvent = isReplayedBridgeEvent(paramsObject)
        let preservesRunningSourceEpoch = paramsObject?["remodexTurnIdentityContinuity"]?.boolValue == true
        let wasThreadRunning = threadId.map(threadHasActiveOrRunningTurn) ?? false
        let previousActiveTurnID = threadId.flatMap { activeTurnIdByThread[$0] }

        // Replay/mirror paths can re-deliver turn/started for turns that already
        // ended. A live background snapshot is the exception only when the
        // earlier state was a guessed interruption; projected ids are tracked
        // with their thread so reuse in another chat stays independent.
        if let terminalState = turnTerminalState(for: turnID, threadId: threadId) {
            let mayReviveLiveBackgroundTurn = !isReplayedEvent
                && isBackgroundDiscoveryTurn
                && terminalState == .stopped
            guard mayReviveLiveBackgroundTurn else { return }

            if let turnID {
                if CodexSyntheticIdentifiers.isProjectedDesktopTurnID(turnID),
                   let threadId {
                    projectedTerminalStateByThreadID[threadId]?.removeValue(forKey: turnID)
                    if projectedTerminalStateByThreadID[threadId]?.isEmpty == true {
                        projectedTerminalStateByThreadID.removeValue(forKey: threadId)
                    }
                } else if terminalStateByTurnID.removeValue(forKey: turnID) != nil {
                    persistTurnTerminalStates()
                }
            }
        }

        var preservesReconnectRun = false
        if let threadId, !isReplayedEvent {
            // Keep continuity until a turn snapshot confirms a live/terminal turn.
            // A reconnect start can race an empty stale snapshot from the bridge.
            preservesReconnectRun = pendingReconnectRunContinuityThreadIDs.contains(threadId)
        }
        if let threadId, !isReplayedEvent {
            let previousStartedTurnID = lastRunStartTurnIDByThread[threadId]
            let previousKnownTurnID = previousStartedTurnID ?? previousActiveTurnID
            let repeatsKnownTurn = turnID != nil && turnID == previousKnownTurnID
            let startsDistinctIdentifiedTurn = turnID != nil
                && previousKnownTurnID != nil
                && turnID != previousKnownTurnID
            let startsDistinctIDLessTurn = turnID == nil
                && previousActiveTurnID != nil
                && !preservesRunningSourceEpoch
                && !preservesReconnectRun
            if !preservesRunningSourceEpoch
                && !repeatsKnownTurn
                && !(preservesReconnectRun && !startsDistinctIdentifiedTurn)
                && (!wasThreadRunning || startsDistinctIdentifiedTurn || startsDistinctIDLessTurn) {
                runStartGenerationByThread[threadId, default: 0] += 1
                recoverableStreamFailuresByThread.removeValue(forKey: threadId)
            }
            if let turnID {
                promoteProvisionalIDLessTurnIfNeeded(
                    threadId: threadId,
                    canonicalTurnID: turnID
                )
                lastRunStartTurnIDByThread[threadId] = turnID
            } else if startsDistinctIDLessTurn {
                if let previousActiveTurnID {
                    var supersededTurnIDs = displacedActiveTurnIDsByThread.removeValue(forKey: threadId) ?? []
                    supersededTurnIDs.insert(previousActiveTurnID)
                    supersededTurnIDsByIDLessRunByThread[threadId] = supersededTurnIDs
                    setActiveTurnID(nil, for: threadId)
                    if activeTurnId == previousActiveTurnID {
                        activeTurnId = nil
                    }
                }
                lastRunStartTurnIDByThread.removeValue(forKey: threadId)
            } else if !wasThreadRunning && !preservesReconnectRun {
                lastRunStartTurnIDByThread.removeValue(forKey: threadId)
            }
            if turnID == nil {
                _ = provisionalIDLessTurnID(
                    for: threadId,
                    startsNewRun: !wasThreadRunning || startsDistinctIDLessTurn
                )
            }
            markThreadAsRunning(threadId)
            if isDesktopMirroredTurn {
                markDesktopMirroredRunning(for: threadId)
                markMirroredRunningCatchupNeeded(for: threadId)
            }
        }

        if let threadId, let turnID {
            if let previousActiveTurnID,
               previousActiveTurnID != turnID,
               !preservesRunningSourceEpoch,
               !isReplayedEvent {
                displacedActiveTurnIDsByThread[threadId, default: []].insert(previousActiveTurnID)
            }
            supersededTurnIDsByIDLessRunByThread.removeValue(forKey: threadId)
            threadIdByTurnID[turnID] = threadId
            confirmLatestPendingUserMessage(threadId: threadId, turnId: turnID)
            if !isReplayedEvent {
                setActiveTurnID(turnID, for: threadId)
                setProtectedRunningFallback(false, for: threadId)
            }
            // Do NOT create the assistant placeholder here.
            // It will be created lazily by ensureStreamingAssistantMessage()
            // when the first agent message delta arrives. Creating it here
            // gives it an orderIndex lower than thinking/reasoning messages
            // that arrive before the actual response, causing wrong visual order.
        } else if let threadId, !isReplayedEvent {
            setProtectedRunningFallback(true, for: threadId)
        }

        if let turnID,
           !isReplayedEvent,
           !isBackgroundDiscoveryTurn || threadId == activeThreadId {
            activeTurnId = turnID
        }

        // Lifecycle-only Litter discovery keeps unopened sidebar rows cheap.
        // A real thread open will issue its own read/resume and promote the
        // bridge projector; do not turn this badge signal into eager history.
        if !isBackgroundDiscoveryTurn || threadId == activeThreadId {
            requestImmediateSync(threadId: threadId ?? activeThreadId)
        }
    }

    private func handleTurnCompleted(_ paramsObject: IncomingParamsObject?) {
        let completedTurnID = extractTurnIDForTurnLifecycleEvent(from: paramsObject)
        // An ID-less historical terminal cannot identify which past run ended.
        // Never borrow the current live run's identity to apply that history.
        if completedTurnID == nil, isHistoricalCompletionEvent(paramsObject) { return }
        let turnFailureMessage = parseTurnFailureMessage(from: paramsObject)
        let isBackgroundDiscoveryTurn = isBackgroundDiscoveryBridgeEvent(paramsObject)

        if let threadId = resolveThreadID(from: paramsObject, turnIdHint: completedTurnID) {
            if turnFailureMessage != nil,
               reconcileRepeatedStreamFailure(threadId: threadId, turnId: completedTurnID) { return }
            let notificationTurnID = trackedCompletionNotificationTurnID(
                threadId: threadId, turnId: completedTurnID, paramsObject: paramsObject
            )
            let shouldRemainLifecycleOnly = isBackgroundDiscoveryTurn && threadId != activeThreadId
            if let completedTurnID {
                promoteProvisionalIDLessTurnIfNeeded(
                    threadId: threadId,
                    canonicalTurnID: completedTurnID
                )
                confirmLatestPendingUserMessage(threadId: threadId, turnId: completedTurnID)
            }
            let resolvedTurnID = completedTurnID
                ?? activeTurnIdByThread[threadId]
                ?? provisionalIDLessTurnIDByThread[threadId]
            let didPromoteDisplacedTurn = promoteDisplacedActiveTurnIfNeeded(
                threadId: threadId,
                completedTurnId: resolvedTurnID
            )
            let currentActiveTurnID = activeTurnIdByThread[threadId]
            let completesCurrentThreadRun = turnCompletionMatchesCurrentThreadRun(
                threadId: threadId,
                completedTurnId: resolvedTurnID,
                currentActiveTurnId: currentActiveTurnID
            )
            let terminalState = parseTurnTerminalState(
                from: paramsObject,
                turnFailureMessage: turnFailureMessage
            )
            if completesCurrentThreadRun, let turnFailureMessage {
                recordRecoverableStreamFailure(
                    threadId: threadId, turnId: resolvedTurnID, message: turnFailureMessage,
                    errorInfo: paramsObject?["turn"]?.objectValue?["error"]?.objectValue?["codexErrorInfo"]
                        ?? paramsObject?["error"]?.objectValue?["codexErrorInfo"]
                )
            }
            recordTurnTerminalState(
                threadId: threadId,
                turnId: resolvedTurnID,
                state: terminalState,
                updatesThreadState: completesCurrentThreadRun
            )
            noteTurnFinished(threadId: threadId, turnId: resolvedTurnID)
            markTurnCompleted(threadId: threadId, turnId: resolvedTurnID)
            if completesCurrentThreadRun {
                Task { @MainActor [weak self] in
                    await self?.flushQueuedAsyncUserInput(threadId: threadId)
                }
            }
            if completesCurrentThreadRun, terminalState == .completed {
                if !shouldRemainLifecycleOnly {
                    Task { @MainActor [weak self] in
                        await self?.captureTurnEndWorkspaceCheckpointIfPossible(
                            threadId: threadId,
                            turnId: resolvedTurnID
                        )
                    }
                }
                markReadyIfUnread(threadId: threadId)
                if let notificationTurnID, isSuccessfulCompletionNotification(paramsObject) {
                    notifyRunCompletionIfNeeded(threadId: threadId, turnId: notificationTurnID, result: .completed)
                }
            } else if completesCurrentThreadRun, terminalState == .failed {
                discardTurnStartWorkspaceCheckpointCopyIfNeeded(turnId: resolvedTurnID)
                markFailedIfUnread(threadId: threadId)
                if let notificationTurnID {
                    notifyRunCompletionIfNeeded(threadId: threadId, turnId: notificationTurnID, result: .failed)
                }
            } else {
                // A late completion for an older overlapping turn must not
                // capture B's still-changing workspace as A's final diff.
                // Drop A's pending start copy so it cannot remain retained.
                discardTurnStartWorkspaceCheckpointCopyIfNeeded(turnId: resolvedTurnID)
            }
            if completesCurrentThreadRun && !shouldRemainLifecycleOnly {
                requestImmediateSync(threadId: threadId)
                requestThreadHistoryReconcile(threadId: threadId)
            } else if didPromoteDisplacedTurn && !shouldRemainLifecycleOnly {
                // Confirm that the promoted sibling is truly still running. If
                // its completion was lost, the fresh snapshot clears the fallback.
                requestImmediateSync(threadId: threadId)
            }
            if completesCurrentThreadRun, terminalState == .completed, !shouldRemainLifecycleOnly {
                scheduleAppReviewPromptAfterSuccessfulRun(threadId: threadId, turnId: resolvedTurnID)
            }

            guard let turnFailureMessage else {
                return
            }

            let userFacingFailureMessage = userFacingRuntimeMessage(for: turnFailureMessage)
                ?? turnFailureMessage
            lastErrorMessage = shouldSuppressRuntimeMessageInChat(turnFailureMessage) ? nil : userFacingFailureMessage
            if !shouldSuppressRuntimeMessageInChat(turnFailureMessage) {
                appendSystemMessage(
                    threadId: threadId,
                    text: "Turn error: \(userFacingFailureMessage)",
                    turnId: completedTurnID
                )
            }
            return
        }

        finalizeAllStreamingState()

        guard let turnFailureMessage else {
            return
        }
        lastErrorMessage = shouldSuppressRuntimeMessageInChat(turnFailureMessage)
            ? nil
            : (userFacingRuntimeMessage(for: turnFailureMessage) ?? turnFailureMessage)
    }

    // Runs after turn completion bookkeeping so review prompting cannot affect runtime state.
    private func scheduleAppReviewPromptAfterSuccessfulRun(threadId: String, turnId: String?) {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            self.appReviewPromptCoordinator.noteSuccessfulRun(
                threadId: threadId,
                turnId: turnId,
                isCurrentThreadVisible: self.activeThreadId == threadId
            )
        }
    }

    private func handleErrorNotification(_ paramsObject: IncomingParamsObject?) {
        if extractTurnID(from: paramsObject) == nil, isHistoricalCompletionEvent(paramsObject) { return }
        if shouldRetryTurnError(from: paramsObject) {
            return
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let paramsErrorObject = paramsObject?["error"]?.objectValue
        let eventErrorObject = eventObject?["error"]?.objectValue
        let nestedEventObject = paramsObject?["event"]?.objectValue
        let errorMessage = firstNonEmptyString([
            firstStringValue(in: paramsObject, keys: ["message"]),
            firstStringValue(in: paramsErrorObject, keys: ["message"]),
            firstStringValue(in: eventObject, keys: ["message"]),
            firstStringValue(in: eventErrorObject, keys: ["message"]),
            firstStringValue(in: nestedEventObject, keys: ["message"]),
        ]) ?? "Server error"
        let shouldSuppressErrorMessage = shouldSuppressRuntimeMessageInChat(errorMessage)
        let userFacingErrorMessage = userFacingRuntimeMessage(for: errorMessage) ?? errorMessage
        let turnId = extractTurnID(from: paramsObject)
        if let threadId = resolveThreadID(from: paramsObject, turnIdHint: turnId) {
            let resolvedTurnID = turnId ?? activeTurnIdByThread[threadId]
            guard !reconcileRepeatedStreamFailure(threadId: threadId, turnId: resolvedTurnID) else { return }
            guard turnTerminalState(for: resolvedTurnID, threadId: threadId) != .stopped else { return }
            let notificationTurnID = trackedCompletionNotificationTurnID(
                threadId: threadId, turnId: resolvedTurnID, paramsObject: paramsObject
            )
            promoteDisplacedActiveTurnIfNeeded(threadId: threadId, completedTurnId: resolvedTurnID)
            let currentActiveTurnID = activeTurnIdByThread[threadId]
            let belongsToOlderFinishedRun = currentActiveTurnID == nil && resolvedTurnID != nil
                && lastRunStartTurnIDByThread[threadId].map { $0 != resolvedTurnID } == true
            let completesCurrentThreadRun = turnCompletionMatchesCurrentThreadRun(
                threadId: threadId, completedTurnId: resolvedTurnID,
                currentActiveTurnId: currentActiveTurnID
            ) && !belongsToOlderFinishedRun
            if completesCurrentThreadRun {
                lastErrorMessage = shouldSuppressErrorMessage ? nil : userFacingErrorMessage
                recordRecoverableStreamFailure(
                    threadId: threadId, turnId: resolvedTurnID, message: errorMessage,
                    errorInfo: paramsErrorObject?["codexErrorInfo"] ?? eventErrorObject?["codexErrorInfo"]
                )
            }
            if !shouldSuppressErrorMessage {
                appendSystemMessage(threadId: threadId, text: "Error: \(userFacingErrorMessage)", turnId: turnId)
            }
            recordTurnTerminalState(
                threadId: threadId, turnId: resolvedTurnID, state: .failed,
                updatesThreadState: completesCurrentThreadRun
            )
            noteTurnFinished(threadId: threadId, turnId: resolvedTurnID)
            markTurnCompleted(threadId: threadId, turnId: resolvedTurnID)
            discardTurnStartWorkspaceCheckpointCopyIfNeeded(turnId: resolvedTurnID)
            if completesCurrentThreadRun {
                markFailedIfUnread(threadId: threadId)
                if let notificationTurnID {
                    notifyRunCompletionIfNeeded(threadId: threadId, turnId: notificationTurnID, result: .failed)
                }
            }
        } else {
            lastErrorMessage = shouldSuppressErrorMessage ? nil : userFacingErrorMessage
            finalizeAllStreamingState()
        }
    }

    private func handleThreadTokenUsageUpdated(_ paramsObject: IncomingParamsObject?) {
        guard let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty else {
            return
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let usageObject = paramsObject?["usage"]?.objectValue
            ?? eventObject?["usage"]?.objectValue
            ?? paramsObject

        guard let usage = extractContextWindowUsage(from: usageObject) else { return }
        contextWindowUsageByThread[threadId] = usage
    }

    // Mirrors the app-server persisted goal state. Goals are thread-scoped state,
    // not timeline items, so this never touches the transcript.
    private func handleThreadGoalUpdated(_ paramsObject: IncomingParamsObject?) {
        guard let goal = CodexThreadGoal(object: paramsObject?["goal"]?.objectValue) else {
            return
        }
        goalByThreadID[goal.threadId] = goal
    }

    private func handleThreadGoalCleared(_ paramsObject: IncomingParamsObject?) {
        guard let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty else {
            return
        }
        goalByThreadID.removeValue(forKey: threadId)
    }

    private func handleThreadStatusChanged(_ paramsObject: IncomingParamsObject?) {
        guard let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty else {
            return
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let nestedEventObject = paramsObject?["event"]?.objectValue
        let statusObject = paramsObject?["status"]?.objectValue
            ?? eventObject?["status"]?.objectValue
            ?? nestedEventObject?["status"]?.objectValue

        let rawStatusType = firstNonEmptyString([
            firstStringValue(in: statusObject, keys: ["type", "statusType", "status_type"]),
            firstStringValue(in: paramsObject, keys: ["status"]),
            firstStringValue(in: eventObject, keys: ["status"]),
            firstStringValue(in: nestedEventObject, keys: ["status"]),
        ]) ?? ""

        let normalizedStatusType = normalizeThreadStatusType(rawStatusType)

        if normalizedStatusType == "active"
            || normalizedStatusType == "running"
            || normalizedStatusType == "processing"
            || normalizedStatusType == "inprogress"
            || normalizedStatusType == "started"
            || normalizedStatusType == "pending" {
            // Replayed status events describe a past moment; a live event or the
            // server turn-state snapshot must confirm running instead.
            if !isReplayedBridgeEvent(paramsObject) {
                markThreadAsRunning(threadId)
            }
            return
        }

        if normalizedStatusType == "idle"
            || normalizedStatusType == "notloaded"
            || normalizedStatusType == "completed"
            || normalizedStatusType == "done"
            || normalizedStatusType == "finished"
            || normalizedStatusType == "stopped"
            || normalizedStatusType == "systemerror" {
            // Keep only the protected fallback alive until a real turn lifecycle event lands.
            if activeTurnIdByThread[threadId] != nil
                || protectedRunningFallbackThreadIDs.contains(threadId)
                || hasStreamingMessage(in: threadId) {
                return
            }

            let activeTurnIdForThread = activeTurnIdByThread[threadId]
            let terminalState = threadTerminalState(from: normalizedStatusType)
            if let terminalState {
                recordTurnTerminalState(
                    threadId: threadId,
                    turnId: activeTurnIdForThread,
                    state: terminalState
                )
                noteTurnFinished(threadId: threadId, turnId: activeTurnIdForThread)
            }
            markTurnCompleted(threadId: threadId, turnId: activeTurnIdForThread)
            clearRunningState(for: threadId)

            if normalizedStatusType.contains("error") {
                markFailedIfUnread(threadId: threadId)
            }
        }
    }

    // Applies remote Desktop archive broadcasts to the local sidebar state.
    private func handleThreadArchiveStateChanged(
        _ paramsObject: IncomingParamsObject?,
        isArchived: Bool
    ) {
        guard let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty else {
            return
        }

        applyRemoteThreadArchiveState(threadId: threadId, isArchived: isArchived)
    }

    // The bridge rebuilt a mirrored thread under new canonical ids (synthetic
    // turn ids became real), so force a canonical history rebuild: a plain sync
    // can early-return for running threads and leave stale synthetic rows behind.
    private func handleThreadReplaced(_ paramsObject: IncomingParamsObject?) {
        guard let threadId = extractThreadID(from: paramsObject), !threadId.isEmpty else {
            return
        }

        projectedTerminalStateByThreadID.removeValue(forKey: threadId)
        pendingCanonicalSourceReplacementThreadIDs.insert(threadId)
        requestImmediateActiveThreadSync(threadId: threadId, forceHistoryRefresh: true)
    }

    // Parses the real terminal outcome so UI can distinguish completion from interruption.
    private func parseTurnTerminalState(
        from paramsObject: IncomingParamsObject?,
        turnFailureMessage: String?
    ) -> CodexTurnTerminalState {
        if turnFailureMessage != nil {
            return .failed
        }

        let eventObject = envelopeEventObject(from: paramsObject)
        let turnObject = paramsObject?["turn"]?.objectValue
        let statusObject = turnObject?["status"]?.objectValue
            ?? paramsObject?["status"]?.objectValue
            ?? eventObject?["status"]?.objectValue

        let rawStatus = firstNonEmptyString([
            firstStringValue(in: turnObject, keys: ["status"]),
            firstStringValue(in: paramsObject, keys: ["status"]),
            firstStringValue(in: eventObject, keys: ["status"]),
            firstStringValue(in: statusObject, keys: ["type", "statusType", "status_type"]),
        ]) ?? ""

        let normalizedStatus = normalizeThreadStatusType(rawStatus)
        if normalizedStatus.contains("cancel")
            || normalizedStatus.contains("abort")
            || normalizedStatus.contains("interrupt")
            || normalizedStatus.contains("stopped") {
            return .stopped
        }
        if normalizedStatus.contains("fail")
            || normalizedStatus.contains("error") {
            return .failed
        }
        return .completed
    }

    private func parseTurnFailureMessage(from paramsObject: IncomingParamsObject?) -> String? {
        let turnObject = paramsObject?["turn"]?.objectValue
        let status = turnObject?["status"]?.stringValue
            ?? paramsObject?["status"]?.stringValue

        guard status == "failed" else {
            return nil
        }

        return turnObject?["error"]?.objectValue?["message"]?.stringValue
            ?? paramsObject?["error"]?.objectValue?["message"]?.stringValue
            ?? paramsObject?["errorMessage"]?.stringValue
            ?? "Turn failed with no details"
    }

}
