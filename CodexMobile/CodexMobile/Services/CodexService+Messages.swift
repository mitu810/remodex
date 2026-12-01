// FILE: CodexService+Messages.swift
// Purpose: Owns per-thread message timelines, streaming merge logic, and persistence.
// Layer: Service
// Exports: CodexService message APIs
// Depends on: CodexMessage, JSONValue

import Foundation
import UIKit

private enum CanonicalHistoryReconcileRetryPolicy {
    static let initialDelayNanoseconds: UInt64 = 1_500_000_000
    static let maximumDelayNanoseconds: UInt64 = 60_000_000_000

    // Giant histories can take tens of seconds per attempt. Exponential spacing
    // keeps recovery persistent without hammering the bridge forever.
    static func delayNanoseconds(forAttempt attempt: Int) -> UInt64 {
        var delay = initialDelayNanoseconds
        for _ in 1..<max(1, min(attempt, 7)) {
            delay = min(delay * 2, maximumDelayNanoseconds)
        }
        return delay
    }
}

enum StreamingDeltaCoalescingPolicy {
    // Show the first system row quickly so the user sees immediate progress.
    static let initialFlushDelayNanoseconds: UInt64 = 16_000_000
    // System rows often parse markdown/tool summaries; a slightly slower cadence keeps
    // them readable without invalidating the timeline on every transport chunk.
    static let flushDelayNanoseconds: UInt64 = 50_000_000
    // Assistant prose gets one quick first paint, then a calmer cadence once text is visible.
    static let assistantInitialFlushDelayNanoseconds: UInt64 = 50_000_000
    static let assistantStreamingFlushDelayNanoseconds: UInt64 = 80_000_000
    static let assistantLargeStreamingFlushDelayNanoseconds: UInt64 = 100_000_000
    static let assistantLargePendingDeltaByteCount = 12_000
    static let assistantLargeVisibleTextByteCount = 32_000
    // System/tool rows still rebuild heavier timeline content; back them off while
    // gestures/typing own the main thread. Assistant prose uses a lighter fast path.
    static let interactionFlushDelayNanoseconds: UInt64 = 250_000_000
}

enum MessageTextProcessingPolicy {
    static let largeTextByteLimit = 64_000
}

private enum DesktopMirroredRunningPolicy {
    static let staleSnapshotGraceCount = 3
    static let recentActivityGraceInterval: TimeInterval = 20
    // A snapshot that positively closes the tracked turn outranks the stale
    // budget: only genuinely fresh mirror traffic may override it. Mirror
    // heartbeats arrive every ~5s while a run streams, so two missed beats
    // mean the run really ended and a lost turn/completed stops lingering.
    static let closingSnapshotActivityGraceInterval: TimeInterval = 10
}

extension Array where Element == CodexMessage {
    func messageIndexByID() -> [String: Int] {
        var result: [String: Int] = [:]
        result.reserveCapacity(count)
        for (index, message) in enumerated() {
            result[message.id] = index
        }
        return result
    }

    /// Sorts by `orderIndex`, but only when the array isn't already ordered.
    /// Streaming text deltas and monotonic appends leave `orderIndex` ordered, so
    /// the common per-flush case is an O(n) check instead of an O(n log n) sort.
    /// Result is identical to `sort { $0.orderIndex < $1.orderIndex }` (orderIndex
    /// is unique, so there are no ties whose relative order could differ).
    mutating func sortByOrderIndexIfNeeded() {
        guard count > 1 else { return }
        var isOrdered = true
        for index in 1..<count where self[index].orderIndex < self[index - 1].orderIndex {
            isOrdered = false
            break
        }
        guard !isOrdered else { return }
        sort { $0.orderIndex < $1.orderIndex }
    }
}

extension CodexService {
    enum ThreadHistoryLoadOutcome: Equatable {
        case alreadyHydrated
        case notMaterialized
        case skippedForRunningThread
        case loadedCanonicalHistory
        case loadedRecentWindow
        case loadedPaginatedWindow
        case loadedProvisionalPaginatedWindow
        case deferredAfterTimeout
        case deferredAfterEmptyPage
        case deferredAfterUnavailablePage

        var didCompleteCanonicalReconcile: Bool {
            self == .loadedCanonicalHistory
        }

        var needsCanonicalRetry: Bool {
            self == .loadedRecentWindow
                || self == .loadedProvisionalPaginatedWindow
                || self == .skippedForRunningThread
                || self == .deferredAfterTimeout
                || self == .deferredAfterEmptyPage
                || self == .deferredAfterUnavailablePage
        }
    }

    enum ThreadDisplayPhase: Equatable {
        case loading
        case empty
        case ready
    }

    // Returns the full persisted timeline for a single thread.
    func messages(for threadId: String) -> [CodexMessage] {
        messagesByThread[threadId] ?? []
    }

    // Centralizes first-open display state so reconnect jitter does not bounce
    // an existing chat between loading and the empty placeholder.
    func threadDisplayPhase(threadId: String) -> ThreadDisplayPhase {
        threadDisplayPhase(
            threadId: threadId,
            hasVisibleMessages: !messages(for: threadId).isEmpty,
            isThreadRunning: threadHasActiveOrRunningTurn(threadId)
        )
    }

    // Variant for active SwiftUI views that already hold a per-thread render snapshot.
    // It avoids subscribing that view to the global messagesByThread dictionary.
    func threadDisplayPhase(
        threadId: String,
        hasVisibleMessages: Bool,
        isThreadRunning: Bool
    ) -> ThreadDisplayPhase {
        if hasVisibleMessages || isThreadRunning {
            return .ready
        }

        if loadingThreadIDs.contains(threadId) {
            return .loading
        }

        let shouldShowBlankComposer = shouldShowImmediateEmptyPlaceholder(
            threadId: threadId,
            hasVisibleMessages: hasVisibleMessages,
            isThreadRunning: isThreadRunning
        )
        if supportsTurnPagination,
           !initialTurnsLoadedByThreadID.contains(threadId),
           !shouldShowBlankComposer {
            return .loading
        }

        if shouldSkipInitialDisplayHydration(
            threadId: threadId,
            hasVisibleMessages: hasVisibleMessages,
            isThreadRunning: isThreadRunning
        ) || shouldShowBlankComposer {
            return .empty
        }

        if !hydratedThreadIDs.contains(threadId) {
            return .loading
        }

        return .empty
    }

    // Treats placeholder-only chats as intentionally blank so the UI does not flash
    // a loading state before the thread-open preparation path can confirm the skip.
    func shouldShowImmediateEmptyPlaceholder(threadId: String) -> Bool {
        shouldShowImmediateEmptyPlaceholder(
            threadId: threadId,
            hasVisibleMessages: !messages(for: threadId).isEmpty,
            isThreadRunning: threadHasActiveOrRunningTurn(threadId)
        )
    }

    func shouldShowImmediateEmptyPlaceholder(
        threadId: String,
        hasVisibleMessages: Bool,
        isThreadRunning: Bool
    ) -> Bool {
        guard !isThreadRunning,
              !hasVisibleMessages,
              let thread = thread(for: threadId),
              thread.syncState == .live else {
            return false
        }

        let preview = thread.preview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard preview.isEmpty else {
            return false
        }

        // Keep a brand-new blank chat on the empty composer even if a hydration
        // race briefly toggled the thread into a loading state behind the scenes.
        return thread.displayTitle == CodexThread.defaultDisplayTitle
    }

    // An empty page is only a recovery signal when local metadata proves that
    // content should exist. A never-prompted thread may have a custom title, so
    // the title itself must not turn its legitimate empty page into a retry loop.
    func shouldDeferEmptyThreadHistoryPage(
        threadId: String,
        loadedViaPagination: Bool
    ) -> Bool {
        let hasPendingSourceReplacement = pendingCanonicalSourceReplacementThreadIDs.contains(threadId)
        guard loadedViaPagination || hasPendingSourceReplacement else {
            return false
        }

        if hasPendingSourceReplacement || messagesByThread[threadId]?.isEmpty == false {
            return true
        }

        let preview = (thread(for: threadId)?.preview ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !preview.isEmpty
    }

    // Returns a lightweight per-thread revision token for any message timeline mutation.
    func messageRevision(for threadId: String) -> Int {
        messageRevisionByThread[threadId] ?? 0
    }

    // Returns the service-owned timeline state for a single thread.
    func timelineState(for threadId: String) -> ThreadTimelineState {
        if let existing = threadTimelineStateByThread[threadId] {
            return existing
        }

        let state = ThreadTimelineState(threadID: threadId)
        threadTimelineStateByThread[threadId] = state
        // The first materialization must not be starved by an open catch-up burst:
        // build from whatever is already cached so a reopened chat paints instantly
        // instead of showing "Loading chat" until the burst flushes. The flush still
        // rebuilds unconditionally once replay settles.
        refreshThreadTimelineState(for: threadId, ignoringCatchUpBurstSuppression: true)
        return state
    }

    // Prunes service-owned render caches so removed/archived threads do not keep stale snapshots alive.
    func removeThreadTimelineState(for threadId: String) {
        threadTimelineStateByThread.removeValue(forKey: threadId)
        stoppedTurnIDsByThread.removeValue(forKey: threadId)
        projectedTerminalStateByThreadID.removeValue(forKey: threadId)
        messageIndexCacheByThread.removeValue(forKey: threadId)
        latestAssistantOutputByThread.removeValue(forKey: threadId)
        latestAssistantMessageIDByThread.removeValue(forKey: threadId)
        latestRepoAffectingMessageSignalByThread.removeValue(forKey: threadId)
        assistantRevertStateCacheByThread.removeValue(forKey: threadId)
        cancelPendingStreamingDeltaFlushes(for: threadId)
        threadsPendingCompletionHaptic.remove(threadId)
        threadsNeedingCanonicalHistoryReconcile.remove(threadId)
        pendingCanonicalSourceReplacementThreadIDs.remove(threadId)
        pendingReconnectRunContinuityThreadIDs.remove(threadId)
        displacedActiveTurnIDsByThread.removeValue(forKey: threadId)
        supersededTurnIDsByIDLessRunByThread.removeValue(forKey: threadId)
        provisionalIDLessTurnIDByThread.removeValue(forKey: threadId)
        runStartGenerationByThread.removeValue(forKey: threadId)
        recoverableStreamFailuresByThread.removeValue(forKey: threadId)
        lastRunStartTurnIDByThread.removeValue(forKey: threadId)
        provisionalPaginatedHistoryThreadIDs.remove(threadId)
        threadsWithSatisfiedDeferredHistoryHydration.remove(threadId)
        olderThreadHistoryCursorByThreadID.removeValue(forKey: threadId)
        exhaustedOlderThreadHistoryCursorByThreadID.removeValue(forKey: threadId)
        loadingOlderThreadHistoryIDs.remove(threadId)
        threadTimelineProjectionLimitByThreadID.removeValue(forKey: threadId)
        initialTurnsLoadedByThreadID.remove(threadId)
        threadsWithAuthoritativeLocalHistoryStart.remove(threadId)
        olderHistoryLoadErrorByThreadID.removeValue(forKey: threadId)
        persistThreadHistoryPaginationState()
        canonicalHistoryReconcileTaskByThreadID[threadId]?.cancel()
        canonicalHistoryReconcileTaskByThreadID.removeValue(forKey: threadId)
        canonicalHistoryReconcileRetryTaskByThreadID[threadId]?.cancel()
        canonicalHistoryReconcileRetryTaskByThreadID.removeValue(forKey: threadId)
        canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
        timelineCatchUpFlushTaskByThreadID[threadId]?.cancel()
        timelineCatchUpFlushTaskByThreadID.removeValue(forKey: threadId)
        timelineCatchUpBurstThreadIDs.remove(threadId)
        replayCatchUpBurstThreadIDs.remove(threadId)
        cancelPerThreadRefreshWork(for: threadId)
    }

    // Clears every service-owned timeline cache during global teardown.
    func removeAllThreadTimelineState(preserveRunLifecycle: Bool = false) {
        threadTimelineStateByThread.removeAll()
        stoppedTurnIDsByThread.removeAll()
        projectedTerminalStateByThreadID.removeAll()
        messageIndexCacheByThread.removeAll()
        latestAssistantOutputByThread.removeAll()
        latestAssistantMessageIDByThread.removeAll()
        latestRepoAffectingMessageSignalByThread.removeAll()
        assistantRevertStateCacheByThread.removeAll()
        cancelAllPendingStreamingDeltaFlushes()
        threadsNeedingCanonicalHistoryReconcile.removeAll()
        pendingCanonicalSourceReplacementThreadIDs.removeAll()
        if !preserveRunLifecycle {
            pendingReconnectRunContinuityThreadIDs.removeAll()
            displacedActiveTurnIDsByThread.removeAll()
            supersededTurnIDsByIDLessRunByThread.removeAll()
            provisionalIDLessTurnIDByThread.removeAll()
            runStartGenerationByThread.removeAll()
            recoverableStreamFailuresByThread.removeAll()
            lastRunStartTurnIDByThread.removeAll()
        }
        provisionalPaginatedHistoryThreadIDs.removeAll()
        threadsWithSatisfiedDeferredHistoryHydration.removeAll()
        olderThreadHistoryCursorByThreadID.removeAll()
        exhaustedOlderThreadHistoryCursorByThreadID.removeAll()
        loadingOlderThreadHistoryIDs.removeAll()
        threadTimelineProjectionLimitByThreadID.removeAll()
        initialTurnsLoadedByThreadID.removeAll()
        threadsWithAuthoritativeLocalHistoryStart.removeAll()
        olderHistoryLoadErrorByThreadID.removeAll()
        persistThreadHistoryPaginationState()
        canonicalHistoryReconcileTaskByThreadID.values.forEach { $0.cancel() }
        canonicalHistoryReconcileTaskByThreadID.removeAll()
        canonicalHistoryReconcileRetryTaskByThreadID.values.forEach { $0.cancel() }
        canonicalHistoryReconcileRetryTaskByThreadID.removeAll()
        canonicalHistoryReconcileRetryAttemptByThreadID.removeAll()
        timelineCatchUpFlushTaskByThreadID.values.forEach { $0.cancel() }
        timelineCatchUpFlushTaskByThreadID.removeAll()
        timelineCatchUpBurstThreadIDs.removeAll()
        replayCatchUpBurstThreadIDs.removeAll()
        cancelAllPerThreadRefreshWork()
    }

    // Refreshes the derived output cache and bumps the thread timeline revision.
    func updateCurrentOutput(for threadId: String) {
        noteMessagesChanged(for: threadId)

        // During a replay burst every replayed event lands here through its append
        // path; the O(messages) latest-output scan and the snapshot rebuild are
        // deferred to the single settle in finishTimelineCatchUpBurst. Live-mirror
        // micro-bursts stay on this path (only the reducer rebuild below defers)
        // so mirrored text keeps streaming into the visible output.
        if replayCatchUpBurstThreadIDs.contains(threadId) {
            return
        }

        let latestAssistantText = syncLatestAssistantOutputCache(for: threadId)
        refreshThreadTimelineState(for: threadId)

        guard activeThreadId == threadId else {
            return
        }

        currentOutput = latestAssistantText
    }

    // Fast-paths plain assistant text streaming so one delta does not rebuild every derived row cache.
    // Falls back to the full projection path whenever the visible snapshot shape changed underneath us.
    func updateStreamingAssistantOutput(for threadId: String, messageId: String, rawMessageIndex: Int? = nil) {
        noteMessagesChanged(for: threadId)

        // During a replay burst nothing may touch the visible snapshot: both the
        // O(messages) latest-output scan and the fast-path snapshot patch below are
        // deferred to the single settle in finishTimelineCatchUpBurst. (The raw
        // message data is already updated by the caller; replay dedup is covered by
        // the reducer at projection time.) Live-mirror micro-bursts deliberately
        // skip this gate: the fast-path patch is what keeps mirrored assistant
        // text streaming instead of materializing as one block at settle.
        if replayCatchUpBurstThreadIDs.contains(threadId) {
            return
        }

        // Keep the visible output anchored to the latest assistant bubble, even if a late
        // delta updates an older item inside the same turn.
        let latestAssistantText = syncLatestAssistantOutputCache(for: threadId)
        if activeThreadId == threadId {
            currentOutput = latestAssistantText
        }

        guard let state = threadTimelineStateByThread[threadId],
              let rawMessages = messagesByThread[threadId],
              let updatedMessageIndex = resolvedMessageIndex(
                  threadId: threadId,
                  messageId: messageId,
                  preferredIndex: rawMessageIndex,
                  in: rawMessages
              ),
              rawMessages.indices.contains(updatedMessageIndex),
              rawMessages[updatedMessageIndex].id == messageId,
              let projectedIndex = state.renderSnapshot.messageIndexByID[messageId],
              state.renderSnapshot.messages.indices.contains(projectedIndex),
              state.renderSnapshot.messages[projectedIndex].id == messageId else {
            refreshThreadTimelineState(for: threadId)
            return
        }
        let updatedMessage = rawMessages[updatedMessageIndex]
        if updatedMessage.role == .assistant,
           let terminalMessageId = assistantReplayTargetMessageId(
               in: rawMessages,
               threadId: threadId,
               turnId: updatedMessage.turnId,
               itemId: updatedMessage.itemId,
               text: updatedMessage.text,
               excludingMessageID: messageId
           ) {
            var nextRawMessages = rawMessages
            nextRawMessages.remove(at: updatedMessageIndex)
            messagesByThread[threadId] = nextRawMessages
            removeAssistantStreamingLookups(messageId: messageId)
            if let turnId = updatedMessage.turnId {
                noteAssistantMessage(threadId: threadId, turnId: turnId, assistantMessageId: terminalMessageId)
            }
            persistMessages()
            updateCurrentOutput(for: threadId)
            return
        }

        let revision = messageRevisionByThread[threadId] ?? 0
        var projectedMessages = state.renderSnapshot.messages
        projectedMessages[projectedIndex] = updatedMessage

        state.messages = rawMessages
        state.messageRevision = revision
        state.renderSnapshot = TurnTimelineRenderSnapshot(
            threadID: threadId,
            messages: projectedMessages,
            messageIndexByID: state.renderSnapshot.messageIndexByID,
            planMatchingMessages: state.renderSnapshot.planMatchingMessages,
            timelineChangeToken: revision,
            activeTurnID: state.renderSnapshot.activeTurnID,
            isThreadRunning: state.renderSnapshot.isThreadRunning,
            runStartGeneration: state.renderSnapshot.runStartGeneration,
            latestTurnTerminalState: state.renderSnapshot.latestTurnTerminalState,
            completedTurnIDs: state.renderSnapshot.completedTurnIDs,
            stoppedTurnIDs: state.renderSnapshot.stoppedTurnIDs,
            assistantRevertStatesByMessageID: state.renderSnapshot.assistantRevertStatesByMessageID,
            repoRefreshSignal: state.renderSnapshot.repoRefreshSignal,
            hasOlderHistory: state.renderSnapshot.hasOlderHistory,
            hasRemoteOlderHistory: state.renderSnapshot.hasRemoteOlderHistory,
            hasLocallyProjectedOlderHistory: state.renderSnapshot.hasLocallyProjectedOlderHistory,
            usesPaginatedHistory: state.renderSnapshot.usesPaginatedHistory,
            isLoadingOlderHistory: state.renderSnapshot.isLoadingOlderHistory,
            initialTurnsLoaded: state.renderSnapshot.initialTurnsLoaded,
            olderHistoryLoadErrorMessage: state.renderSnapshot.olderHistoryLoadErrorMessage
        )
    }

    // Patches an already-projected streaming system row without rerunning the reducer.
    func updateStreamingSystemOutput(for threadId: String, messageId: String, rawMessageIndex: Int? = nil) {
        noteMessagesChanged(for: threadId)

        // Mirror of updateStreamingAssistantOutput: during a replay burst the
        // snapshot settles once at flush, so the fast-path patch must not run.
        // Live-mirror micro-bursts keep streaming through this fast path.
        if replayCatchUpBurstThreadIDs.contains(threadId) {
            return
        }

        if activeThreadId == threadId {
            currentOutput = latestAssistantOutputByThread[threadId] ?? syncLatestAssistantOutputCache(for: threadId)
        }

        guard let state = threadTimelineStateByThread[threadId],
              let rawMessages = messagesByThread[threadId],
              let updatedMessageIndex = resolvedMessageIndex(
                  threadId: threadId,
                  messageId: messageId,
                  preferredIndex: rawMessageIndex,
                  in: rawMessages
              ),
              rawMessages.indices.contains(updatedMessageIndex),
              rawMessages[updatedMessageIndex].id == messageId,
              let projectedIndex = state.renderSnapshot.messageIndexByID[messageId],
              state.renderSnapshot.messages.indices.contains(projectedIndex),
              state.renderSnapshot.messages[projectedIndex].id == messageId else {
            refreshThreadTimelineState(for: threadId)
            return
        }

        let revision = messageRevisionByThread[threadId] ?? 0
        var projectedMessages = state.renderSnapshot.messages
        projectedMessages[projectedIndex] = rawMessages[updatedMessageIndex]

        state.messages = rawMessages
        state.messageRevision = revision
        state.renderSnapshot = TurnTimelineRenderSnapshot(
            threadID: threadId,
            messages: projectedMessages,
            messageIndexByID: state.renderSnapshot.messageIndexByID,
            planMatchingMessages: state.renderSnapshot.planMatchingMessages,
            timelineChangeToken: revision,
            activeTurnID: state.renderSnapshot.activeTurnID,
            isThreadRunning: state.renderSnapshot.isThreadRunning,
            runStartGeneration: state.renderSnapshot.runStartGeneration,
            latestTurnTerminalState: state.renderSnapshot.latestTurnTerminalState,
            completedTurnIDs: state.renderSnapshot.completedTurnIDs,
            stoppedTurnIDs: state.renderSnapshot.stoppedTurnIDs,
            assistantRevertStatesByMessageID: state.renderSnapshot.assistantRevertStatesByMessageID,
            repoRefreshSignal: state.renderSnapshot.repoRefreshSignal,
            hasOlderHistory: state.renderSnapshot.hasOlderHistory,
            hasRemoteOlderHistory: state.renderSnapshot.hasRemoteOlderHistory,
            hasLocallyProjectedOlderHistory: state.renderSnapshot.hasLocallyProjectedOlderHistory,
            usesPaginatedHistory: state.renderSnapshot.usesPaginatedHistory,
            isLoadingOlderHistory: state.renderSnapshot.isLoadingOlderHistory,
            initialTurnsLoaded: state.renderSnapshot.initialTurnsLoaded,
            olderHistoryLoadErrorMessage: state.renderSnapshot.olderHistoryLoadErrorMessage
        )
    }

    // Returns the currently running turn id for a specific thread, if any.
    func activeTurnID(for threadId: String) -> String? {
        activeTurnIdByThread[threadId]
    }

    // Updates the per-thread active turn mapping and refreshes dependent repo/timeline state.
    func setActiveTurnID(_ turnId: String?, for threadId: String) {
        if let turnId, !turnId.isEmpty {
            activeTurnIdByThread[threadId] = turnId
        } else {
            activeTurnIdByThread.removeValue(forKey: threadId)
        }
        refreshBusyRepoRootsAndDependentTimelineStates()
        refreshThreadTimelineState(for: threadId)
    }

    // Toggles the fallback running marker for pre-turn activity while keeping repo-busy state in sync.
    func setProtectedRunningFallback(_ isActive: Bool, for threadId: String) {
        if isActive {
            protectedRunningFallbackThreadIDs.insert(threadId)
        } else {
            protectedRunningFallbackThreadIDs.remove(threadId)
        }
        refreshBusyRepoRootsAndDependentTimelineStates()
        refreshThreadTimelineState(for: threadId)
    }

    // Marks a rollout-mirrored run for extra thread/resume catch-up until a real
    // assistant delta arrives or the turn completes.
    func markMirroredRunningCatchupNeeded(for threadId: String) {
        mirroredRunningCatchupThreadIDs.insert(threadId)
        lastMirroredRunningCatchupAtByThread.removeValue(forKey: threadId)
    }

    // Stops extra catch-up polling once a live assistant stream exists or the run ends.
    func clearMirroredRunningCatchupNeeded(for threadId: String) {
        mirroredRunningCatchupThreadIDs.remove(threadId)
        lastMirroredRunningCatchupAtByThread.removeValue(forKey: threadId)
    }

    // Keeps desktop-origin rollout runs authoritative across short stale server snapshots.
    func markDesktopMirroredRunning(for threadId: String) {
        desktopMirroredRunningThreadIDs.insert(threadId)
        desktopMirroredRunningStaleSnapshotCountsByThread[threadId] = 0
        desktopMirroredRunningLastActivityAtByThread[threadId] = Date()
    }

    func isDesktopMirroredRunning(_ threadId: String) -> Bool {
        desktopMirroredRunningThreadIDs.contains(threadId)
    }

    func noteDesktopMirroredRunningActivity(for threadId: String) {
        guard desktopMirroredRunningThreadIDs.contains(threadId) else {
            return
        }

        desktopMirroredRunningStaleSnapshotCountsByThread[threadId] = 0
        desktopMirroredRunningLastActivityAtByThread[threadId] = Date()
    }

    func shouldPreserveDesktopMirroredRunningAfterStaleSnapshot(
        for threadId: String,
        snapshotClosesTrackedTurn: Bool = false
    ) -> Bool {
        guard desktopMirroredRunningThreadIDs.contains(threadId) else {
            return false
        }

        let staleCount = desktopMirroredRunningStaleSnapshotCountsByThread[threadId] ?? 0
        let lastActivityAt = desktopMirroredRunningLastActivityAtByThread[threadId] ?? Date()
        let sinceLastActivity = Date().timeIntervalSince(lastActivityAt)
        let preserves: Bool
        if snapshotClosesTrackedTurn {
            // Positive closure evidence gets only the short activity grace, so
            // a missed turn/completed lingers for seconds, not the full window.
            preserves = sinceLastActivity
                <= DesktopMirroredRunningPolicy.closingSnapshotActivityGraceInterval
        } else {
            preserves = staleCount < DesktopMirroredRunningPolicy.staleSnapshotGraceCount
                || sinceLastActivity <= DesktopMirroredRunningPolicy.recentActivityGraceInterval
        }
        guard preserves else {
            desktopMirroredRunningThreadIDs.remove(threadId)
            desktopMirroredRunningStaleSnapshotCountsByThread.removeValue(forKey: threadId)
            desktopMirroredRunningLastActivityAtByThread.removeValue(forKey: threadId)
            return false
        }

        desktopMirroredRunningStaleSnapshotCountsByThread[threadId] = staleCount + 1
        return true
    }

    // Clears running/fallback flags together when a thread finishes or disappears.
    func clearRunningState(for threadId: String) {
        runningThreadIDs.remove(threadId)
        protectedRunningFallbackThreadIDs.remove(threadId)
        pendingReconnectRunContinuityThreadIDs.remove(threadId)
        displacedActiveTurnIDsByThread.removeValue(forKey: threadId)
        supersededTurnIDsByIDLessRunByThread.removeValue(forKey: threadId)
        provisionalIDLessTurnIDByThread.removeValue(forKey: threadId)
        desktopMirroredRunningThreadIDs.remove(threadId)
        desktopMirroredRunningStaleSnapshotCountsByThread.removeValue(forKey: threadId)
        desktopMirroredRunningLastActivityAtByThread.removeValue(forKey: threadId)
        clearMirroredRunningCatchupNeeded(for: threadId)
        refreshBusyRepoRootsAndDependentTimelineStates()
        refreshThreadTimelineState(for: threadId)
        scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)
    }

    // Clears every running marker during disconnect/cleanup so stale repo-busy state cannot leak.
    func clearAllRunningState() {
        runningThreadIDs.removeAll()
        protectedRunningFallbackThreadIDs.removeAll()
        displacedActiveTurnIDsByThread.removeAll()
        supersededTurnIDsByIDLessRunByThread.removeAll()
        provisionalIDLessTurnIDByThread.removeAll()
        desktopMirroredRunningThreadIDs.removeAll()
        desktopMirroredRunningStaleSnapshotCountsByThread.removeAll()
        desktopMirroredRunningLastActivityAtByThread.removeAll()
        mirroredRunningCatchupThreadIDs.removeAll()
        lastMirroredRunningCatchupAtByThread.removeAll()
        refreshBusyRepoRootsAndDependentTimelineStates()
        // Always refresh all threads: threads without a gitWorkingDirectory won't appear in
        // changedRoots but still need their isThreadRunning flag updated after clearing.
        refreshAllThreadTimelineStates()
        for threadId in threadsNeedingCanonicalHistoryReconcile {
            scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)
        }
    }

    // Schedules one full reconcile after a lightweight running catch-up once the thread settles.
    func scheduleCanonicalHistoryReconcileIfNeeded(for threadId: String) {
        // A provisional JSONL page needs its canonical replacement even while the turn is
        // running. The merge is revision-guarded below; deferring it until completion leaves a
        // reopen showing only a partial tail for the entire active turn.
        let mayReconcileDuringActiveTurn = provisionalPaginatedHistoryThreadIDs.contains(threadId)
        guard threadsNeedingCanonicalHistoryReconcile.contains(threadId),
              canonicalHistoryReconcileTaskByThreadID[threadId] == nil,
              canonicalHistoryReconcileRetryTaskByThreadID[threadId] == nil,
              isConnected,
              (mayReconcileDuringActiveTurn || !threadHasActiveOrRunningTurn(threadId)),
              thread(for: threadId)?.syncState == .live else {
            return
        }

        canonicalHistoryReconcileTaskByThreadID[threadId] = Task { @MainActor [weak self] in
            var shouldRetry = false
            var retryDelayNanoseconds: UInt64 = 0
            defer {
                self?.canonicalHistoryReconcileTaskByThreadID.removeValue(forKey: threadId)
                if shouldRetry {
                    self?.canonicalHistoryReconcileRetryTaskByThreadID[threadId]?.cancel()
                    self?.canonicalHistoryReconcileRetryTaskByThreadID[threadId] = Task { @MainActor [weak self] in
                        defer {
                            self?.canonicalHistoryReconcileRetryTaskByThreadID.removeValue(forKey: threadId)
                        }
                        if retryDelayNanoseconds > 0 {
                            try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                        }
                        guard !Task.isCancelled else {
                            return
                        }
                        // Release this timer's single-flight slot before asking
                        // the scheduler to create the next reconcile attempt.
                        self?.canonicalHistoryReconcileRetryTaskByThreadID.removeValue(forKey: threadId)
                        self?.scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)
                    }
                }
            }

            guard let self,
                  self.threadsNeedingCanonicalHistoryReconcile.contains(threadId),
                  self.isConnected,
                  (self.provisionalPaginatedHistoryThreadIDs.contains(threadId)
                      || !self.threadHasActiveOrRunningTurn(threadId)),
                  self.thread(for: threadId)?.syncState == .live else {
                return
            }

            do {
                let outcome = try await self.loadThreadHistoryIfNeeded(threadId: threadId, forceRefresh: true)
                guard !Task.isCancelled else { return }
                if outcome.didCompleteCanonicalReconcile {
                    self.markThreadCanonicalHistoryReconciled(threadId)
                } else if outcome == .loadedPaginatedWindow {
                    self.markThreadPaginatedHistorySatisfied(threadId)
                } else if outcome.needsCanonicalRetry,
                          self.threadsNeedingCanonicalHistoryReconcile.contains(threadId),
                          self.isConnected,
                          (self.provisionalPaginatedHistoryThreadIDs.contains(threadId)
                              || !self.threadHasActiveOrRunningTurn(threadId)),
                          self.thread(for: threadId)?.syncState == .live {
                    shouldRetry = true
                    if outcome == .deferredAfterTimeout
                        || outcome == .deferredAfterEmptyPage
                        || outcome == .deferredAfterUnavailablePage {
                        retryDelayNanoseconds = self.nextCanonicalHistoryReconcileRetryDelay(for: threadId)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if self.shouldTreatAsThreadNotFound(error) {
                    self.threadsNeedingCanonicalHistoryReconcile.remove(threadId)
                    self.threadsWithSatisfiedDeferredHistoryHydration.remove(threadId)
                    self.canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
                    self.handleMissingThread(threadId)
                } else if self.threadsNeedingCanonicalHistoryReconcile.contains(threadId),
                          self.isConnected,
                          (self.provisionalPaginatedHistoryThreadIDs.contains(threadId)
                              || !self.threadHasActiveOrRunningTurn(threadId)),
                          self.thread(for: threadId)?.syncState == .live {
                    shouldRetry = true
                    retryDelayNanoseconds = self.nextCanonicalHistoryReconcileRetryDelay(for: threadId)
                }
            }
        }
    }

    private func nextCanonicalHistoryReconcileRetryDelay(for threadId: String) -> UInt64 {
        let nextAttempt = min((canonicalHistoryReconcileRetryAttemptByThreadID[threadId] ?? 0) + 1, 7)
        canonicalHistoryReconcileRetryAttemptByThreadID[threadId] = nextAttempt
        return CanonicalHistoryReconcileRetryPolicy.delayNanoseconds(forAttempt: nextAttempt)
    }

    // Marks a cached chat as needing one authoritative server merge.
    func markThreadNeedingCanonicalHistoryReconcile(
        _ threadId: String,
        requestImmediateSync: Bool = false
    ) {
        threadsWithSatisfiedDeferredHistoryHydration.remove(threadId)
        let inserted = threadsNeedingCanonicalHistoryReconcile.insert(threadId).inserted
        if inserted {
            canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
        }
        scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)

        guard requestImmediateSync else {
            return
        }

        requestImmediateActiveThreadSync(threadId: threadId)
    }

    // Clears the deferred-hydration pending flag only after a full canonical merge succeeds.
    func markThreadCanonicalHistoryReconciled(_ threadId: String) {
        guard threadsNeedingCanonicalHistoryReconcile.contains(threadId)
                || threadsWithSatisfiedDeferredHistoryHydration.contains(threadId)
                || hasLargePersistedTranscript(threadId: threadId) else {
            threadsNeedingCanonicalHistoryReconcile.remove(threadId)
            threadsWithSatisfiedDeferredHistoryHydration.remove(threadId)
            canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
            return
        }

        threadsNeedingCanonicalHistoryReconcile.remove(threadId)
        threadsWithSatisfiedDeferredHistoryHydration.insert(threadId)
        canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
    }

    // With turn pagination, the cursor-backed store replaces one-shot full-history reconciliation.
    func markThreadPaginatedHistorySatisfied(_ threadId: String) {
        threadsNeedingCanonicalHistoryReconcile.remove(threadId)
        canonicalHistoryReconcileRetryAttemptByThreadID.removeValue(forKey: threadId)
    }

    // Returns the latest real terminal outcome seen for a thread.
    func latestTurnTerminalState(for threadId: String) -> CodexTurnTerminalState? {
        latestTurnTerminalStateByThread[threadId]
    }

    // Returns the terminal outcome for a specific turn when known.
    func turnTerminalState(
        for turnId: String?,
        threadId: String? = nil
    ) -> CodexTurnTerminalState? {
        guard let turnId else { return nil }
        if CodexSyntheticIdentifiers.isProjectedDesktopTurnID(turnId),
           let threadId {
            return projectedTerminalStateByThreadID[threadId]?[turnId]
        }
        return terminalStateByTurnID[turnId]
    }

    // Returns turn ids that ended via interruption so copy actions can stay hidden.
    func stoppedTurnIDs(for threadId: String) -> Set<String> {
        stoppedTurnIDsByThread[threadId] ?? []
    }

    // Returns sidebar-only chat badge state. This intentionally stays separate from
    // per-turn runtime truth so "chat finished unread" does not leak into timeline logic.
    func threadRunBadgeState(for threadId: String) -> CodexThreadRunBadgeState? {
        // A pending action outranks the spinner: the run is parked until the
        // user responds, and that is the row worth opening first.
        if threadHasPendingApproval(threadId) {
            return .waitingOnUser
        }
        if threadHasActiveOrRunningTurn(threadId) {
            if threadHasPendingStructuredUserInput(threadId) {
                return .waitingOnUser
            }
            return .running
        }
        // Goal lifecycle outranks stale ready/failed dots: an active goal keeps
        // working on its own and attention states need the user to intervene.
        if let goal = goalByThreadID[threadId] {
            switch goal.status {
            case .active:
                return .goalActive
            case .blocked, .usageLimited, .budgetLimited:
                return .goalAttention
            case .paused, .complete:
                break
            }
        }
        if failedThreadIDs.contains(threadId) {
            return .failed
        }
        if readyThreadIDs.contains(threadId) {
            return .ready
        }
        return nil
    }

    // Structured questions are persisted as item-scoped system rows. Restrict
    // this scan to active turns in threadRunBadgeState so sidebar projection
    // remains cheap even for repositories with large histories.
    private func threadHasPendingStructuredUserInput(_ threadId: String) -> Bool {
        messagesByThread[threadId]?.contains { message in
            message.role == .system
                && message.kind == .userInputPrompt
                && message.structuredUserInputRequest != nil
        } == true
    }

    // Clears "ready/failed" badges when the user has opened a thread.
    func markThreadAsViewed(_ threadId: String) {
        clearRunningThreadWatch(threadId)
        clearOutcomeBadge(for: threadId)
        recentRunCompletionEventsByThread.removeValue(forKey: threadId)
        if threadCompletionBanner?.threadId == threadId {
            threadCompletionBanner = nil
        }
    }

    // Marks thread as actively running while ensuring stale outcomes are cleared.
    func markThreadAsRunning(_ threadId: String) {
        // Streaming deltas re-assert running on every chunk; when nothing would
        // change, skip the busy-roots rebuild and timeline refresh entirely so
        // token streaming stays O(1) instead of O(threads) per delta.
        if runningThreadIDs.contains(threadId),
           threadsPendingCompletionHaptic.contains(threadId),
           latestTurnTerminalStateByThread[threadId] == nil,
           !readyThreadIDs.contains(threadId),
           !failedThreadIDs.contains(threadId) {
            return
        }
        runningThreadIDs.insert(threadId)
        if recentRunCompletionEventsByThread[threadId] != nil {
            recentRunCompletionEventsByThread.removeValue(forKey: threadId)
        }
        threadsPendingCompletionHaptic.insert(threadId)
        latestTurnTerminalStateByThread.removeValue(forKey: threadId)
        clearOutcomeBadge(for: threadId)
        refreshBusyRepoRootsAndDependentTimelineStates()
        refreshThreadTimelineState(for: threadId)
        updateBackgroundRunGraceTask()
    }

    // Drops the eager runtime-running flag after a stop attempt proves the server still
    // has not published a usable turn id, while keeping protected fallback recovery alive.
    func demoteVisibleRunningStateToProtectedFallback(for threadId: String) {
        runningThreadIDs.remove(threadId)
        refreshBusyRepoRootsAndDependentTimelineStates()
        refreshThreadTimelineState(for: threadId)
        updateBackgroundRunGraceTask()
    }

    // Removes outcome badges while preserving the active-running state.
    func clearOutcomeBadge(for threadId: String) {
        readyThreadIDs.remove(threadId)
        failedThreadIDs.remove(threadId)
    }

    // Marks a chat as ready for sidebar presentation only when it completed off-screen.
    func markReadyIfUnread(threadId: String) {
        clearRunningThreadWatch(threadId)
        let wasAlreadyReady = readyThreadIDs.contains(threadId)
        clearOutcomeBadge(for: threadId)
        guard activeThreadId != threadId else {
            return
        }
        readyThreadIDs.insert(threadId)
        // Show the banner only on the first unread completion, not on every later sync refresh.
        if !wasAlreadyReady {
            presentThreadCompletionBannerIfNeeded(threadId: threadId)
        }
    }

    // Marks a thread as failed only when the user is not already viewing it.
    func markFailedIfUnread(threadId: String) {
        clearRunningThreadWatch(threadId)
        clearOutcomeBadge(for: threadId)
        guard activeThreadId != threadId else {
            return
        }
        failedThreadIDs.insert(threadId)
    }

    // Promotes a thread to the post-run sidebar state from an external completion signal.
    func applyRunCompletionBadgeState(threadId: String, result: CodexRunCompletionResult) {
        switch result {
        case .completed:
            markReadyIfUnread(threadId: threadId)
        case .failed:
            markFailedIfUnread(threadId: threadId)
        }
    }

    // Records the final run outcome so UI can distinguish completed vs interrupted turns.
    func recordTurnTerminalState(
        threadId: String,
        turnId: String?,
        state: CodexTurnTerminalState,
        updatesThreadState: Bool = true
    ) {
        let previousState = latestTurnTerminalStateByThread[threadId]
        if updatesThreadState {
            latestTurnTerminalStateByThread[threadId] = state
        }
        // Desktop snapshots synthesize `ipc-turn-N` per thread, so the same id
        // can exist in many conversations. Keep those outcomes thread-scoped;
        // persisting them in the global turn-id map poisons unrelated threads.
        if let turnId {
            if CodexSyntheticIdentifiers.isProjectedDesktopTurnID(turnId) {
                projectedTerminalStateByThreadID[threadId, default: [:]][turnId] = state
            } else if terminalStateByTurnID[turnId] != state {
                terminalStateByTurnID[turnId] = state
                persistTurnTerminalStates()
            }
        }
        refreshThreadTimelineState(for: threadId)
        if updatesThreadState {
            triggerRunCompletionHapticIfNeeded(
                threadId: threadId,
                state: state,
                previousState: previousState
            )
        }
    }

    // Sets the active thread and lazily hydrates old messages from server history.
    // Concurrent calls for the same thread (sidebar open + view lifecycle) coalesce
    // into a single pipeline run instead of racing duplicate resume/history passes.
    @discardableResult
    func prepareThreadForDisplay(threadId: String) async -> Bool {
        if let existingTask = prepareThreadDisplayTaskByThreadID[threadId] {
            return await existingTask.value
        }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer { self.prepareThreadDisplayTaskByThreadID.removeValue(forKey: threadId) }
            return await self.performPrepareThreadForDisplay(threadId: threadId)
        }
        prepareThreadDisplayTaskByThreadID[threadId] = task
        return await task.value
    }

    private func performPrepareThreadForDisplay(threadId: String) async -> Bool {
        activeThreadId = threadId
        presentRuntimeSettingsError(for: threadId)
        markThreadAsViewed(threadId)
        // Opening a thread mid-mirror-batch must render immediately: settle any
        // open catch-up burst so the initial updateCurrentOutput below is not
        // deferred to the batch flush (finish is idempotent when no burst is open).
        finishTimelineCatchUpBurst(threadId: threadId)
        updateCurrentOutput(for: threadId)
        var didRefreshRunningState = false
        var shouldRequestImmediateSync = true

        guard isConnected else {
            return true
        }

        // Freshly created empty chats do not need an immediate resume/read pass.
        // Skipping that first hydration avoids extra RPC contention when another
        // thread is already running and the user simply wants a blank composer.
        if shouldSkipInitialDisplayHydration(threadId: threadId) {
            return true
        }

        // Under pagination the resume below intentionally excludes turns, so nothing in
        // the resume/catch-up chain contributes to first paint. Start the history fetch
        // now so the first page races those lifecycle round trips instead of queueing
        // behind them; loadThreadHistoryIfNeeded coalesces any follow-up force callers.
        let shouldDeferHeavyHydration = shouldDeferHeavyDisplayHydration(threadId: threadId)
        var earlyHistoryTask: Task<Void, Never>?
        if supportsTurnPagination, !shouldDeferHeavyHydration {
            earlyHistoryTask = Task { @MainActor [weak self] in
                await self?.syncThreadHistory(threadId: threadId, force: true)
            }
        }

        do {
            if usesOpenCodeRuntime(threadId: threadId) {
                try await ensureThreadResumed(threadId: threadId)
            } else if usesSharedAppServer,
                      (try? await ensureThreadResumed(threadId: threadId)) != nil {
                // Resuming on the shared server subscribes this client to the same live turns.
            } else {
                // Register the phone with the bridge's live mirror without claiming
                // the app-server writer. Mutating actions negotiate ownership separately.
                let response = try await sendRequest(method: "thread/read", params: .object([
                    "threadId": .string(threadId), "includeTurns": .bool(false)
                ]))
                if let value = response.result?.objectValue?["thread"],
                   let metadata = decodeModel(CodexThread.self, from: value) {
                    upsertThread(metadata, treatAsServerState: true)
                }
            }
        } catch {
            if shouldTreatAsThreadNotFound(error) {
                handleMissingThread(threadId)
            }
            return false
        }
        guard !Task.isCancelled else {
            return false
        }

        // Reopening a huge, already-materialized chat should prefer local persisted rows over
        // an immediate full resume/read pass, otherwise one tap can freeze the app on-device.
        if shouldDeferHeavyHydration {
            // Large chats still need one lightweight turn-state ping so reconnect can rediscover
            // a live run before we decide to trust the local persisted transcript.
            didRefreshRunningState = await refreshInFlightTurnState(threadId: threadId)
            guard !Task.isCancelled else {
                return false
            }
            if shouldTrustClosedStateAfterTurnRefresh(
                threadId: threadId,
                didRefreshTurnState: didRefreshRunningState
            ) {
                markThreadNeedingCanonicalHistoryReconcile(
                    threadId,
                    requestImmediateSync: activeThreadId == threadId
                )
                return true
            }
        }

        let catchupOutcome = await catchUpRunningThreadIfNeeded(
            threadId: threadId,
            shouldForceResume: true,
            didRefreshTurnState: didRefreshRunningState
        )
        guard !Task.isCancelled else {
            return false
        }

        if catchupOutcome.isRunning {
            // When reopening a running thread, force a fresh resume snapshot so the
            // timeline catches up with output produced while the thread was off-screen.
            // Keep a sync fallback only when the shared catch-up pipeline skipped
            // the forced resume for throttling or a transient refresh failure. With
            // pagination, resume intentionally sends `excludeTurns: true`, so it only
            // refreshes lifecycle metadata and a separate history sync must still load
            // the complete current turn instead of leaving only the latest live delta.
            if catchupOutcome.didRunForcedResume {
                shouldRequestImmediateSync = shouldRequestImmediateHistorySyncAfterRunningCatchup(
                    didRunForcedResume: true
                )
            }
            updateCurrentOutput(for: threadId)
        }
        guard !Task.isCancelled, activeThreadId == threadId else {
            return false
        }
        if shouldRequestImmediateSync {
            // When the paginated history fetch is already in flight from the start of
            // this open, only refresh lifecycle/thread state instead of forcing a
            // second fetch once the first one finishes.
            requestImmediateActiveThreadSync(
                threadId: threadId,
                forceHistoryRefresh: earlyHistoryTask == nil
            )
        }
        return true
    }

    func shouldRequestImmediateHistorySyncAfterRunningCatchup(
        didRunForcedResume: Bool
    ) -> Bool {
        !didRunForcedResume || supportsTurnPagination
    }

    // Detects a brand-new local thread that has no timeline to hydrate yet.
    func shouldSkipInitialDisplayHydration(threadId: String) -> Bool {
        shouldSkipInitialDisplayHydration(
            threadId: threadId,
            hasVisibleMessages: !messages(for: threadId).isEmpty,
            isThreadRunning: threadHasActiveOrRunningTurn(threadId)
        )
    }

    func shouldSkipInitialDisplayHydration(
        threadId: String,
        hasVisibleMessages: Bool,
        isThreadRunning: Bool
    ) -> Bool {
        guard resumedThreadIDs.contains(threadId),
              !hydratedThreadIDs.contains(threadId),
              !isThreadRunning,
              !hasVisibleMessages,
              thread(for: threadId)?.syncState == .live else {
            return false
        }

        return true
    }

    // A freshly started thread has metadata but no server history until the
    // first user message materializes it. Treat that as an empty composer state.
    func shouldTreatAsEmptyUnmaterializedThreadHistory(
        _ error: CodexServiceError,
        threadId: String,
        markHydratedWhenNotMaterialized: Bool
    ) -> Bool {
        guard case .rpcError(let rpcError) = error else {
            return false
        }

        let message = rpcError.message.lowercased()
        guard message.contains("not materialized")
                && message.contains("before first user message")
                && shouldShowImmediateEmptyPlaceholder(
                    threadId: threadId,
                    hasVisibleMessages: !messages(for: threadId).isEmpty,
                    isThreadRunning: threadHasActiveOrRunningTurn(threadId)
                ) else {
            return false
        }

        if markHydratedWhenNotMaterialized
            && !deferHydratedMarkForNotMaterializedThreadIDs.contains(threadId) {
            hydratedThreadIDs.insert(threadId)
            initialTurnsLoadedByThreadID.insert(threadId)
        }
        olderHistoryLoadErrorByThreadID.removeValue(forKey: threadId)
        if activeThreadId == threadId {
            lastErrorMessage = nil
        }
        refreshThreadTimelineState(for: threadId)
        return true
    }

    // The first turn can be running before Codex has persisted a readable
    // history page. During that window, live events own the timeline.
    func shouldDeferRunningThreadHistoryHydration(threadId: String, forceRefresh: Bool) -> Bool {
        guard threadHasActiveOrRunningTurn(threadId) else {
            return false
        }
        guard forceRefresh else {
            return true
        }

        let threadMessages = messagesByThread[threadId] ?? []
        let userMessageCount = threadMessages.filter { $0.role == .user }.count
        let hasAssistantOutput = threadMessages.contains { message in
            message.role == .assistant
                && message.kind != .thinking
                && Self.hasMeaningfulHistoryText(message.text)
        }

        return initialTurnsLoadedByThreadID.contains(threadId)
            && !hasRemoteOlderThreadHistoryCursor(threadId: threadId)
            && !hasKnownLocalHistoryStart(threadId: threadId)
            && userMessageCount <= 1
            && !hasAssistantOutput
    }

    // Prefers the locally persisted transcript when a non-running thread is already huge.
    // The active sync loop can still refresh lighter chats, but giant histories should not
    // block first paint or crash the device just because the user tapped the row.
    func shouldDeferHeavyDisplayHydration(threadId: String) -> Bool {
        guard !threadHasActiveOrRunningTurn(threadId) else {
            return false
        }

        if threadsNeedingCanonicalHistoryReconcile.contains(threadId) {
            return false
        }

        if threadsWithSatisfiedDeferredHistoryHydration.contains(threadId) {
            return true
        }

        guard hasLargePersistedTranscript(threadId: threadId) else {
            return false
        }

        return true
    }

    // Centralizes the "large chat" threshold so deferred hydration only applies to heavy transcripts.
    func hasLargePersistedTranscript(threadId: String) -> Bool {
        messages(for: threadId).count > TurnTimelineProjectionPolicy.eagerHydrationMessageLimit
    }

    // Only trust a "thread is closed" decision when the turn-state refresh actually succeeded.
    // A failed ping means "unknown", so callers should fall back instead of bailing out early.
    func shouldTrustClosedStateAfterTurnRefresh(threadId: String, didRefreshTurnState: Bool) -> Bool {
        didRefreshTurnState && !threadHasActiveOrRunningTurn(threadId)
    }

    // Prevents repeated forced resumes when the user rapidly switches between running chats.
    func takeForcedRunningResumePermit(
        for threadId: String,
        minInterval: TimeInterval = 1.0,
        now: Date = Date()
    ) -> Bool {
        if let lastRefreshAt = lastForcedRunningResumeAtByThread[threadId],
           now.timeIntervalSince(lastRefreshAt) < minInterval {
            return false
        }

        lastForcedRunningResumeAtByThread[threadId] = now
        return true
    }

    // Starts a short-lived watch for a running thread that just went off-screen.
    func watchRunningThreadIfNeeded(_ threadId: String?, ttl: TimeInterval = 30) {
        guard let threadId = normalizedInterruptIdentifier(threadId),
              threadId != activeThreadId,
              threadHasActiveOrRunningTurn(threadId) else {
            return
        }

        runningThreadWatchByID[threadId] = CodexRunningThreadWatch(
            threadId: threadId,
            expiresAt: Date().addingTimeInterval(ttl)
        )
    }

    func clearRunningThreadWatch(_ threadId: String?) {
        guard let threadId = normalizedInterruptIdentifier(threadId) else {
            return
        }
        runningThreadWatchByID.removeValue(forKey: threadId)
    }

    // Keeps a just-left running thread observable for a short time without polling everything.
    func handleDisplayedThreadChange(from previousThreadId: String?, to nextThreadId: String?) {
        let normalizedPrevious = normalizedInterruptIdentifier(previousThreadId)
        let normalizedNext = normalizedInterruptIdentifier(nextThreadId)

        guard normalizedPrevious != normalizedNext else {
            return
        }

        watchRunningThreadIfNeeded(normalizedPrevious)
        clearRunningThreadWatch(normalizedNext)
        resetThreadTimelineProjectionWindow(for: normalizedPrevious)
    }

    // Collapses a grown "load earlier" render window once the user leaves the thread, so
    // recurring timeline refreshes stop paying reducer cost for history nobody is reading.
    func resetThreadTimelineProjectionWindow(for threadId: String?) {
        guard let threadId,
              threadTimelineProjectionLimitByThreadID.removeValue(forKey: threadId) != nil else {
            return
        }
        refreshThreadTimelineState(for: threadId)
    }

    // Loads the recent history page once per thread, leaving older pages behind a cursor.
    @discardableResult
    func loadThreadHistoryIfNeeded(
        threadId: String,
        forceRefresh: Bool = false,
        markHydratedWhenNotMaterialized: Bool = true,
        allowForceRefreshRetry: Bool = true
    ) async throws -> ThreadHistoryLoadOutcome {
        if forceRefresh {
            forcedHistoryLoadThreadIDs.insert(threadId)
        }
        if shouldShowImmediateEmptyPlaceholder(
            threadId: threadId,
            hasVisibleMessages: !messages(for: threadId).isEmpty,
            isThreadRunning: threadHasActiveOrRunningTurn(threadId)
        ) {
            forcedHistoryLoadThreadIDs.remove(threadId)
            hydratedThreadIDs.insert(threadId)
            initialTurnsLoadedByThreadID.insert(threadId)
            olderHistoryLoadErrorByThreadID.removeValue(forKey: threadId)
            refreshThreadTimelineState(for: threadId)
            return .alreadyHydrated
        }
        repairEmptyThreadHistoryLoadStateIfNeeded(threadId: threadId)
        if !forceRefresh,
           hydratedThreadIDs.contains(threadId),
           hasSatisfiedInitialThreadHistoryLoad(threadId: threadId) {
            return .alreadyHydrated
        }
        if !markHydratedWhenNotMaterialized {
            deferHydratedMarkForNotMaterializedThreadIDs.insert(threadId)
        }

        if let existingTask = threadHistoryLoadTaskByThreadID[threadId] {
            let outcome = try await existingTask.value
            if forceRefresh,
               allowForceRefreshRetry,
               outcome == .skippedForRunningThread,
               threadHasActiveOrRunningTurn(threadId) {
                forcedHistoryLoadThreadIDs.insert(threadId)
                return try await loadThreadHistoryIfNeeded(
                    threadId: threadId,
                    forceRefresh: true,
                    markHydratedWhenNotMaterialized: markHydratedWhenNotMaterialized,
                    allowForceRefreshRetry: false
                )
            }
            return outcome
        }

        let refreshGeneration = currentPerThreadRefreshGeneration(for: threadId)
        let task = Task<ThreadHistoryLoadOutcome, Error> { @MainActor in
            let hadInitialTurnsLoadedBeforeRefresh = initialTurnsLoadedByThreadID.contains(threadId)
            let hadAuthoritativeLocalStartBeforeRefresh = hasAuthoritativeLocalHistoryStart(threadId: threadId)
            let hadProvisionalPaginatedHistoryBeforeRefresh = provisionalPaginatedHistoryThreadIDs.contains(threadId)
            let requiresCanonicalPaginatedHistory = hadProvisionalPaginatedHistoryBeforeRefresh
                || threadsNeedingCanonicalHistoryReconcile.contains(threadId)
            var initialTurnsTask: Task<ThreadTurnsHistoryPage, Error>?
            loadingThreadIDs.insert(threadId)
            defer {
                initialTurnsTask?.cancel()
                // Only clear bookkeeping for the latest refresh generation.
                if isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) {
                    loadingThreadIDs.remove(threadId)
                    threadHistoryLoadTaskByThreadID.removeValue(forKey: threadId)
                    forcedHistoryLoadThreadIDs.remove(threadId)
                    deferHydratedMarkForNotMaterializedThreadIDs.remove(threadId)
                }
            }

            let shouldForceRefresh = forceRefresh || forcedHistoryLoadThreadIDs.contains(threadId)

            // A turn may have started while chat-open work was in flight. Normal background
            // history loads should still stay out of the way, but forced refreshes are
            // used when reopening a running thread and need to merge the latest snapshot.
            if shouldDeferRunningThreadHistoryHydration(
                threadId: threadId,
                forceRefresh: shouldForceRefresh
            ) {
                hydratedThreadIDs.insert(threadId)
                if !supportsTurnPagination {
                    initialTurnsLoadedByThreadID.insert(threadId)
                }
                return .skippedForRunningThread
            }

            if supportsTurnPagination {
                initialTurnsTask = Task { @MainActor in
                    try await self.fetchInitialThreadTurnsHistoryPage(
                        threadId: threadId,
                        requireCanonical: requiresCanonicalPaginatedHistory
                    )
                }
            }

            var loadedViaPagination = false
            var loadedProvisionalJsonlFallback = false
            var paginatedNextCursor: JSONValue?
            var shouldSeedPaginatedInitialCursor = false
            var decodedThreadFromHistory: CodexThread?
            var threadObject: RPCObject
            if supportsTurnPagination {
                do {
                    let turnsPage: ThreadTurnsHistoryPage
                    if let initialTurnsTask {
                        turnsPage = try await initialTurnsTask.value
                    } else {
                        turnsPage = try await fetchInitialThreadTurnsHistoryPage(
                            threadId: threadId,
                            requireCanonical: requiresCanonicalPaginatedHistory
                        )
                    }
                    loadedViaPagination = true
                    loadedProvisionalJsonlFallback = turnsPage.isProvisionalJsonlFallback
                    let hasLegacyOpenCodeCursor = thread(for: threadId)?.runtimeProvider == .opencode
                        && olderThreadHistoryCursorByThreadID[threadId]?.stringValue?.hasPrefix("opencode-offset:") == true
                    let shouldSeedInitialCursor = !hadInitialTurnsLoadedBeforeRefresh
                        || hadProvisionalPaginatedHistoryBeforeRefresh
                        || hasLegacyOpenCodeCursor
                        || (
                            !hasRemoteOlderThreadHistoryCursor(threadId: threadId)
                                && !hadAuthoritativeLocalStartBeforeRefresh
                        )
                    paginatedNextCursor = turnsPage.nextCursor
                    shouldSeedPaginatedInitialCursor = shouldSeedInitialCursor
                    threadObject = [
                        "id": .string(threadId),
                        "turns": .array(chronologicalTurnsFromDescendingPage(turnsPage.turns)),
                    ]
                } catch let error as CodexServiceError {
                    if shouldTreatAsEmptyUnmaterializedThreadHistory(
                        error,
                        threadId: threadId,
                        markHydratedWhenNotMaterialized: markHydratedWhenNotMaterialized
                    ) {
                        return .notMaterialized
                    }
                    if case .rpcError(let rpcError) = error, rpcError.code == -32600 {
                        let shouldMarkHydrated = markHydratedWhenNotMaterialized
                            && !deferHydratedMarkForNotMaterializedThreadIDs.contains(threadId)
                        if shouldMarkHydrated {
                            hydratedThreadIDs.insert(threadId)
                            initialTurnsLoadedByThreadID.insert(threadId)
                        }
                        return .notMaterialized
                    }
                    if shouldDeferThreadHistoryAfterTimeout(error) {
                        markThreadHistoryDeferredAfterTimeout(threadId: threadId)
                        debugSyncLog("thread/turns/list timed out for thread=\(threadId); showing local timeline while history is deferred")
                        return .deferredAfterTimeout
                    }
                    if shouldDeferThreadHistoryAfterBridgeFailure(error) {
                        markThreadHistoryDeferredAfterUnavailablePage(threadId: threadId)
                        debugSyncLog("bridge could not supply thread/turns/list for thread=\(threadId); keeping local timeline while history retries")
                        return .deferredAfterUnavailablePage
                    }
                    if consumeUnsupportedTurnPagination(error, attemptedMethod: "thread/turns/list") {
                        do {
                            threadObject = try await fetchLegacyThreadHistoryObject(threadId: threadId)
                        } catch let legacyError as CodexServiceError {
                            if case .rpcError(let rpcError) = legacyError, rpcError.code == -32600 {
                                let shouldMarkHydrated = markHydratedWhenNotMaterialized
                                    && !deferHydratedMarkForNotMaterializedThreadIDs.contains(threadId)
                                if shouldMarkHydrated {
                                    hydratedThreadIDs.insert(threadId)
                                    initialTurnsLoadedByThreadID.insert(threadId)
                                }
                                return .notMaterialized
                            }
                            if shouldDeferThreadHistoryAfterTimeout(legacyError) {
                                markThreadHistoryDeferredAfterTimeout(threadId: threadId)
                                debugSyncLog("legacy thread/read timed out for thread=\(threadId); showing local timeline while history is deferred")
                                return .deferredAfterTimeout
                            }
                            throw legacyError
                        }
                        extractContextWindowUsageIfAvailable(threadId: threadId, threadObject: threadObject)
                        if let threadData = try? JSONEncoder().encode(JSONValue.object(threadObject)),
                           let decoded = try? JSONDecoder().decode(CodexThread.self, from: threadData) {
                            decodedThreadFromHistory = decoded
                        }
                    } else {
                        throw error
                    }
                }
            } else {
                do {
                    threadObject = try await fetchLegacyThreadHistoryObject(threadId: threadId)
                } catch let error as CodexServiceError {
                    if shouldTreatAsEmptyUnmaterializedThreadHistory(
                        error,
                        threadId: threadId,
                        markHydratedWhenNotMaterialized: markHydratedWhenNotMaterialized
                    ) {
                        return .notMaterialized
                    }
                    if case .rpcError(let rpcError) = error, rpcError.code == -32600 {
                        let shouldMarkHydrated = markHydratedWhenNotMaterialized
                            && !deferHydratedMarkForNotMaterializedThreadIDs.contains(threadId)
                        if shouldMarkHydrated {
                            hydratedThreadIDs.insert(threadId)
                            initialTurnsLoadedByThreadID.insert(threadId)
                        }
                        return .notMaterialized
                    }
                    if shouldDeferThreadHistoryAfterTimeout(error) {
                        markThreadHistoryDeferredAfterTimeout(threadId: threadId)
                        debugSyncLog("legacy thread/read timed out for thread=\(threadId); showing local timeline while history is deferred")
                        return .deferredAfterTimeout
                    }
                    throw error
                }
                extractContextWindowUsageIfAvailable(threadId: threadId, threadObject: threadObject)
                if let threadData = try? JSONEncoder().encode(JSONValue.object(threadObject)),
                   let decoded = try? JSONDecoder().decode(CodexThread.self, from: threadData) {
                    decodedThreadFromHistory = decoded
                }
            }

            let historyMessages = decodeMessagesFromThreadRead(threadId: threadId, threadObject: threadObject)
            let isSuspiciousEmptyHistory = historyMessages.isEmpty
                && shouldDeferEmptyThreadHistoryPage(
                    threadId: threadId,
                    loadedViaPagination: loadedViaPagination
                )
            if isSuspiciousEmptyHistory {
                markThreadHistoryDeferredAfterEmptyPage(threadId: threadId)
                debugSyncLog("thread history returned no visible rows despite prior-content evidence thread=\(threadId); keeping cached timeline and retrying")
                return .deferredAfterEmptyPage
            }

            if let decodedThreadFromHistory {
                upsertThread(decodedThreadFromHistory, treatAsServerState: true)
            }
            // Only an accepted canonical or paginated response confirms that
            // an active cached-only sidebar row is a real server thread.
            restoredThreadSnapshotIDs.remove(threadId)

            if loadedViaPagination,
               !loadedProvisionalJsonlFallback,
               let paginatedNextCursor {
                updateOlderThreadHistoryCursorFromInitialPage(
                    threadId: threadId,
                    cursor: paginatedNextCursor,
                    isFreshInitialLoad: shouldSeedPaginatedInitialCursor
                )
            }

            let historyTerminalStates = decodeTurnTerminalStatesFromThreadRead(threadObject)
            let didUpdateTerminalStates = mergeHistoryTurnTerminalStates(
                threadId: threadId,
                terminalStatesByTurnID: historyTerminalStates
            )
            registerSubagentThreads(from: historyMessages, parentThreadId: threadId)
            if loadedViaPagination {
                seedThreadTimelineProjectionForPaginatedHistory(
                    threadId: threadId,
                    decodedMessageCount: historyMessages.count
                )
                initialTurnsLoadedByThreadID.insert(threadId)
            } else {
                updateThreadTimelineProjectionForEmbeddedHistory(threadId: threadId, decodedMessageCount: historyMessages.count)
            }
            var outcome: ThreadHistoryLoadOutcome = loadedViaPagination
                ? (loadedProvisionalJsonlFallback
                    ? .loadedProvisionalPaginatedWindow
                    : .loadedPaginatedWindow)
                : .loadedCanonicalHistory
            if !historyMessages.isEmpty {
                var cachedMessages = messagesByThread[threadId] ?? []
                var cachedMessageRevision = messageRevision(for: threadId)
                let replacesMirroredSourceEpoch = !loadedProvisionalJsonlFallback
                    && pendingCanonicalSourceReplacementThreadIDs.contains(threadId)
                func preparedExistingMessages(
                    _ cached: [CodexMessage],
                    shouldRepairMirroredCanonicalTail: Bool
                ) -> [CodexMessage] {
                    return shouldRepairMirroredCanonicalTail
                        ? Self.existingMessagesForCanonicalSourceReplacement(
                            cached,
                            history: historyMessages
                        )
                        : cached
                }
                var existingMessages = preparedExistingMessages(
                    cachedMessages,
                    shouldRepairMirroredCanonicalTail: replacesMirroredSourceEpoch
                        || !threadHasActiveOrRunningTurn(threadId)
                )
                var usedRecentWindow = !replacesMirroredSourceEpoch
                    && shouldForceRefresh
                    && threadHasActiveOrRunningTurn(threadId)
                    && Self.shouldPreferRecentHistoryWindow(
                        existingCount: existingMessages.count,
                        historyCount: historyMessages.count
                    )
                if loadedViaPagination,
                   shouldTrustExistingCacheAsPrePaginationFullHistory(
                    threadId: threadId,
                    existingMessages: existingMessages,
                    paginatedMessages: historyMessages,
                    hadInitialTurnsLoadedBeforeRefresh: hadInitialTurnsLoadedBeforeRefresh,
                    hadAuthoritativeLocalStartBeforeRefresh: hadAuthoritativeLocalStartBeforeRefresh
                   ) {
                    markThreadLocalHistoryStartAuthoritative(threadId, clearRemoteCursor: true)
                    debugSyncLog("thread history migrated pre-pagination full cache thread=\(threadId) local=\(existingMessages.count) firstPage=\(historyMessages.count)")
                } else if !loadedViaPagination, !usedRecentWindow {
                    markThreadLocalHistoryStartAuthoritative(threadId, clearRemoteCursor: true)
                }
                var merged = try await mergeHistoryMessagesOffMainActor(
                    existing: existingMessages,
                    history: historyMessages,
                    activeThreadIDs: Set(activeTurnIdByThread.keys),
                    activeTurnIDs: Set(activeTurnIdByThread.values),
                    runningThreadIDs: runningThreadIDs,
                    preferRecentWindow: usedRecentWindow
                )
                guard !Task.isCancelled,
                      isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                    throw CancellationError()
                }
                if messageRevision(for: threadId) != cachedMessageRevision {
                    // A detached merge must never write an older snapshot over a
                    // delta that arrived while it was working. Rebase once on the
                    // latest timeline; if it changes again, leave live state alone
                    // and let the canonical reconcile scheduler retry when quiet.
                    cachedMessages = messagesByThread[threadId] ?? []
                    cachedMessageRevision = messageRevision(for: threadId)
                    existingMessages = preparedExistingMessages(
                        cachedMessages,
                        shouldRepairMirroredCanonicalTail: replacesMirroredSourceEpoch
                            || !threadHasActiveOrRunningTurn(threadId)
                    )
                    usedRecentWindow = !replacesMirroredSourceEpoch
                        && shouldForceRefresh
                        && threadHasActiveOrRunningTurn(threadId)
                        && Self.shouldPreferRecentHistoryWindow(
                            existingCount: existingMessages.count,
                            historyCount: historyMessages.count
                        )
                    merged = try await mergeHistoryMessagesOffMainActor(
                        existing: existingMessages,
                        history: historyMessages,
                        activeThreadIDs: Set(activeTurnIdByThread.keys),
                        activeTurnIDs: Set(activeTurnIdByThread.values),
                        runningThreadIDs: runningThreadIDs,
                        preferRecentWindow: usedRecentWindow
                    )
                    guard !Task.isCancelled,
                          isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                        throw CancellationError()
                    }
                    guard messageRevision(for: threadId) == cachedMessageRevision else {
                        markThreadNeedingCanonicalHistoryReconcile(threadId)
                        hydratedThreadIDs.insert(threadId)
                        return .skippedForRunningThread
                    }
                }
                if usedRecentWindow {
                    markThreadNeedingCanonicalHistoryReconcile(threadId)
                }
                guard shouldForceRefresh || !threadHasActiveOrRunningTurn(threadId) else {
                    hydratedThreadIDs.insert(threadId)
                    return .skippedForRunningThread
                }
                if replacesMirroredSourceEpoch {
                    pendingCanonicalSourceReplacementThreadIDs.remove(threadId)
                }

                if loadedProvisionalJsonlFallback {
                    provisionalPaginatedHistoryThreadIDs.insert(threadId)
                    markThreadNeedingCanonicalHistoryReconcile(threadId)
                } else if loadedViaPagination {
                    provisionalPaginatedHistoryThreadIDs.remove(threadId)
                }

                // Litter keeps any already-hydrated local transcript and merges pages into it.
                // Do not shrink a legacy/full local cache down to only the first 5-turn page.
                if !loadedProvisionalJsonlFallback && !threadHasActiveOrRunningTurn(threadId) {
                    if loadedViaPagination {
                        if CodexAsyncUserInputProjection.hasMissingAnswerCandidate(
                            in: merged,
                            canonical: historyMessages
                        ) {
                            scheduleAsyncAnswerVerification(threadId: threadId, delay: 3)
                        }
                    } else if canVerifyAsyncAnswerAbsence(threadId: threadId, threadObject: threadObject),
                        let followUpDelay = CodexAsyncUserInputProjection.reopenRepliesMissingFromCanonicalHistory(
                        &merged,
                        canonical: historyMessages
                    ) {
                        scheduleAsyncAnswerVerification(threadId: threadId, delay: followUpDelay)
                    }
                }
                let nextMessages = merged
                if nextMessages != cachedMessages {
                    messagesByThread[threadId] = nextMessages
                    persistMessages()
                    updateCurrentOutput(for: threadId)
                } else if didUpdateTerminalStates {
                    refreshThreadTimelineState(for: threadId)
                }
                if usedRecentWindow {
                    outcome = .loadedRecentWindow
                    if !threadHasActiveOrRunningTurn(threadId) {
                        scheduleCanonicalHistoryReconcileIfNeeded(for: threadId)
                    }
                } else if outcome.didCompleteCanonicalReconcile, !threadHasActiveOrRunningTurn(threadId) {
                    markThreadCanonicalHistoryReconciled(threadId)
                }
            } else if didUpdateTerminalStates {
                refreshThreadTimelineState(for: threadId)
            }

            guard !Task.isCancelled,
                  isPerThreadRefreshCurrent(for: threadId, generation: refreshGeneration) else {
                throw CancellationError()
            }
            if outcome == .loadedPaginatedWindow, !threadHasActiveOrRunningTurn(threadId) {
                markThreadPaginatedHistorySatisfied(threadId)
            } else if outcome.didCompleteCanonicalReconcile, !threadHasActiveOrRunningTurn(threadId) {
                markThreadCanonicalHistoryReconciled(threadId)
            }
            clearDeferredThreadHistoryErrorIfNeeded(threadId: threadId)
            initialTurnsLoadedByThreadID.insert(threadId)
            hydratedThreadIDs.insert(threadId)
            if !threadHasActiveOrRunningTurn(threadId),
               messagesByThread[threadId]?.contains(where: { $0.asyncUserInput?.status == .queued }) == true {
                Task { @MainActor in
                    await self.flushQueuedAsyncUserInput(threadId: threadId)
                }
            }
            refreshThreadTimelineState(for: threadId)
            return outcome
        }

        threadHistoryLoadTaskByThreadID[threadId] = task
        return try await task.value
    }

    // Extracts context window usage from thread/read response if the runtime includes it.
    func extractContextWindowUsageIfAvailable(threadId: String, threadObject: [String: JSONValue]) {
        guard let usage = extractContextWindowUsage(from: threadObject) else { return }
        contextWindowUsageByThread[threadId] = usage
    }

}
