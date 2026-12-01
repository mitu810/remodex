// FILE: CodexService+ThreadCatalog.swift
// Purpose: Handles thread/list catalog fetching, coalescing, pagination, and thread/resume.
// Layer: Service
// Exports: CodexService thread catalog helpers
// Depends on: Foundation, RPCMessage

import Foundation

extension CodexService {
    // Reuses an in-flight thread/list request for matching caps so launch sync and sidebar refresh share one RPC.
    func fetchCoalescedServerThreads(limit: Int) async throws -> ThreadCatalogSnapshot {
        if let existingFetch = threadListFetchTaskByLimit[limit] {
            return try await existingFetch.task.value
        }

        let fetchID = UUID()
        let nameRevision = threadNameRevision
        let task = Task { @MainActor in
            defer {
                if threadListFetchTaskByLimit[limit]?.id == fetchID {
                    threadListFetchTaskByLimit[limit] = nil
                }
            }
            let catalog = try await fetchServerThreadCatalog(limit: limit)
            try Task.checkCancellation()
            return ThreadCatalogSnapshot(
                threads: catalog.threads, nameRevision: nameRevision, deletionScope: catalog.deletionScope
            )
        }
        threadListFetchTaskByLimit[limit] = (id: fetchID, task: task)

        return try await task.value
    }

    func fetchServerThreads(
        limit: Int? = nil,
        archived: Bool = false,
        onPage: ((_ page: [CodexThread], _ accumulatedThreads: [CodexThread]) -> Void)? = nil
    ) async throws -> [CodexThread] {
        try await fetchServerThreadCatalog(limit: limit, archived: archived, onPage: onPage).threads
    }

    private func fetchServerThreadCatalog(
        limit: Int?,
        archived: Bool = false,
        onPage: ((_ page: [CodexThread], _ accumulatedThreads: [CodexThread]) -> Void)? = nil
    ) async throws -> (threads: [CodexThread], deletionScope: String?) {
        var deletionScope: String?
        var allThreads: [CodexThread] = []
        var nextCursor: JSONValue = .null
        var hasRequestedFirstPage = false

        repeat {
            var params: RPCObject = [
                // Avoid the server's narrower default sourceKinds so multi-project history
                // includes threads started from the app-server flow as well.
                "sourceKinds": .array(threadListSourceKinds.map(JSONValue.string)),
                // Desktop's catalog also contains sessions that a rollout scan
                // can temporarily omit. Read the same indexed metadata across providers.
                "useStateDbOnly": .bool(true),
                "modelProviders": .array([]),
                // The app-server defaults to created_at, which can exclude an old thread
                // with recent activity from this capped sidebar window.
                "sortKey": .string("updated_at"),
                "cursor": nextCursor,
            ]
            if let limit {
                params["limit"] = .integer(limit)
            }
            if archived {
                params["archived"] = .bool(true)
            }

            let response = try await sendRequest(
                method: "thread/list",
                params: .object(params),
                timeoutNanoseconds: ThreadListHydrationPolicy.requestTimeoutNanoseconds,
                timeoutMessage: "thread/list timed out while syncing chats."
            )

            guard let resultObject = response.result?.objectValue else {
                throw CodexServiceError.invalidResponse("thread/list response missing payload")
            }

            let page =
                resultObject["data"]?.arrayValue
                ?? resultObject["items"]?.arrayValue
                ?? resultObject["threads"]?.arrayValue
            guard let page else {
                throw CodexServiceError.invalidResponse("thread/list response missing data array")
            }

            let pageScope = normalizedIdentifier(resultObject["remodexCatalogDeletionScope"]?.stringValue)
            if !hasRequestedFirstPage {
                deletionScope = pageScope
            } else if pageScope != deletionScope {
                deletionScope = nil
            }
            let decodedPage = page.compactMap { decodeModel(CodexThread.self, from: $0) }
            allThreads.append(contentsOf: decodedPage)
            onPage?(decodedPage, allThreads)
            nextCursor = nextThreadListCursor(from: resultObject)
            hasRequestedFirstPage = true
        } while shouldContinueThreadListPagination(
            nextCursor: nextCursor,
            limit: limit,
            hasRequestedFirstPage: hasRequestedFirstPage
        )

        return (allThreads, deletionScope)
    }

    // Requests all user-facing thread sources instead of relying on the server default.
    private var threadListSourceKinds: [String] {
        [
            "cli",
            "vscode",
            "appServer",
            "exec",
            "unknown",
        ]
    }

    // Accepts both modern and legacy cursor field names from thread/list responses.
    private func nextThreadListCursor(from resultObject: RPCObject) -> JSONValue {
        if let nextCursor = resultObject["nextCursor"] {
            return nextCursor
        }
        if let nextCursor = resultObject["next_cursor"] {
            return nextCursor
        }
        return .null
    }

    // Paginates until the server reports no cursor or the caller requested a capped page.
    private func shouldContinueThreadListPagination(
        nextCursor: JSONValue,
        limit: Int?,
        hasRequestedFirstPage: Bool
    ) -> Bool {
        guard hasRequestedFirstPage, limit == nil else {
            return false
        }

        switch nextCursor {
        case .null:
            return false
        case let .string(value):
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return true
        }
    }

    @discardableResult
    func ensureThreadResumed(
        threadId: String,
        force: Bool = false,
        preferredProjectPath: String? = nil,
        modelIdentifierOverride: String? = nil,
        accessConfigurationOverride: RuntimeAccessConfiguration? = nil
    ) async throws -> CodexThread? {
        guard !threadId.isEmpty else {
            return nil
        }

        if force {
            forcedResumeEscalationThreadIDs.insert(threadId)
        }
        if !force, resumedThreadIDs.contains(threadId) {
            return thread(for: threadId)
        }
        let requestedSignature = CodexThreadResumeRequestSignature(
            projectPath: CodexThreadStartProjectBinding.normalizedProjectPath(preferredProjectPath)
                ?? currentAuthoritativeProjectPath(for: threadId),
            modelIdentifier: modelIdentifierOverride ?? (thread(for: threadId)?.runtimeProvider == .opencode
                ? thread(for: threadId)?.model
                : runtimeModelIdentifierForTurn(threadId: threadId)),
            accessConfiguration: accessConfigurationOverride ?? runtimeAccessConfiguration()
        )
        let refreshGeneration = currentPerThreadRefreshGeneration(for: threadId)
        if let existingTask = threadResumeTaskByThreadID[threadId] {
            if threadResumeRequestSignatureByThreadID[threadId] == requestedSignature {
                return try await existingTask.value
            }

            _ = try await existingTask.value
            return try await ensureThreadResumed(
                threadId: threadId,
                force: force,
                preferredProjectPath: preferredProjectPath,
                modelIdentifierOverride: modelIdentifierOverride,
                accessConfigurationOverride: accessConfigurationOverride
            )
        }

        let task = Task<CodexThread?, Error> { @MainActor in
            defer {
                // Ignore stale refreshes so an older task cannot clear newer state.
                if isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) {
                    threadResumeTaskByThreadID.removeValue(forKey: threadId)
                    threadResumeRequestSignatureByThreadID.removeValue(forKey: threadId)
                    forcedResumeEscalationThreadIDs.remove(threadId)
                }
            }

            var params: RPCObject = [
                "threadId": .string(threadId),
            ]
            let isOpenCodeThread = usesOpenCodeRuntime(threadId: threadId)
            let sharedResume = usesSharedAppServer && !isOpenCodeThread
            let inheritsAccess = isOpenCodeThread || (sharedResume && accessConfigurationOverride == nil)
            let resolvedProjectPath = requestedSignature.projectPath
            if let workingDirectory = resolvedProjectPath, !sharedResume || preferredProjectPath != nil {
                params["cwd"] = .string(workingDirectory)
            }
            if let modelIdentifier = requestedSignature.modelIdentifier, !sharedResume || modelIdentifierOverride != nil {
                params["model"] = .string(modelIdentifier)
            }
            if supportsTurnPagination {
                params["excludeTurns"] = .bool(true)
            }
            var didRequestExcludedTurns = params["excludeTurns"] != nil
            let response: RPCMessage
            do {
                response = inheritsAccess
                    ? try await sendRequest(method: "thread/resume", params: .object(params))
                    : try await sendRequestWithSandboxFallback(
                        method: "thread/resume",
                        baseParams: params,
                        accessConfiguration: requestedSignature.accessConfiguration
                    )
            } catch {
                guard didRequestExcludedTurns, consumeUnsupportedTurnPagination(error) else {
                    throw error
                }

                params.removeValue(forKey: "excludeTurns")
                didRequestExcludedTurns = false
                response = inheritsAccess
                    ? try await sendRequest(method: "thread/resume", params: .object(params))
                    : try await sendRequestWithSandboxFallback(
                        method: "thread/resume",
                        baseParams: params,
                        accessConfiguration: requestedSignature.accessConfiguration
                    )
            }
            if !inheritsAccess {
                try validateAppliedAccessConfiguration(
                    in: response,
                    expected: requestedSignature.accessConfiguration,
                    context: "thread/resume"
                )
            }
            guard !Task.isCancelled,
                  isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                throw CancellationError()
            }

            guard let resultObject = response.result?.objectValue else {
                resumedThreadIDs.insert(threadId)
                return nil
            }

            if resultObject["remodexDesktopIpcMirror"]?.boolValue == true {
                desktopOwnedResumeThreadIDs.insert(threadId)
            } else {
                desktopOwnedResumeThreadIDs.remove(threadId)
            }
            var resumedThread: CodexThread?
            var didReceiveEmbeddedHistory = false
            if let threadValue = resultObject["thread"],
               var decodedThread = decodeModel(CodexThread.self, from: threadValue) {
                decodedThread.syncState = .live
                upsertThread(decodedThread, treatAsServerState: true)
                resumedThread = decodedThread

                if let threadObject = threadValue.objectValue {
                    if didRequestExcludedTurns,
                       threadObject["turns"]?.arrayValue?.isEmpty == false {
                        markTurnPaginationUnsupportedForCurrentRuntime()
                        didRequestExcludedTurns = false
                    }
                    let historyMessages = decodeMessagesFromThreadRead(threadId: threadId, threadObject: threadObject)
                    registerSubagentThreads(from: historyMessages, parentThreadId: threadId)
                    if !historyMessages.isEmpty {
                        didReceiveEmbeddedHistory = true
                        initialTurnsLoadedByThreadID.insert(threadId)
                        updateThreadTimelineProjectionForEmbeddedHistory(
                            threadId: threadId,
                            decodedMessageCount: historyMessages.count
                        )
                        let existingMessages = messagesByThread[threadId] ?? []
                        let activeThreadIDs = Set(activeTurnIdByThread.keys)
                        let activeTurnIDs = Set(activeTurnIdByThread.values)
                        let runningIDs = runningThreadIDs
                        let usedRecentWindow = threadHasActiveOrRunningTurn(threadId)
                            && Self.shouldPreferRecentHistoryWindow(
                                existingCount: existingMessages.count,
                                historyCount: historyMessages.count
                            )
                        if !usedRecentWindow {
                            markThreadLocalHistoryStartAuthoritative(threadId, clearRemoteCursor: true)
                        }
                        if usedRecentWindow {
                            markThreadNeedingCanonicalHistoryReconcile(threadId)
                        }
                        let merged = try await mergeHistoryMessagesOffMainActor(
                            existing: existingMessages,
                            history: historyMessages,
                            activeThreadIDs: activeThreadIDs,
                            activeTurnIDs: activeTurnIDs,
                            runningThreadIDs: runningIDs,
                            preferRecentWindow: usedRecentWindow
                        )
                        guard !Task.isCancelled,
                              isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                            throw CancellationError()
                        }
                        let shouldForceMerge = force || forcedResumeEscalationThreadIDs.contains(threadId)
                        // Forced resumes are used when reopening a running thread, so merge the
                        // latest snapshot even mid-run and let mergeHistoryMessages preserve
                        // existing streaming rows instead of waiting for the final block.
                        if (shouldForceMerge || !threadHasActiveOrRunningTurn(threadId) || existingMessages.isEmpty)
                            && merged != existingMessages {
                            messagesByThread[threadId] = merged
                            persistMessages()
                            updateCurrentOutput(for: threadId)
                        }
                        if usedRecentWindow, !threadHasActiveOrRunningTurn(threadId) {
                            scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)
                        } else if !threadHasActiveOrRunningTurn(threadId) {
                            markThreadCanonicalHistoryReconciled(threadId)
                        }
                    }
                }
            } else if let index = threadIndex(for: threadId) {
                threads[index].syncState = .live
            }

            guard !Task.isCancelled,
                  isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                throw CancellationError()
            }
            if !didRequestExcludedTurns || didReceiveEmbeddedHistory {
                hydratedThreadIDs.insert(threadId)
                if !supportsTurnPagination {
                    initialTurnsLoadedByThreadID.insert(threadId)
                }
            }
            resumedThreadIDs.insert(threadId)
            return resumedThread
        }

        threadResumeTaskByThreadID[threadId] = task
        threadResumeRequestSignatureByThreadID[threadId] = requestedSignature
        return try await task.value
    }

}
