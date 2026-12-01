// FILE: RemodexDisplayIslandCoordinator.swift
// Purpose: Owns Remodex Live Activity state, coalescing, and expiration.
// Layer: Service

import ActivityKit
import Foundation
import Observation

struct RemodexDisplayIslandReasoning {
    let turnId: String?
    let itemId: String?
    let runGeneration: Int
    let orderIndex: Int
    var partIndex: Int?
    var text: String
}

extension CodexService {
    // Timeline thinking rows can also contain raw reasoning. Only protocol summary
    // fields and summary events reach this transient Live Activity cache.
    func recordDisplayIslandReasoning(
        threadId: String,
        turnId: String?,
        itemId: String?,
        partIndex: Int?,
        text: String,
        isSnapshot: Bool
    ) {
        let activeTurnId = activeTurnIdByThread[threadId]
        guard threadHasActiveOrRunningTurn(threadId),
              activeTurnId == nil || turnId == activeTurnId,
              turnTerminalState(for: turnId, threadId: threadId) == nil,
              !text.isEmpty else { return }

        let timeline = timelineState(for: threadId)
        let generation = runStartGenerationByThread[threadId] ?? 0
        let incomingText = RemodexDisplayIslandText.boundedPrefix(text)
        if var previous = timeline.displayIslandReasoning,
           previous.runGeneration == generation,
           previous.itemId == itemId,
           previous.turnId == nil || previous.turnId == turnId {
            guard isSnapshot || previous.partIndex != nil else { return }
            if let partIndex, let previousPartIndex = previous.partIndex,
               partIndex < previousPartIndex { return }
            let next = if isSnapshot || previous.partIndex != partIndex {
                incomingText
            } else if previous.text.utf8.count >= RemodexDisplayIslandText.sourceByteLimit - 3 {
                previous.text
            } else {
                RemodexDisplayIslandText.boundedPrefix(
                    mergeAssistantDelta(existingText: previous.text, incomingDelta: incomingText)
                )
            }
            guard previous.text != next || previous.partIndex != partIndex else { return }
            previous.partIndex = partIndex
            previous.text = next
            timeline.displayIslandReasoning = previous
            return
        }

        // Use row order when a reasoning item already exists, including late
        // summary snapshots. Otherwise reserve its place before the row flush.
        let orderIndex = itemId.flatMap { itemId in
            timeline.renderSnapshot.messages.reversed().prefix(64).first {
                $0.kind == .thinking && $0.itemId == itemId && $0.turnId == turnId
            }?.orderIndex
        } ?? CodexMessageOrderCounter.next()
        if let previous = timeline.displayIslandReasoning,
           previous.runGeneration == generation,
           previous.turnId == turnId,
           previous.orderIndex > orderIndex { return }
        timeline.displayIslandReasoning = RemodexDisplayIslandReasoning(
            turnId: turnId,
            itemId: itemId,
            runGeneration: generation,
            orderIndex: orderIndex,
            partIndex: partIndex,
            text: incomingText
        )
    }
}

private enum RemodexDisplayIslandText {
    static let sourceByteLimit = 768
    private static let previewByteLimit = 160

    static func boundedPrefix(_ text: String, byteLimit: Int = sourceByteLimit) -> String {
        let bytes = text.utf8
        var end = bytes.index(bytes.startIndex, offsetBy: byteLimit, limitedBy: bytes.endIndex) ?? bytes.endIndex
        while end != bytes.endIndex, (bytes[end] & 0xC0) == 0x80 {
            end = bytes.index(before: end)
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    static func preview(from text: String) -> String? {
        let prefix = boundedPrefix(text)
            .replacingOccurrences(of: #"(?s)<!--.*?(?:-->|$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?ms)^[ \t]*(```|~~~).*?(?:^[ \t]*\1[^\n]*(?:\n|\z)|\z)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"!?\[([^\]\n]*)\]\([^\n)]*(?:\)|$)"#, with: "$1", options: .regularExpression)
        let candidate = prefix.split(whereSeparator: \.isNewline)
            .map {
                $0.replacingOccurrences(of: #"^\s*(?:#{1,6}\s+|>\s*|[-+•]\s+)"#, with: "", options: .regularExpression)
            }
            .joined(separator: " ")
        let attributed = try? AttributedString(
            markdown: candidate,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        let plainText = attributed.map { String($0.characters) } ?? candidate
        let compact = plainText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let excerpt = boundedPrefix(compact, byteLimit: previewByteLimit)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard excerpt.contains(where: { $0.isLetter || $0.isNumber || $0.isSymbol }) else { return nil }
        return excerpt == compact ? excerpt : "\(excerpt)…"
    }
}

struct RemodexDisplayIslandSnapshot: Equatable {
    let runningConversations: [RemodexDisplayIslandConversation]
    let runningConversationCount: Int
    let completedConversations: [RemodexDisplayIslandConversation]
    let failedConversations: [RemodexDisplayIslandConversation]
    let nextExpirationDate: Date?

    var isEmpty: Bool {
        runningConversations.isEmpty && completedConversations.isEmpty && failedConversations.isEmpty
    }
}

@MainActor
final class RemodexDisplayIslandCoordinator {
    private static let maxDisplayedConversations = CodexRunCompletionEvent.maxRetainedPerResult
    private static let syncDelayNanoseconds: UInt64 = 350_000_000
    private static let previewSyncDelayNanoseconds: UInt64 = 2_000_000_000
    private static let completedLifetime: TimeInterval = 5 * 60
    private static let failedLifetime: TimeInterval = 15 * 60
    private static let defaultStaleInterval: TimeInterval = 30 * 60
    private static let staleRefreshLeadTime: TimeInterval = 60
    private static let runningStartRetentionInterval: TimeInterval = 2 * 60 * 60
    // Failsafe: a running row that never received a terminal event must not tick
    // forever; past this age it is dropped from the activity instead.
    private static let maxRunningRowLifetime: TimeInterval = 4 * 60 * 60

    private var activityID: String?
    private var lastSnapshot: RemodexDisplayIslandSnapshot?
    private var lastActivityStaleDate: Date?
    private var scheduledSyncTask: Task<Void, Never>?
    private var previewSyncTask: Task<Void, Never>?
    private var timedSyncTask: Task<Void, Never>?
    private var observedTimelineIDs: Set<ObjectIdentifier> = []
    private var timelineObservationGeneration = 0
    private var isSyncing = false
    private var syncRequestedWhileApplying = false

    private var runningStartedAtByThread: [String: Date] = [:]
    private var runningLastSeenAtByThread: [String: Date] = [:]

    func clearOutcome(for threadId: String, codex: CodexService) {
        codex.recentRunCompletionEventsByThread.removeValue(forKey: threadId)
    }

    func sync(codex: CodexService, immediately: Bool = false) {
        if immediately {
            scheduledSyncTask?.cancel()
            scheduledSyncTask = nil
            Task { @MainActor [weak self, weak codex] in
                guard let self, let codex else {
                    return
                }
                await self.performSync(codex: codex)
            }
            return
        }

        scheduledSyncTask?.cancel()
        scheduledSyncTask = Task { @MainActor [weak self, weak codex] in
            try? await Task.sleep(nanoseconds: Self.syncDelayNanoseconds)
            guard !Task.isCancelled, let self, let codex else {
                return
            }
            await self.performSync(codex: codex)
        }
    }

    // Sampling streamed content here keeps timeline changes out of the root
    // SwiftUI body. Rearming after publication coalesces bursts into one update.
    private func observeRunningTimelines(codex: CodexService) {
        let timelines = currentRunningThreadIDs(codex: codex).map { codex.timelineState(for: $0) }
        let identities = Set(timelines.map(ObjectIdentifier.init))
        guard identities != observedTimelineIDs else { return }
        observedTimelineIDs = identities
        timelineObservationGeneration += 1
        guard !timelines.isEmpty else { return }
        let generation = timelineObservationGeneration
        withObservationTracking {
            for timeline in timelines {
                _ = timeline.renderSnapshot.timelineChangeToken
                _ = timeline.displayIslandReasoning
            }
        } onChange: { [weak self, weak codex] in
            Task { @MainActor [weak self, weak codex] in
                guard let self, let codex, self.timelineObservationGeneration == generation else { return }
                self.observedTimelineIDs.removeAll()
                self.previewSyncTask = Task { @MainActor [weak self, weak codex] in
                    try? await Task.sleep(nanoseconds: Self.previewSyncDelayNanoseconds)
                    guard !Task.isCancelled, let self, let codex else { return }
                    self.previewSyncTask = nil
                    await self.performSync(codex: codex)
                }
            }
        }
    }

    private func performSync(codex: CodexService) async {
        guard !isSyncing else {
            syncRequestedWhileApplying = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            syncRequestedWhileApplying = false
            previewSyncTask?.cancel()
            previewSyncTask = nil
            observeRunningTimelines(codex: codex)
            let now = Date()
            let snapshot = makeReconciledSnapshot(codex: codex, now: now)
            await apply(snapshot: snapshot, now: now)
            scheduleNextTimedSyncIfNeeded(codex: codex, snapshot: snapshot, now: now)
        } while syncRequestedWhileApplying
    }

    // Reconciles transient run/outcome caches before producing ActivityKit content.
    func makeReconciledSnapshot(codex: CodexService, now: Date) -> RemodexDisplayIslandSnapshot {
        reconcileCompletions(codex: codex, now: now)
        return makeSnapshot(codex: codex, now: now)
    }

    private func reconcileCompletions(codex: CodexService, now: Date) {
        hydrateRunningStartsFromCurrentActivity(now: now)

        let currentRunningIDs = currentRunningThreadIDs(codex: codex)
        let visibleThreadIDs = visibleThreadIDs(codex: codex)
        let activeThreadIDs = currentActiveThreadIDs(codex: codex)
        let terminalStates = codex.latestTurnTerminalStateByThread

        for threadId in currentRunningIDs where runningStartedAtByThread[threadId] == nil {
            runningStartedAtByThread[threadId] = now
        }
        for threadId in currentRunningIDs {
            runningLastSeenAtByThread[threadId] = now
        }
        pruneRunningStarts(
            currentRunningIDs: currentRunningIDs,
            visibleThreadIDs: visibleThreadIDs,
            terminalStates: terminalStates,
            now: now
        )

        // A terminal state or banner may come from history. Only the shared,
        // admitted completion events can produce a new Live Activity outcome.
        let recentCompletions = codex.recentRunCompletionEventsByThread.filter { threadId, event in
            let expectedState: CodexTurnTerminalState = event.result == .completed ? .completed : .failed
            return visibleThreadIDs.contains(threadId)
                && !currentRunningIDs.contains(threadId)
                && !activeThreadIDs.contains(threadId)
                && (terminalStates[threadId] == nil || terminalStates[threadId] == expectedState)
                && now.timeIntervalSince(event.receivedAt) < outcomeLifetime(for: event.result)
        }
        if recentCompletions != codex.recentRunCompletionEventsByThread {
            codex.recentRunCompletionEventsByThread = recentCompletions
        }
    }

    private func outcomeLifetime(for result: CodexRunCompletionResult) -> TimeInterval {
        result == .completed ? Self.completedLifetime : Self.failedLifetime
    }

    private func pruneRunningStarts(
        currentRunningIDs: Set<String>,
        visibleThreadIDs: Set<String>,
        terminalStates: [String: CodexTurnTerminalState],
        now: Date
    ) {
        let retainedThreadIDs = Set(runningStartedAtByThread.keys.filter { threadId in
            guard visibleThreadIDs.contains(threadId) else {
                return false
            }
            if currentRunningIDs.contains(threadId) {
                return true
            }
            if terminalStates[threadId] != nil {
                return false
            }
            guard let lastSeenAt = runningLastSeenAtByThread[threadId] else {
                return false
            }
            return now.timeIntervalSince(lastSeenAt) < Self.runningStartRetentionInterval
        })

        runningStartedAtByThread = runningStartedAtByThread.filter { threadId, _ in
            retainedThreadIDs.contains(threadId)
        }
        runningLastSeenAtByThread = runningLastSeenAtByThread.filter { threadId, _ in
            retainedThreadIDs.contains(threadId)
        }
    }

    private func makeSnapshot(codex: CodexService, now: Date) -> RemodexDisplayIslandSnapshot {
        let currentRunningIDs = currentRunningThreadIDs(codex: codex)
        let runningConversations = currentRunningIDs
            .filter { threadId in
                guard let runningStartedAt = runningStartedAtByThread[threadId] else {
                    return true
                }
                return now.timeIntervalSince(runningStartedAt) < Self.maxRunningRowLifetime
            }
            .compactMap { threadId -> RemodexDisplayIslandConversation? in
                let (state, preview) = runningPresentation(for: threadId, codex: codex)
                return conversation(
                    threadId: threadId,
                    state: state,
                    runningStartedAt: runningStartedAtByThread[threadId],
                    preview: preview,
                    codex: codex
                )
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }

        let recentCompletions = codex.recentRunCompletionEventsByThread.sorted {
            if $0.value.receivedAt != $1.value.receivedAt {
                return $0.value.receivedAt > $1.value.receivedAt
            }
            return $0.key < $1.key
        }
        let completedConversations = recentCompletions.filter { $0.value.result == .completed }.compactMap { threadId, _ in
            conversation(threadId: threadId, state: .ready, codex: codex)
        }
        let failedConversations = recentCompletions.filter { $0.value.result == .failed }.compactMap { threadId, _ in
            conversation(threadId: threadId, state: .failed, codex: codex)
        }

        return RemodexDisplayIslandSnapshot(
            runningConversations: Array(runningConversations.prefix(Self.maxDisplayedConversations)),
            runningConversationCount: runningConversations.count,
            completedConversations: Array(completedConversations.prefix(Self.maxDisplayedConversations)),
            failedConversations: Array(failedConversations.prefix(Self.maxDisplayedConversations)),
            nextExpirationDate: nextExpirationDate(codex: codex, now: now, currentRunningIDs: currentRunningIDs)
        )
    }

    private func currentRunningThreadIDs(codex: CodexService) -> Set<String> {
        codex.runningThreadIDs
            .union(Set(codex.activeTurnIdByThread.keys))
            .intersection(visibleThreadIDs(codex: codex))
    }

    private func visibleThreadIDs(codex: CodexService) -> Set<String> {
        Set(codex.threads.map(\.id))
    }

    private func currentActiveThreadIDs(codex: CodexService) -> Set<String> {
        guard let activeThreadId = codex.activeThreadId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !activeThreadId.isEmpty else {
            return []
        }

        return [activeThreadId]
    }

    private func runningPresentation(
        for threadId: String,
        codex: CodexService
    ) -> (RemodexDisplayIslandConversationState, RemodexDisplayIslandConversation.Preview?) {
        let timeline = codex.timelineState(for: threadId)
        let turnId = codex.activeTurnIdByThread[threadId]
        var reasoning = timeline.displayIslandReasoning
        if let candidate = reasoning,
           candidate.runGeneration != (codex.runStartGenerationByThread[threadId] ?? 0)
            || (turnId != nil && candidate.turnId != nil && candidate.turnId != turnId)
            || codex.turnTerminalState(for: candidate.turnId, threadId: threadId) != nil {
            reasoning = nil
        }

        var response: (text: String, orderIndex: Int)?
        var state = RemodexDisplayIslandConversationState.running
        for message in timeline.renderSnapshot.messages.reversed().prefix(64) {
            if message.role == .user {
                if reasoning.map({ $0.orderIndex <= message.orderIndex }) == true {
                    reasoning = nil
                }
                break
            }
            guard message.role == .assistant && message.kind == .chat else { continue }
            if let turnId {
                guard message.turnId == turnId || (message.turnId == nil && message.isStreaming) else { continue }
            } else {
                // The per-thread fallback may precede discovery of the turn ID.
                // Streaming rows are live even if the freshly opened turn is empty.
                guard message.isStreaming
                    || (message.turnId == nil && message.createdAt >= (runningStartedAtByThread[threadId] ?? .distantFuture))
                else { continue }
            }
            if message.isStreaming, message.assistantPhase == "final_answer", !message.text.isEmpty {
                state = .finishing
            }
            if response == nil, let text = RemodexDisplayIslandText.preview(from: message.text) {
                response = (text, message.orderIndex)
            }
        }

        if let reasoning, reasoning.orderIndex > (response?.orderIndex ?? Int.min),
           let text = RemodexDisplayIslandText.preview(from: reasoning.text) {
            return (state, .init(source: .reasoning, text: text))
        }
        return (state, response.map { .init(source: .response, text: $0.text) })
    }

    private func conversation(
        threadId: String,
        state: RemodexDisplayIslandConversationState,
        runningStartedAt: Date? = nil,
        preview: RemodexDisplayIslandConversation.Preview? = nil,
        codex: CodexService
    ) -> RemodexDisplayIslandConversation? {
        let thread = codex.threads.first { $0.id == threadId }
        let rawTitle = thread?.displayTitle ?? CodexThread.defaultDisplayTitle
        let title = RemodexDisplayIslandText.boundedPrefix(rawTitle, byteLimit: 112)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = RemodexDisplayIslandText.boundedPrefix(detail(for: thread), byteLimit: 48)

        return RemodexDisplayIslandConversation(
            id: threadId,
            title: title.isEmpty ? CodexThread.defaultDisplayTitle : title,
            detail: detail,
            state: state.rawValue,
            runningStartedAt: runningStartedAt,
            preview: preview
        )
    }

    private func detail(for thread: CodexThread?) -> String {
        guard let cwd = thread?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty else {
            return "Remodex"
        }

        let lastPathComponent = cwd.pathDisplayName
        return lastPathComponent.isEmpty ? "Remodex" : lastPathComponent
    }

    private func nextExpirationDate(codex: CodexService, now: Date, currentRunningIDs: Set<String>) -> Date? {
        let outcomeExpiration = codex.recentRunCompletionEventsByThread.values
            .map { $0.receivedAt.addingTimeInterval(outcomeLifetime(for: $0.result)) }
            .filter { $0 > now }
            .min()
        // Running rows expire too, so a stuck run re-syncs (and drops) at its cap
        // instead of ticking until the system-wide Live Activity limit.
        let runningExpiration = currentRunningIDs
            .compactMap { runningStartedAtByThread[$0]?.addingTimeInterval(Self.maxRunningRowLifetime) }
            .filter { $0 > now }
            .min()

        return [outcomeExpiration, runningExpiration]
            .compactMap { $0 }
            .min()
    }

    private func scheduleNextTimedSyncIfNeeded(
        codex: CodexService,
        snapshot: RemodexDisplayIslandSnapshot,
        now: Date
    ) {
        timedSyncTask?.cancel()
        guard let nextSyncDate = nextTimedSyncDate(for: snapshot, now: now) else {
            timedSyncTask = nil
            return
        }

        let delay = max(0, nextSyncDate.timeIntervalSince(now))
        let nanoseconds = UInt64(delay * 1_000_000_000)
        timedSyncTask = Task { @MainActor [weak self, weak codex] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self, let codex else {
                return
            }
            self.sync(codex: codex, immediately: true)
        }
    }

    // Timed syncs handle both outcome expiry and quiet-running staleDate refreshes.
    private func nextTimedSyncDate(for snapshot: RemodexDisplayIslandSnapshot, now: Date) -> Date? {
        [
            snapshot.nextExpirationDate,
            staleDeadlineRefreshDate(for: snapshot, now: now),
        ]
        .compactMap { $0 }
        .filter { $0 > now }
        .min()
    }

    private func staleDeadlineRefreshDate(for snapshot: RemodexDisplayIslandSnapshot, now: Date) -> Date? {
        guard !snapshot.runningConversations.isEmpty else {
            return nil
        }

        let refreshDate = activityStaleDate(for: snapshot, now: now)
            .addingTimeInterval(-Self.staleRefreshLeadTime)
        return refreshDate > now ? refreshDate : nil
    }

    private func hydrateRunningStartsFromCurrentActivity(now: Date) {
        guard let activity = currentActivity else {
            return
        }

        for conversation in activity.content.state.runningConversations {
            guard let runningStartedAt = conversation.runningStartedAt else {
                continue
            }
            if let existingStartedAt = runningStartedAtByThread[conversation.id] {
                runningStartedAtByThread[conversation.id] = min(existingStartedAt, runningStartedAt)
            } else {
                runningStartedAtByThread[conversation.id] = runningStartedAt
            }
            runningLastSeenAtByThread[conversation.id] = now
        }
    }

    private func apply(snapshot: RemodexDisplayIslandSnapshot, now: Date) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            await endAllActivities()
            lastSnapshot = nil
            return
        }

        guard !snapshot.isEmpty else {
            await endAllActivities()
            lastSnapshot = nil
            return
        }

        // nextExpirationDate can sit hours away (running-row cap); staleDate must
        // still trip after defaultStaleInterval so the widget stops faking live
        // progress when the app is suspended and updates stop.
        let staleDate = activityStaleDate(for: snapshot, now: now)
        let activity = currentActivity
        guard snapshot != lastSnapshot
                || activity == nil
                || shouldRefreshActivityStaleDate(staleDate, now: now) else {
            return
        }

        var state = RemodexDisplayIslandAttributes.ContentState(
            runningConversations: snapshot.runningConversations,
            completedConversations: snapshot.completedConversations,
            failedConversations: snapshot.failedConversations,
            updatedAt: now,
            runningConversationCount: snapshot.runningConversationCount
        )
        // ActivityKit allows 4 KB for attributes and content combined. Preserve
        // statuses if escaped text or multiple concurrent runs fill the budget.
        if state.runningConversations.contains(where: { $0.preview != nil }),
           let encodedState = try? JSONEncoder().encode(state),
           encodedState.count > 3_500 {
            for index in state.runningConversations.indices {
                state.runningConversations[index].preview = nil
            }
        }
        let content = ActivityContent(
            state: state,
            staleDate: staleDate
        )

        var didApplyActivityContent = false
        if let activity {
            await activity.update(content)
            activityID = activity.id
            didApplyActivityContent = true
        } else {
            do {
                let activity = try Activity<RemodexDisplayIslandAttributes>.request(
                    attributes: RemodexDisplayIslandAttributes(title: "Remodex"),
                    content: content,
                    pushType: nil
                )
                activityID = activity.id
                didApplyActivityContent = true
            } catch {
                activityID = nil
            }
        }

        if didApplyActivityContent {
            lastActivityStaleDate = staleDate
        }
        lastSnapshot = snapshot
    }

    private func activityStaleDate(for snapshot: RemodexDisplayIslandSnapshot, now: Date) -> Date {
        min(
            snapshot.nextExpirationDate ?? .distantFuture,
            now.addingTimeInterval(Self.defaultStaleInterval)
        )
    }

    private func shouldRefreshActivityStaleDate(_ staleDate: Date, now: Date) -> Bool {
        guard let lastActivityStaleDate else {
            return true
        }

        return lastActivityStaleDate <= now.addingTimeInterval(Self.staleRefreshLeadTime)
            || staleDate < lastActivityStaleDate
    }

    private var currentActivity: Activity<RemodexDisplayIslandAttributes>? {
        if let activityID,
           let matchingActivity = Activity<RemodexDisplayIslandAttributes>.activities.first(where: { $0.id == activityID }) {
            return matchingActivity
        }

        return Activity<RemodexDisplayIslandAttributes>.activities.first
    }

    private func endAllActivities() async {
        for activity in Activity<RemodexDisplayIslandAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        activityID = nil
        lastActivityStaleDate = nil
    }
}
