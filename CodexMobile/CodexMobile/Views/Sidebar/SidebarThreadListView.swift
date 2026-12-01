// FILE: SidebarThreadListView.swift
// Purpose: Renders Activity rows, project/rootless groups, and empty states.
// Layer: View Component
// Exports: SidebarThreadListView

import SwiftUI

struct SidebarThreadListView: View {
    var taskViewMode: SidebarTaskViewMode = .projects
    var activityThreads: [CodexThread] = []
    var isActivityVisible: Bool = true
    var activityRefreshGeneration: Int = 0
    var isFiltering: Bool = false
    let isConnected: Bool
    let isCreatingThread: Bool
    let threads: [CodexThread]
    let groups: [SidebarThreadGroup]
    let selectedThread: CodexThread?
    let bottomContentInset: CGFloat
    var emptyStateTitle: String = "No conversations"
    var emptyFilterTitle: String = "No matching conversations"
    var projectlessRootPaths: [String] = []
    let runBadgeStateByThreadID: [String: CodexThreadRunBadgeState]
    let onSelectThread: (CodexThread) -> Void
    let onCreateThreadInProjectGroup: (SidebarThreadGroup) -> Void
    var onArchiveProjectGroup: ((SidebarThreadGroup) -> Void)? = nil
    var onDeleteProjectGroup: ((SidebarThreadGroup) -> Void)? = nil
    var onManageProjectWorktrees: ((SidebarThreadGroup) -> Void)? = nil
    var onRenameThread: ((CodexThread, String) -> Void)? = nil
    var onPinToggleThread: ((CodexThread) -> Void)? = nil
    var onArchiveToggleThread: ((CodexThread) -> Void)? = nil
    var onDeleteThread: ((CodexThread) -> Void)? = nil
    @Environment(CodexService.self) private var codex
    @AppStorage(SidebarProjectExpansionState.collapsedProjectGroupIDsStorageKey) private var collapsedProjectGroupIDsStorage = ""
    @State private var expandedProjectGroupIDs: Set<String> = []
    @State private var knownProjectGroupIDs: Set<String> = []
    @State private var hasInitializedProjectGroupExpansion = false
    @State private var isPinnedExpanded = true
    @State private var isChatGroupExpanded = true
    // Tracks project sections whose preview cap was manually lifted with Show more.
    @State private var revealedProjectGroupIDs: Set<String> = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {

            if threads.isEmpty && !isFiltering {
                Text(isConnected ? emptyStateTitle : "Connect to view conversations")
                    .foregroundStyle(.secondary)
                    .font(AppFont.subheadline())
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
            } else if (taskViewMode == .activity ? activityThreads.isEmpty : groups.flatMap(\.threads).isEmpty)
                        && isFiltering {
                Text(emptyFilterTitle)
                    .foregroundStyle(.secondary)
                    .font(AppFont.subheadline())
                    .padding(.horizontal, 16)
                    .padding(.top, 20)
            } else if taskViewMode == .activity {
                SidebarActivityListView(
                    threads: activityThreads,
                    isVisible: isActivityVisible,
                    refreshGeneration: activityRefreshGeneration
                ) { thread, totals in
                    threadRow(thread, showsProjectLabel: true, activityDiffTotals: totals)
                }
                .id("\(codex.currentMacScopedPersistenceDeviceId ?? "local"):\(codex.isConnected)")
            } else {
                ForEach(groups) { group in
                    groupSection(group)
                }
            }
        }
        // Keeps the last rows reachable above the floating settings control.
        .padding(.bottom, bottomContentInset)
        .onAppear {
            syncExpandedProjectGroupState()
            syncRevealedProjectGroupState()
            revealSelectedThreadProjectGroup()
        }
        .onChange(of: groups.map(\.id)) { _, _ in
            syncExpandedProjectGroupState()
            syncRevealedProjectGroupState()
            revealSelectedThreadProjectGroup()
        }
        .onChange(of: collapsedProjectGroupIDsStorage) { _, _ in
            withAnimation(.snappy(duration: 0.22)) {
                applyPersistedProjectGroupExpansionState()
            }
        }
        .onChange(of: selectedThread?.id) { _, _ in
            revealSelectedThreadProjectGroup()
        }
    }

    @ViewBuilder
    private func groupSection(_ group: SidebarThreadGroup) -> some View {
        switch group.kind {
        case .pinned:
            pinnedGroupSection(group)
        case .project:
            projectGroupSection(group)
        case .chat:
            chatGroupSection(group)
        }
    }

    private func pinnedGroupSection(_ group: SidebarThreadGroup) -> some View {
        let rootThreads = SidebarProjectThreadPreviewState.rootThreads(in: group.threads)

        return VStack(alignment: .leading, spacing: 0) {
            SidebarPinnedSectionHeader(
                label: group.label,
                isExpanded: isPinnedExpanded,
                onToggle: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isPinnedExpanded.toggle()
                    }
                }
            )

            if isPinnedExpanded {
                SidebarThreadGroupBlock(bottomPadding: 0) {
                    VStack(spacing: 2) {
                        ForEach(rootThreads) { thread in
                            threadRow(thread, isPinnedRow: true)
                        }
                    }
                }
            }
        }
    }

    private func projectGroupSection(_ group: SidebarThreadGroup) -> some View {
        let isExpanded = expandedProjectGroupIDs.contains(group.id)

        // Skip the hierarchy / preview-cap calculations entirely when the
        // group is collapsed. They were previously recomputed on every body
        // pass (selection changes, badge updates, etc.) for every project in
        // the sidebar, which dominated scroll/expand jank for users with many
        // projects.
        return VStack(alignment: .leading, spacing: 0) {
            projectHeader(group)
                .padding(.horizontal)

            if isExpanded {
                // Insertion transition is owned by `SidebarThreadGroupBlock`;
                // the surrounding `withAnimation` in
                // `toggleProjectGroupExpansion` still drives the height fold.
                expandedProjectContent(group)
            }
        }
        // `.clipped()` keeps the disappearing rows from briefly painting over
        // the next project header while SwiftUI animates the height delta.
        .clipped()
    }

    @ViewBuilder
    private func expandedProjectContent(_ group: SidebarThreadGroup) -> some View {
        let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
            for: group,
            selectedThread: selectedThread,
            isFiltering: isFiltering,
            manuallyExpandedGroupIDs: revealedProjectGroupIDs
        )
        let shouldShowMoreButton = SidebarProjectThreadPreviewState.shouldShowMoreButton(
            for: group,
            selectedThread: selectedThread,
            isFiltering: isFiltering,
            manuallyExpandedGroupIDs: revealedProjectGroupIDs
        )

        // `bottomPadding: 0` keeps the gap between two adjacent project
        // sections constant regardless of whether the upper one is expanded
        // or collapsed — the next project header already provides the
        // spacing via its `.padding(.top, 18)`. Without this, an expanded
        // section added ~14pt of extra margin under its card, making the
        // sidebar visually "jump" each time a folder was toggled.
        SidebarThreadGroupBlock(bottomPadding: 0) {
            VStack(spacing: 2) {
                ForEach(visibleRootThreads) { thread in
                    threadRow(thread)
                }

                if shouldShowMoreButton {
                    let totalRootCount = SidebarProjectThreadPreviewState.rootThreads(in: group.threads).count
                    let hiddenCount = totalRootCount - visibleRootThreads.count
                    SidebarProjectShowMoreButton(hiddenCount: hiddenCount) {
                        revealedProjectGroupIDs.insert(group.id)
                    }
                }
            }
        }
    }

    private func projectHeader(_ group: SidebarThreadGroup) -> some View {
        SidebarProjectSectionHeader(
            group: group,
            isExpanded: expandedProjectGroupIDs.contains(group.id),
            isConnected: isConnected,
            isCreatingThread: isCreatingThread,
            onToggle: { toggleProjectGroupExpansion(group.id) },
            onCreate: { onCreateThreadInProjectGroup(group) },
            onArchive: onArchiveProjectGroup.map { handler in { handler(group) } },
            onDelete: onDeleteProjectGroup.map { handler in { handler(group) } },
            onManageWorktrees: group.kind == .project && group.iconSystemName != "remodex.worktree"
                ? onManageProjectWorktrees.map { handler in { handler(group) } }
                : nil
        )
    }

    // Rootless chats reuse the project header so the icon + label + new-chat
    // affordance reads consistently. Toggling collapses just this section; the
    // create button calls back into the parent's rootless chat creator.
    private func chatGroupSection(_ group: SidebarThreadGroup) -> some View {
        let rootThreads = SidebarProjectThreadPreviewState.rootThreads(in: group.threads)

        return VStack(alignment: .leading, spacing: 0) {
            SidebarProjectSectionHeader(
                group: group,
                isExpanded: isChatGroupExpanded,
                isConnected: isConnected,
                isCreatingThread: isCreatingThread,
                onToggle: {
                    withAnimation(.snappy(duration: 0.22)) {
                        isChatGroupExpanded.toggle()
                    }
                },
                onCreate: { onCreateThreadInProjectGroup(group) }
            )
            .padding(.horizontal)

            if isChatGroupExpanded {
                // Same `bottomPadding: 0` rationale as project sections:
                // the next sibling header owns the inter-section spacing,
                // so expanding/collapsing the rootless Chats block should
                // not shift everything below it.
                SidebarThreadGroupBlock(bottomPadding: 0) {
                    VStack(spacing: 2) {
                        ForEach(rootThreads) { thread in
                            threadRow(thread)
                        }
                    }
                }
            }
        }
        .clipped()
    }

    private func threadRow(
        _ thread: CodexThread,
        isPinnedRow: Bool = false,
        showsProjectLabel: Bool = false,
        activityDiffTotals: GitDiffTotals? = nil
    ) -> some View {
        let isSelected = selectedThread?.id == thread.id

        return SidebarThreadRowView(
            taskViewMode: taskViewMode,
            activityDiffTotals: activityDiffTotals,
            thread: thread,
            isSelected: isSelected,
            runBadgeState: runBadgeStateByThreadID[thread.id],
            isPinned: codex.isThreadPinned(thread.id),
            pinnedProjectLabel: (isPinnedRow || showsProjectLabel) && !SidebarThreadGrouping.isRootlessChatThread(
                thread,
                projectlessRootPaths: projectlessRootPaths
            )
                ? (taskViewMode == .activity
                    ? thread.projectGroupPath.map { $0.pathDisplayName }
                    : thread.projectDisplayName)
                : nil,
            onTap: {
                onSelectThread(thread)
            },
            onRename: onRenameThread.map { handler in { newName in handler(thread, newName) } },
            onPinToggle: onPinToggleThread.map { handler in { handler(thread) } },
            onArchiveToggle: onArchiveToggleThread.map { handler in { handler(thread) } },
            onDelete: onDeleteThread.map { handler in { handler(thread) } }
        )
    }

    private func toggleProjectGroupExpansion(_ groupID: String) {
        withAnimation(.snappy(duration: 0.22)) {
            var persistedCollapsedGroupIDs = SidebarProjectExpansionState.decodePersistedGroupIDs(
                collapsedProjectGroupIDsStorage
            )
            if expandedProjectGroupIDs.contains(groupID) {
                expandedProjectGroupIDs.remove(groupID)
                revealedProjectGroupIDs.remove(groupID)
                persistedCollapsedGroupIDs.insert(groupID)
            } else {
                expandedProjectGroupIDs.insert(groupID)
                persistedCollapsedGroupIDs.remove(groupID)
            }
            collapsedProjectGroupIDsStorage = SidebarProjectExpansionState.encodePersistedGroupIDs(
                persistedCollapsedGroupIDs
            )
        }
    }

    // Keep project sections expanded after regrouping so live updates do not collapse the sidebar.
    private func syncExpandedProjectGroupState() {
        let nextState = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: expandedProjectGroupIDs,
            knownGroupIDs: knownProjectGroupIDs,
            visibleGroups: groups,
            hasInitialized: hasInitializedProjectGroupExpansion,
            persistedCollapsedGroupIDs: SidebarProjectExpansionState.decodePersistedGroupIDs(
                collapsedProjectGroupIDsStorage
            )
        )
        expandedProjectGroupIDs = nextState.expandedGroupIDs
        knownProjectGroupIDs = nextState.knownGroupIDs
        hasInitializedProjectGroupExpansion = true
    }

    // Applies bulk changes from the chip-row control immediately; regular sync
    // preserves in-memory folds, while this treats AppStorage as the source of truth.
    private func applyPersistedProjectGroupExpansionState() {
        let visibleProjectGroupIDs = SidebarProjectExpansionState.projectGroupIDs(in: groups)
        let persistedCollapsedGroupIDs = SidebarProjectExpansionState.decodePersistedGroupIDs(
            collapsedProjectGroupIDsStorage
        )

        expandedProjectGroupIDs = visibleProjectGroupIDs.subtracting(persistedCollapsedGroupIDs)
        knownProjectGroupIDs = visibleProjectGroupIDs
        hasInitializedProjectGroupExpansion = true
        revealedProjectGroupIDs = revealedProjectGroupIDs.intersection(expandedProjectGroupIDs)
    }

    // Keeps Show more expansion state only for project groups that still exist on screen.
    private func syncRevealedProjectGroupState() {
        let visibleProjectGroupIDs = SidebarProjectExpansionState.projectGroupIDs(in: groups)
        revealedProjectGroupIDs = revealedProjectGroupIDs.intersection(visibleProjectGroupIDs)
    }

    // Keeps an externally selected thread visible without re-opening unrelated project groups.
    private func revealSelectedThreadProjectGroup() {
        if let selectedGroupID = SidebarProjectExpansionState.groupIDContainingSelectedThread(
            selectedThread,
            in: groups
        ),
           SidebarProjectExpansionState.shouldAutoRevealSelectedGroup(
               selectedGroupID,
               persistedCollapsedGroupIDs: SidebarProjectExpansionState.decodePersistedGroupIDs(
                   collapsedProjectGroupIDsStorage
               )
        ) {
            expandedProjectGroupIDs.insert(selectedGroupID)
        }
    }

}

// MARK: - Preview fixtures (UI iteration)
//
// Mirrors the screenshot layout: a Pinned section and two project sections
// (`omnara-voice` and `phodex-bridge`) with several chats each. Edit
// `SidebarThreadGroupBlock` to iterate on the block look; this preview will
// reflect changes without needing to launch the simulator.

private enum SidebarThreadListPreviewFixtures {
    static let now = Date()

    static func ago(_ minutes: Int) -> Date {
        now.addingTimeInterval(TimeInterval(-minutes * 60))
    }

    static let pinnedThread = CodexThread(
        id: "pinned-1",
        title: "Investigate flaky tests",
        createdAt: ago(720),
        updatedAt: ago(8),
        cwd: "/Users/dev/phodex-bridge"
    )

    static let omnaraThreads: [CodexThread] = [
        CodexThread(id: "om-1", title: "Create Landing Page with AI Stuff", createdAt: ago(180), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-2", title: "Create Landing Page with AI Stuff", createdAt: ago(170), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-3", title: "Landing Page", createdAt: ago(160), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-4", title: "App's UI", createdAt: ago(150), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-5", title: "Backend", createdAt: ago(140), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
    ]

    static let bridgeThreads: [CodexThread] = [
        CodexThread(id: "br-1", title: "Investigate flaky tests", createdAt: ago(800), updatedAt: ago(8), cwd: "/Users/dev/phodex-bridge"),
        CodexThread(id: "br-2", title: "Refactor relay session store", createdAt: ago(900), updatedAt: ago(45), cwd: "/Users/dev/phodex-bridge"),
        CodexThread(id: "br-3", title: "Wire QR pairing flow", createdAt: ago(1500), updatedAt: ago(220), cwd: "/Users/dev/phodex-bridge"),
    ]

    static let allThreads: [CodexThread] =
        [pinnedThread] + omnaraThreads + bridgeThreads

    static let groups: [SidebarThreadGroup] = [
        SidebarThreadGroup(
            id: "pinned",
            label: String(localized: "Pinned"),
            kind: .pinned,
            sortDate: ago(8),
            projectPath: nil,
            threads: [pinnedThread]
        ),
        SidebarThreadGroup(
            id: "/Users/dev/omnara-voice",
            label: "omnara-voice",
            kind: .project,
            sortDate: ago(2),
            projectPath: "/Users/dev/omnara-voice",
            threads: omnaraThreads
        ),
        SidebarThreadGroup(
            id: "/Users/dev/phodex-bridge",
            label: "phodex-bridge",
            kind: .project,
            sortDate: ago(8),
            projectPath: "/Users/dev/phodex-bridge",
            threads: bridgeThreads
        ),
    ]

    static let runBadges: [String: CodexThreadRunBadgeState] = [
        "om-1": .running,
        "om-3": .ready,
        "br-1": .waitingOnUser,
        "br-2": .ready,
    ]

}

@MainActor
@ViewBuilder
private func sidebarThreadBlockPreviewBody(taskViewMode: SidebarTaskViewMode = .projects) -> some View {
    ScrollView {
        SidebarThreadListView(
            taskViewMode: taskViewMode,
            activityThreads: SidebarThreadGrouping.activityThreads(
                from: SidebarThreadListPreviewFixtures.allThreads,
                runBadgeStateByThreadID: SidebarThreadListPreviewFixtures.runBadges
            ),
            isConnected: true,
            isCreatingThread: false,
            threads: SidebarThreadListPreviewFixtures.allThreads,
            groups: SidebarThreadListPreviewFixtures.groups,
            selectedThread: SidebarThreadListPreviewFixtures.omnaraThreads[2],
            bottomContentInset: 80,
            runBadgeStateByThreadID: SidebarThreadListPreviewFixtures.runBadges,
            onSelectThread: { _ in },
            onCreateThreadInProjectGroup: { _ in },
            onRenameThread: { _, _ in },
            onPinToggleThread: { _ in },
            onArchiveToggleThread: { _ in },
            onDeleteThread: { _ in }
        )
    }
    .background(Color(.systemBackground))
    .environment(CodexService())
}

#Preview("Sidebar Thread Block — Dark") {
    sidebarThreadBlockPreviewBody()
        .preferredColorScheme(.dark)
}

#Preview("Sidebar Thread Block — Light") {
    sidebarThreadBlockPreviewBody()
        .preferredColorScheme(.light)
}

#Preview("Sidebar Activity") {
    sidebarThreadBlockPreviewBody(taskViewMode: .activity)
}
