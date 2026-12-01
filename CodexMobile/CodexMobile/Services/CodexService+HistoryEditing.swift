// Replaces a prompt at its original Codex turn boundary.
import Foundation

extension CodexService {
    // The caller has already prepared the replacement and its attachments.
    // A failed local send has no server turn to revert.
    func prepareHistoryForEditedMessage(_ message: CodexMessage) async throws {
        let threadID = message.threadId
        let generation = streamRecoveryConnectionGeneration
        guard message.role == .user, message.kind == .chat, !usesOpenCodeRuntime(threadId: threadID),
              let current = messages(for: threadID).first(where: { $0.id == message.id }) else {
            throw unavailableHistoryEdit()
        }
        if current.deliveryState == .failed, current.turnId == nil {
            guard messages(for: threadID).last(where: { $0.role == .user })?.id == current.id else {
                throw unavailableHistoryEdit()
            }
            _ = removeUserMessage(threadId: threadID, messageId: current.id)
            return
        }
        guard let turnID = current.turnId, current.deliveryState == .confirmed,
              !Self.isSyntheticPlaceholderTurnID(turnID), !CodexSyntheticIdentifiers.isProjectedDesktopTurnID(turnID),
              messages(for: threadID).first(where: { $0.turnId == turnID && $0.role == .user })?.id == current.id else {
            throw unavailableHistoryEdit()
        }

        // A private bridge runtime can return a Desktop IPC projection for resume.
        // Its separate app-server is not the writer of that projected conversation.
        _ = try await ensureThreadResumed(threadId: threadID, force: !usesSharedAppServer)
        try validateHistoryEditConnection(threadID, generation: generation)
        guard usesSharedAppServer || !desktopOwnedResumeThreadIDs.contains(threadID) else {
            throw CodexServiceError.invalidInput(String(localized: "This chat is owned by Codex Desktop. Edit it there or connect to its shared app-server."))
        }

        // The runtime accepts revert even during an active turn. Check the
        // owner here as Desktop may have started work since the menu opened.
        let live = try await readThreadTurnStateSnapshot(threadId: threadID)
        try validateHistoryEditConnection(threadID, generation: generation)
        guard live.interruptibleTurnID == nil, !live.hasInterruptibleTurnWithoutID else {
            throw CodexServiceError.invalidInput(String(localized: "Wait for the current response to finish first"))
        }
        let rows = messages(for: threadID)
        guard let boundary = rows.firstIndex(where: { $0.turnId == turnID }),
              rows[boundary...].first(where: { $0.turnId == turnID && $0.role == .user })?.id == current.id else {
            throw unavailableHistoryEdit()
        }
        let discardedRows = rows[boundary...]
        let response: RPCMessage
        do {
            response = try await sendRequest(method: "thread/revert", params: .object([
                "threadId": .string(threadID), "beforeTurnId": .string(turnID),
            ]))
        } catch CodexServiceError.rpcError(let error) where Self.isMissingThreadRevert(error) {
            // Only a definitive method rejection permits a second mutation.
            // Count actual server turns, including turns with no visible chat rows.
            let history = try await fetchLegacyThreadHistoryObject(threadId: threadID)
            try validateHistoryEditConnection(threadID, generation: generation)
            guard history["id"]?.stringValue == threadID,
                  let turns = history["turns"]?.arrayValue,
                  let count = Self.rollbackCount(in: turns, before: turnID) else {
                throw unavailableHistoryEdit()
            }
            response = try await sendRequest(method: "thread/rollback", params: .object([
                "threadId": .string(threadID), "numTurns": .integer(count),
            ]))
        }
        guard generation == streamRecoveryConnectionGeneration, isConnected else { throw CodexServiceError.disconnected }
        guard let result = response.result?.objectValue, result["thread"]?.objectValue?["id"]?.stringValue == threadID else {
            throw CodexServiceError.invalidResponse(String(localized: "Codex did not confirm the history edit."))
        }
        applyHistoryEditBoundary(threadID: threadID, discardedRows: discardedRows, result: result)
    }

    private func validateHistoryEditConnection(_ threadID: String, generation: Int) throws {
        guard isConnected, streamRecoveryConnectionGeneration == generation else { throw CodexServiceError.disconnected }
        guard !threadHasActiveOrRunningTurn(threadID) else {
            throw CodexServiceError.invalidInput(String(localized: "Wait for the current response to finish first"))
        }
    }

    private static func isMissingThreadRevert(_ error: RPCError) -> Bool {
        let detail = error.message.lowercased()
        return error.code == -32601 || (detail.contains("thread/revert")
            && (detail.contains("unknown variant") || detail.contains("unknown method") || detail.contains("method not found")))
    }

    static func rollbackCount(in chronologicalTurns: [JSONValue], before turnID: String) -> Int? {
        guard let index = chronologicalTurns.firstIndex(where: { $0.objectValue?["id"]?.stringValue == turnID }) else { return nil }
        let suffix = chronologicalTurns[index...]
        guard suffix.allSatisfy({ turn in
            guard let obj = turn.objectValue, let id = obj["id"]?.stringValue, !id.isEmpty,
                  !Self.isSyntheticPlaceholderTurnID(id), !CodexSyntheticIdentifiers.isProjectedDesktopTurnID(id) else { return false }
            let status = obj["status"]?.stringValue ?? obj["status"]?.objectValue?["type"]?.stringValue ?? ""
            return !["inprogress", "running", "active"].contains(normalizeThreadStatusType(status))
        }) else { return nil }
        return suffix.count
    }

    private func unavailableHistoryEdit() -> CodexServiceError {
        .invalidInput(String(localized: "Codex could not locate the original turn for this message."))
    }

    private func applyHistoryEditBoundary(threadID: String, discardedRows: ArraySlice<CodexMessage>, result: RPCObject) {
        let removed = Set(discardedRows.compactMap(\.turnId))
        let removedIDs = Set(discardedRows.map(\.id))
        // A page of older messages may have arrived during the RPC. Keep those,
        // and any genuinely new turn, while discarding late rows of reverted turns.
        var retained = messages(for: threadID).filter { row in
            !removedIDs.contains(row.id) && !removed.contains(row.turnId ?? "")
        }
        // Legacy rollback returns retained turns in the response; a selected
        // turn can be the oldest one on screen without being the first on disk.
        if let thread = result["thread"]?.objectValue, thread["turns"]?.arrayValue?.isEmpty == false {
            retained = mergeHistoryMessages(retained, decodeMessagesFromThreadRead(threadId: threadID, threadObject: thread))
        }
        let hadStart = hasAuthoritativeLocalHistoryStart(threadId: threadID)
        let olderCursor = olderThreadHistoryCursorByThreadID[threadID]
        let visibleState = threadTimelineStateByThread[threadID]
        removeThreadTimelineState(for: threadID)
        threadTimelineStateByThread[threadID] = visibleState
        messagesByThread[threadID] = retained
        for id in removed {
            terminalStateByTurnID.removeValue(forKey: id)
            threadIdByTurnID.removeValue(forKey: id)
        }
        latestTurnTerminalStateByThread[threadID] = retained.reversed().compactMap { $0.turnId.flatMap { terminalStateByTurnID[$0] } }.first
        recoverableStreamFailuresByThread.removeValue(forKey: threadID)
        if hadStart {
            markThreadLocalHistoryStartAuthoritative(threadID, clearRemoteCursor: true)
        } else if let cursor = result["turnsBackwardsCursor"] ?? olderCursor {
            updateOlderThreadHistoryCursorFromInitialPage(threadId: threadID, cursor: cursor, isFreshInitialLoad: true)
        }
        if result["turnsBackwardsCursor"] != nil {
            initialTurnsLoadedByThreadID.insert(threadID)
        }
        // A rollout may still contain the now-superseded turns on reconnect.
        defaults.set(true, forKey: macScopedDefaultsKey("codex.historyEdited." + threadID))
        persistTurnTerminalStates()
        persistMessages()
        updateCurrentOutput(for: threadID)
    }
}
