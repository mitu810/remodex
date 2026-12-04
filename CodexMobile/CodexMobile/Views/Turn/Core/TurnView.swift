// FILE: TurnView.swift
// Purpose: Orchestrates turn screen composition, wiring service state to timeline + composer components.
// Layer: View
// Exports: TurnView
// Depends on: CodexService, TurnViewModel, TurnConversationContainerView, TurnComposerHostView, TurnViewAlertModifier, TurnViewLifecycleModifier

import SwiftUI
import PhotosUI
import UIKit

// The handoff and fork dialogs are mutually exclusive overlays that share the
// same worktree creation surface.
enum TurnWorktreeOverlayRoute: Equatable {
    case handoff
    case fork
}

private enum TurnFullScreenCoverRoute: Identifiable {
    case camera
    case workspaceFilePreview(WorkspaceFilePreviewRequest)
    case visualizationPreview(AssistantVisualizationPreviewRequest)

    var id: String {
        switch self {
        case .camera:
            return "camera"
        case .workspaceFilePreview(let request):
            return "workspace-file-\(request.id)"
        case .visualizationPreview(let request):
            return "visualization-\(request.id)"
        }
    }
}

private enum TurnSheetRoute: Identifiable {
    case threadPath
    case status
    case goal
    case voiceSetup
    case repositoryDiff(TurnDiffPresentation)
    case assistantRevert

    var id: String {
        switch self {
        case .threadPath:
            return "thread-path"
        case .status:
            return "status"
        case .goal:
            return "goal"
        case .voiceSetup:
            return "voice-setup"
        case .repositoryDiff(let presentation):
            return "repository-diff-\(presentation.id)"
        case .assistantRevert:
            return "assistant-revert"
        }
    }
}

struct TurnView: View {
    let thread: CodexThread
    let isWakingMacDisplayRecovery: Bool
    private let initiallyAwaitingAssistantResponse: Bool
    private let onInitialAssistantResponseTrackingConsumed: (() -> Void)?
    var onOpenTerminal: ((String?) -> Void)? = nil

    @Environment(CodexService.self) var codex
    @Environment(SubscriptionService.self) private var subscriptions
    @Environment(\.openURL) var openURL
    @Environment(\.reconnectAction) var reconnectAction
    @Environment(\.wakeMacDisplayAction) var wakeMacDisplayAction
    @Environment(\.scenePhase) var scenePhase
    @State var viewModel: TurnViewModel
    @State var isInputFocused = false
    @State private var isShowingThreadPathSheet = false
    @State private var isShowingStatusSheet = false
    @State private var isShowingGoalSheet = false
    @State private var goalSheetObjectivePrefill: String?
    // Composer text consumed as goal prefill; cleared only after the objective is submitted.
    @State private var goalSheetComposerConsumedInput: String?
    @State private var isLoadingRepositoryDiff = false
    @State private var repositoryDiffPresentation: TurnDiffPresentation?
    @State private var assistantRevertSheetState: AssistantRevertSheetState?
    @State var alertApprovalRequest: CodexApprovalRequest?
    @State var isApprovalAlertPresented = false
    @State private var isShowingMacHandoffConfirm = false
    @State var worktreeOverlayRoute: TurnWorktreeOverlayRoute?
    @State private var macHandoffErrorMessage: String?
    @State private var isHandingOffToMac = false
    @State private var retiredWorktreeCleanupPath: String?
    @State private var isRetiredWorktreeCleanupPresented = false
    @State private var isStartingSiblingChat = false
    @State var isForkingThread = false
    @State var checkedOutElsewhereAlert: CheckedOutElsewhereAlert?
    @StateObject var voiceInput = VoiceInputCoordinator()
    @State private var hasConsumedInitialAssistantResponseTracking = false
    @State private var workspaceFilePreviewRequest: WorkspaceFilePreviewRequest?
    @State private var visualizationPreviewRequest: AssistantVisualizationPreviewRequest?

    init(
        thread: CodexThread,
        isWakingMacDisplayRecovery: Bool,
        initiallyAwaitingAssistantResponse: Bool = false,
        onInitialAssistantResponseTrackingConsumed: (() -> Void)? = nil,
        onOpenTerminal: ((String?) -> Void)? = nil
    ) {
        self.thread = thread
        self.isWakingMacDisplayRecovery = isWakingMacDisplayRecovery
        self.initiallyAwaitingAssistantResponse = initiallyAwaitingAssistantResponse
        self.onInitialAssistantResponseTrackingConsumed = onInitialAssistantResponseTrackingConsumed
        self.onOpenTerminal = onOpenTerminal
        _viewModel = State(initialValue: TurnViewModel(
            isAwaitingAssistantResponse: initiallyAwaitingAssistantResponse
        ))
    }

    // ─── ENTRY POINT ─────────────────────────────────────────────
    var body: some View {
        let resolvedThread = currentResolvedThread
        let timelineState = codex.timelineState(for: thread.id)
        let renderSnapshot = timelineState.renderSnapshot
        let activeTurnID = renderSnapshot.activeTurnID
        let planSessionSource = codex.currentPlanSessionSource(for: thread.id)
        // Rootless Quick Chat paths are host-side storage only; the UI should stay branch/git-less.
        let isRootlessChat = SidebarThreadGrouping.isRootlessChatThread(resolvedThread)
        let gitWorkingDirectory = isRootlessChat ? nil : resolvedThread.gitWorkingDirectory
        let isThreadRunning = renderSnapshot.isThreadRunning
        let showsGitControls = repoGitControlsVisible(
            for: resolvedThread,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let isEmptyThread = renderSnapshot.messages.isEmpty
        let threadDisplayPhase = codex.threadDisplayPhase(
            threadId: thread.id,
            hasVisibleMessages: !renderSnapshot.messages.isEmpty,
            isThreadRunning: isThreadRunning
        )
        // Keep the service-owned loading vs empty-state decision intact while
        // history hydration catches up for previously active conversations.
        let resolvedEmptyConversationState = resolvedEmptyState(for: threadDisplayPhase)
        let isWorktreeProject = resolvedThread.isManagedWorktreeProject
        let isComposerAutocompletePresented = viewModel.isFileAutocompleteVisible
            || viewModel.isSkillAutocompleteVisible
            || viewModel.isPluginAutocompleteVisible
            || viewModel.slashCommandPanelState != .hidden
        let activeFileChangeStatus = FileChangeStatusSnapshot.activeTurnSnapshot(
            from: renderSnapshot.messages,
            activeTurnID: activeTurnID,
            isThreadRunning: isThreadRunning
        )
        let isWorktreeHandoffAvailable = isWorktreeHandoffAvailable(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let canHandOffToWorktree = resolvedThread.runtimeProvider != .opencode && canHandOffToWorktree(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let toolbarNavigationContext = isRootlessChat ? nil : threadNavigationContext(for: resolvedThread)
        let toolbarWorktreeHandoffTitle = isWorktreeProject ? String(localized: "Hand off to Local") : String(localized: "Hand off to Worktree")
        let isGitActionEnabled = viewModel.gitRepoSync != nil && canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory,
            requiresIdleThread: false
        )
        let disabledGitActions: Set<TurnGitActionKind> = viewModel.disabledGitActions
        let onTapMacHandoff: (() -> Void)? = codex.isConnected && codex.supportsDesktopAppHandoff
            && resolvedThread.runtimeProvider != .opencode ? {
            isShowingMacHandoffConfirm = true
        } : nil
        let onTapWorktreeHandoff: (() -> Void)? = showsGitControls && resolvedThread.runtimeProvider != .opencode ? {
            handleWorktreeHandoffTap(currentThread: resolvedThread)
        } : nil
        let onTapNewChat: (() -> Void)? = codex.isConnected && !isWorktreeProject ? {
            startSiblingChat()
        } : nil
        let onTapRepoDiff: (() -> Void)? = showsGitControls ? {
            presentRepositoryDiff(workingDirectory: gitWorkingDirectory)
        } : nil

        return TurnConversationContainerView(
                threadID: thread.id,
                messages: renderSnapshot.messages,
                timelineChangeToken: renderSnapshot.timelineChangeToken,
                activeTurnID: activeTurnID,
                isThreadRunning: isThreadRunning,
                runStartGeneration: renderSnapshot.runStartGeneration,
                isSendInFlight: viewModel.isSending,
                supportsHistoryEditing: resolvedThread.runtimeProvider == .codex,
                latestTurnTerminalState: renderSnapshot.latestTurnTerminalState,
                completedTurnIDs: renderSnapshot.completedTurnIDs,
                stoppedTurnIDs: renderSnapshot.stoppedTurnIDs,
                assistantRevertStatesByMessageID: renderSnapshot.assistantRevertStatesByMessageID,
                planSessionSource: planSessionSource,
                allowsAssistantPlanFallbackRecovery: planSessionSource == .compatibilityFallback,
                threadMessagesForPlanMatching: renderSnapshot.planMatchingMessages,
                currentWorkingDirectory: gitWorkingDirectory,
                errorMessage: timelineFooterErrorMessage,
                composerRecoveryAccessory: composerRecoveryAccessory,
                onReportError: { errorMessage in
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: errorMessage,
                        threadId: thread.id,
                        isConnected: codex.isConnected,
                        cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onDismissError: {
                    codex.dismissVisibleError(threadId: thread.id)
                },
                hasRemoteEarlierMessages: renderSnapshot.hasRemoteOlderHistory,
                hasLocallyProjectedEarlierMessages: renderSnapshot.hasLocallyProjectedOlderHistory,
                usesPaginatedHistory: renderSnapshot.usesPaginatedHistory,
                initialTurnsLoaded: renderSnapshot.initialTurnsLoaded,
                isLoadingRemoteEarlierMessages: renderSnapshot.isLoadingOlderHistory,
                olderHistoryLoadErrorMessage: renderSnapshot.olderHistoryLoadErrorMessage,
                isAwaitingAssistantResponse: isAwaitingAssistantResponseBinding,
                isComposerFocused: isInputFocused,
                isComposerAutocompletePresented: isComposerAutocompletePresented,
                emptyState: resolvedEmptyConversationState,
                composer: AnyView(composerWithSubagentAccessory(
                    currentThread: resolvedThread,
                    activeTurnID: activeTurnID,
                    isThreadRunning: isThreadRunning,
                    isEmptyThread: isEmptyThread,
                    isWorktreeProject: isWorktreeProject,
                    activeFileChangeStatus: activeFileChangeStatus,
                    showsGitControls: showsGitControls,
                    gitWorkingDirectory: gitWorkingDirectory
                )),
                structuredPromptReplacementComposer: { message in
                    AnyView(composerStructuredPromptReplacement(message: message))
                },
                repositoryLoadingToastOverlay: AnyView(EmptyView()),
                usageToastOverlay: AnyView(EmptyView()),
                isRepositoryLoadingToastVisible: false,
                onSendEditedMessage: { message, text in
                    try await viewModel.sendEditedMessage(message, text: text, codex: codex, subscriptions: subscriptions)
                },
                onTapAssistantRevert: { message in
                    startAssistantRevertPreview(message: message, gitWorkingDirectory: gitWorkingDirectory)
                },
                onTapSubagent: { subagent in
                    openThread(subagent.threadId)
                },
                onRevealEarlierMessages: { pageSize in
                    codex.noteThreadHistoryRevealRequested(threadId: thread.id, pageSize: pageSize)
                },
                onLoadRemoteEarlierMessages: {
                    Task { @MainActor in
                        await codex.loadOlderThreadHistoryPage(threadId: thread.id)
                    }
                },
                onRetryEarlierMessages: { completion in
                    Task { @MainActor in
                        defer { completion() }
                        _ = try? await codex.loadThreadHistoryIfNeeded(threadId: thread.id, forceRefresh: true)
                    }
                },
                onTapOutsideComposer: {
                    guard isInputFocused else { return }
                    isInputFocused = false
                    viewModel.clearComposerAutocomplete()
                }
            )
        .modifier(ComposerUsagePopoverHost(threadID: thread.id, isInputFocused: $isInputFocused))
        .gesture(TurnReadOnlySelectionDismissal())
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == AssistantVisualizationLink.scheme {
                guard let path = AssistantVisualizationLink.path(from: url) else { return .discarded }
                visualizationPreviewRequest = AssistantVisualizationPreviewRequest(path: path, threadID: thread.id)
                return .handled
            }
            guard let path = WorkspaceFileLinkResolver.localPath(from: url) else {
                return .systemAction
            }
            workspaceFilePreviewRequest = WorkspaceFilePreviewRequest(
                path: path,
                currentWorkingDirectory: resolvedThread.normalizedProjectPath,
                threadID: thread.id
            )
            return .handled
        })
        .environment(\.inlineCommitAndPushAction, showsGitControls ? {
            viewModel.inlineCommitAndPush(
                codex: codex,
                workingDirectory: gitWorkingDirectory,
                threadID: thread.id
            )
        } as (() -> Void)? : nil)
        .environment(\.inlineCommitAndPushPhase, viewModel.inlineCommitAndPushPhase)
        .navigationTitle(resolvedThread.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            TurnToolbarContent(
                displayTitle: resolvedThread.displayTitle,
                navigationContext: toolbarNavigationContext,
                showsThreadActions: codex.isConnected,
                isHandingOffToMac: isHandingOffToMac,
                isStartingNewChat: isStartingSiblingChat,
                canHandOffToWorktree: canHandOffToWorktree,
                worktreeHandoffTitle: toolbarWorktreeHandoffTitle,
                isCreatingGitWorktree: viewModel.isCreatingGitWorktree,
                repoDiffTotals: viewModel.gitRepoSync?.repoDiffTotals,
                isLoadingRepoDiff: isLoadingRepositoryDiff,
                showsGitActions: showsGitControls,
                isGitActionEnabled: isGitActionEnabled,
                disabledGitActions: disabledGitActions,
                isRunningGitAction: viewModel.isRunningGitAction,
                gitActionLoadingTitle: viewModel.gitActionLoadingTitle,
                showsDiscardRuntimeChangesAndSync: viewModel.shouldShowDiscardRuntimeChangesAndSync,
                gitSyncState: viewModel.gitSyncState,
                onTapMacHandoff: onTapMacHandoff,
                onTapWorktreeHandoff: onTapWorktreeHandoff,
                onTapNewChat: onTapNewChat,
                onTapTerminal: onOpenTerminal == nil ? nil : {
                    onOpenTerminal?(gitWorkingDirectory)
                },
                onTapRepoDiff: onTapRepoDiff,
                onGitAction: { action in
                    handleGitActionSelection(
                        action,
                        isThreadRunning: isThreadRunning,
                        gitWorkingDirectory: gitWorkingDirectory
                    )
                },
                isShowingPathSheet: $isShowingThreadPathSheet
            )
        }
        .overlay {
            if isStartingSiblingChat {
                NewChatOpeningOverlay()
                    .transition(.opacity)
            }

            if worktreeOverlayRoute == .handoff {
                TurnWorktreeHandoffOverlay(
                    mode: .handoff,
                    preferredBaseBranch: preferredWorktreeBaseBranch,
                    isHandoffAvailable: isWorktreeHandoffAvailable,
                    isSubmitting: viewModel.isCreatingGitWorktree,
                    onClose: { worktreeOverlayRoute = nil },
                    onSubmit: { branchName, baseBranch in
                        submitWorktreeHandoff(
                            branchName: branchName,
                            baseBranch: baseBranch,
                            gitWorkingDirectory: gitWorkingDirectory,
                            activeTurnID: activeTurnID
                        )
                    }
                )
                .transition(.opacity)
            }

            if worktreeOverlayRoute == .fork {
                TurnWorktreeHandoffOverlay(
                    mode: .fork,
                    preferredBaseBranch: preferredWorktreeBaseBranch,
                    isHandoffAvailable: isWorktreeHandoffAvailable,
                    isSubmitting: viewModel.isCreatingGitWorktree || isForkingThread,
                    onClose: { worktreeOverlayRoute = nil },
                    onSubmit: { branchName, baseBranch in
                        submitForkIntoNewWorktree(
                            branchName: branchName,
                            baseBranch: baseBranch,
                            gitWorkingDirectory: gitWorkingDirectory,
                            activeTurnID: activeTurnID
                        )
                    }
                )
                .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            TurnGitActionToastOverlay(
                success: viewModel.gitActionSuccess,
                progress: viewModel.gitActionProgress,
                onDismissSuccess: {
                    viewModel.dismissGitActionSuccess()
                }
            )
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: viewModel.gitActionLoadingTitle)
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: viewModel.gitActionSuccess?.id)
        .fullScreenCover(item: activeFullScreenCoverBinding) { route in
            switch route {
            case .camera:
                CameraImagePicker { data in
                    viewModel.enqueueCapturedImageData(data, codex: codex, threadID: thread.id)
                }
                .ignoresSafeArea()
            case .workspaceFilePreview(let request):
                WorkspaceLinkedFilePreviewScreen(
                    request: request,
                    onDismiss: { workspaceFilePreviewRequest = nil }
                )
            case .visualizationPreview(let request):
                AssistantVisualizationPreviewScreen(request: request)
            }
        }
        .photosPicker(
            isPresented: isPhotoPickerPresentedBinding,
            selection: photoPickerItemsBinding,
            maxSelectionCount: max(1, viewModel.remainingAttachmentSlots),
            matching: .images,
            preferredItemEncoding: .automatic
        )
        .turnViewLifecycle(
            taskID: thread.id,
            activeTurnID: activeTurnID,
            isThreadRunning: isThreadRunning,
            isConnected: codex.isConnected,
            scenePhase: scenePhase,
            approvalRequestChangeToken: approvalRequestChangeToken,
            photoPickerItems: viewModel.photoPickerItems,
            onTask: {
                await prepareThreadIfReady(
                    gitWorkingDirectory: gitWorkingDirectory,
                    showsGitControls: showsGitControls
                )
                await refreshThreadGoalSnapshot()
            },
            onInitialAppear: {
                handleInitialAppear(activeTurnID: activeTurnID)
            },
            onPhotoPickerItemsChanged: { newItems in
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.enqueuePhotoPickerItems(newItems, codex: codex, threadID: thread.id)
                    viewModel.photoPickerItems = []
                }
            },
            onActiveTurnChanged: { newValue in
                if newValue != nil {
                    // Defer the observable-model mutation out of the .onChange action
                    // to avoid AttributeGraph cycles when the parent re-renders.
                    DispatchQueue.main.async { [viewModel] in
                        viewModel.clearComposerAutocomplete()
                    }
                }
            },
            onThreadRunningChanged: { wasRunning, isRunning in
                guard wasRunning, !isRunning else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
                    guard showsGitControls else { return }
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id
                    )
                }
            },
            onConnectionChanged: { wasConnected, isConnected in
                if !isConnected {
                    return
                }

                voiceInput.clearReconnectRecoveryIfNeeded()
                guard !wasConnected, isConnected else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
                    guard showsGitControls else { return }
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id
                    )
                }
            },
            onScenePhaseChanged: { phase in
                guard phase != .active else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.saveLifecycleLocalDraft(codex: codex, threadID: thread.id)
                }
                handleVoiceScenePhaseChange(phase)
            },
            onApprovalRequestChanged: {
                syncApprovalAlertPresentation()
            }
        )
        .onDisappear {
            viewModel.saveLifecycleLocalDraft(codex: codex, threadID: thread.id)
            handleVoiceViewDisappear()
            viewModel.cancelTransientTasks()
            viewModel.clearComposerAutocomplete()
        }
        .onChange(of: isInputFocused) { _, isFocused in
            guard !isFocused else { return }
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles during send.
            DispatchQueue.main.async {
                viewModel.clearComposerAutocomplete()
            }
        }
        .onChange(of: showsGitControls) { _, isVisible in
            guard isVisible else { return }
            // A repo-bound thread can become actionable after connection/project metadata settles.
            DispatchQueue.main.async { [viewModel] in
                viewModel.refreshGitBranchTargets(
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id
                )
            }
        }
        .onChange(of: renderSnapshot.repoRefreshSignal) { _, newValue in
            guard showsGitControls, newValue != nil else { return }
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            DispatchQueue.main.async { [viewModel] in
                viewModel.scheduleGitStatusRefresh(
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id
                )
            }
        }
        .onChange(of: renderSnapshot.timelineChangeToken) { _, _ in
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            let messages = renderSnapshot.messages
            DispatchQueue.main.async { [viewModel] in
                viewModel.reconcileDismissedStructuredPlanPrompts(messages: messages, codex: codex)
            }
        }
        .onReceive(voiceInput.transcriptionManager.$recordingDuration) { duration in
            handleVoiceRecordingDuration(duration)
        }
        .onReceive(voiceInput.transcriptionManager.$captureInvalidationID) { invalidationID in
            guard invalidationID > 0 else { return }
            handleVoiceCaptureInvalidation()
        }
        .sheet(item: activeTurnSheetBinding) { route in
            switch route {
            case .threadPath:
                if let context = threadNavigationContext(for: resolvedThread) {
                    TurnThreadPathSheet(
                        context: context,
                        threadTitle: resolvedThread.displayTitle,
                        onRenameThread: { newName in
                            codex.renameThread(thread.id, name: newName)
                        }
                    )
                }
            case .status:
                TurnStatusSheet(
                    contextWindowUsage: codex.contextWindowUsageByThread[thread.id],
                    rateLimitBuckets: codex.rateLimitBuckets,
                    isLoadingRateLimits: codex.isLoadingRateLimits,
                    rateLimitsErrorMessage: codex.rateLimitsErrorMessage
                )
            case .goal:
                GoalStatusSheet(
                    threadId: thread.id,
                    initialObjectiveDraft: goalSheetObjectivePrefill,
                    onObjectiveSubmitted: { _ in
                        consumeComposerDraftAfterGoalSubmission()
                    }
                )
                .environment(codex)
            case .voiceSetup:
                GPTVoiceSetupSheet()
            case .repositoryDiff(let presentation):
                TurnDiffSheet(
                    title: presentation.title,
                    entries: presentation.entries,
                    bodyText: presentation.bodyText,
                    messageID: presentation.messageID
                )
            case .assistantRevert:
                if let assistantRevertSheetState {
                    AssistantRevertSheet(
                        state: assistantRevertSheetState,
                        onClose: { self.assistantRevertSheetState = nil },
                        onConfirm: {
                            confirmAssistantRevert(gitWorkingDirectory: gitWorkingDirectory)
                        }
                    )
                }
            }
        }
        .turnViewAlerts(
            alertApprovalRequest: $alertApprovalRequest,
            isApprovalAlertPresented: $isApprovalAlertPresented,
            isShowingNothingToCommitAlert: isShowingNothingToCommitAlertBinding,
            gitSyncAlert: gitSyncAlertBinding,
            isShowingMacHandoffConfirm: $isShowingMacHandoffConfirm,
            macHandoffErrorMessage: $macHandoffErrorMessage,
            onDeclineApproval: { request in
                viewModel.decline(request, codex: codex) { didSucceed in
                    if didSucceed {
                        syncApprovalAlertPresentation()
                    } else {
                        restoreApprovalAlert(afterFailureOf: request)
                    }
                }
            },
            onApproveApproval: { request in
                viewModel.approve(request, codex: codex) { didSucceed in
                    if didSucceed {
                        syncApprovalAlertPresentation()
                    } else {
                        restoreApprovalAlert(afterFailureOf: request)
                    }
                }
            },
            onApproveForSession: thread.runtimeProvider == .opencode ? { request in
                viewModel.approve(request, codex: codex, forSession: true) { didSucceed in
                    if didSucceed {
                        syncApprovalAlertPresentation()
                    } else {
                        restoreApprovalAlert(afterFailureOf: request)
                    }
                }
            } : nil,
            onConfirmGitSyncAction: { alertAction in
                viewModel.confirmGitSyncAlertAction(
                    alertAction,
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id,
                    activeTurnID: codex.activeTurnID(for: thread.id)
                )
            },
            onDismissGitSyncAlert: {
                viewModel.dismissGitSyncAlert()
            },
            onConfirmMacHandoff: {
                continueOnDesktopApp()
            }
        )
        .alert(
            checkedOutElsewhereAlert?.title ?? "Branch already open elsewhere",
            isPresented: checkedOutElsewhereAlertIsPresented,
            presenting: checkedOutElsewhereAlert
        ) { alert in
            Button("Close", role: .cancel) {
                checkedOutElsewhereAlert = nil
            }

            if let threadID = alert.threadID {
                Button("Open Chat") {
                    checkedOutElsewhereAlert = nil
                    openThread(threadID)
                }
            }
        } message: { alert in
            Text(alert.message)
        }
        .confirmationDialog(
            "Remove the old worktree?",
            isPresented: $isRetiredWorktreeCleanupPresented,
            titleVisibility: .visible
        ) {
            Button("Remove Worktree", role: .destructive) {
                guard let path = retiredWorktreeCleanupPath else { return }
                retiredWorktreeCleanupPath = nil
                Task { @MainActor in
                    do {
                        try await WorktreeFlowCoordinator.removeManagedWorktree(
                            at: path,
                            codex: codex
                        )
                        codex.rememberAssociatedManagedWorktreePath(nil, for: thread.id)
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: String(localized: "Worktree Cleanup Failed"),
                            message: error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
            Button("Keep Worktree", role: .cancel) {
                retiredWorktreeCleanupPath = nil
            }
        } message: {
            Text("The old checkout will be removed only if no chats use it and it contains no local files.")
        }
    }

    // Recovery takes precedence over the generic error footer.
    private var composerRecoveryAccessory: AnyView? {
        if let voiceRecoveryPresentation {
            return AnyView(
                ConnectionRecoveryCard(
                    snapshot: voiceRecoveryPresentation.snapshot,
                    onTap: {
                        handleVoiceRecoveryAction(voiceRecoveryPresentation.action)
                    },
                    onDismiss: {
                        voiceInput.clearRecovery()
                    }
                )
            )
        }

        if let snapshot = connectionRecoverySnapshot {
            return AnyView(
                ConnectionRecoveryCard(snapshot: snapshot) {
                    handleConnectionRecoveryAction()
                }
            )
        }

        guard let failure = codex.recoverableStreamFailure(for: thread.id) else { return nil }
        return AnyView(
            TurnErrorReportCard(
                message: CodexStreamFailure.explanation,
                onReport: {
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: failure.message, threadId: thread.id,
                        isConnected: codex.isConnected, cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onDismiss: { codex.dismissStreamFailure(threadId: thread.id, failureID: failure.id) },
                onContinue: {
                    viewModel.continueAfterStreamFailure(
                        failure, codex: codex, subscriptions: subscriptions, threadID: thread.id
                    )
                },
                isContinuing: viewModel.isSending
            )
        )
    }

    // Keeps reconnect prompts out of the red footer error slot; recovery UI owns that state.
    private var timelineFooterErrorMessage: String? {
        TurnFooterErrorFilter.visibleFooterMessage(from: codex.lastErrorMessage)
    }

    private var voiceRecoveryPresentation: VoiceRecoveryPresentation? {
        guard let reason = voiceInput.recoveryReason else {
            return nil
        }

        guard let resolvedReason = codex.resolveVoiceRecoveryReason(reason) else {
            return nil
        }

        return TurnVoiceRecoveryPresentationBuilder.presentation(for: resolvedReason)
    }

    private var connectionRecoverySnapshot: ConnectionRecoverySnapshot? {
        TurnConnectionRecoverySnapshotBuilder.makeSnapshot(
            hasReconnectCandidate: codex.hasReconnectCandidate,
            isConnected: codex.isConnected,
            secureConnectionState: codex.secureConnectionState,
            showsWakeSavedMacDisplayAction: shouldOfferWakeSavedMacDisplayAction,
            isWakingMacDisplayRecovery: isWakingMacDisplayRecovery,
            isConnecting: codex.isConnecting,
            shouldAutoReconnectOnForeground: codex.shouldAutoReconnectOnForeground,
            isRetryingConnectionRecovery: isRetryingConnectionRecovery,
            lastErrorMessage: codex.lastErrorMessage
        )
    }

    private var canWakeSavedMacDisplay: Bool {
        codex.canWakePreferredMacDisplay
    }

    // Matches the root fallback gate so the turn card only offers wake after the silent attempt already ran.
    var shouldOfferWakeSavedMacDisplayAction: Bool {
        canWakeSavedMacDisplay && wakeMacDisplayAction != nil
    }

    private var isRetryingConnectionRecovery: Bool {
        if case .retrying = codex.connectionRecoveryState {
            return true
        }
        return false
    }

    // MARK: - Bindings

    private var isAwaitingAssistantResponseBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isAwaitingAssistantResponse },
            set: { viewModel.isAwaitingAssistantResponse = $0 }
        )
    }

    // Fetches the repo-wide local patch on demand so the toolbar pill opens the same diff UI as turn changes.
    private func presentRepositoryDiff(workingDirectory: String?) {
        guard !isLoadingRepositoryDiff else { return }
        isLoadingRepositoryDiff = true

        Task { @MainActor in
            defer { isLoadingRepositoryDiff = false }

            let gitService = GitActionsService(codex: codex, workingDirectory: workingDirectory)

            do {
                let result = try await gitService.diff()
                let patch = result.patch
                let presentation = await Task.detached(priority: .userInitiated) {
                    TurnDiffPresentationBuilder.repositoryPresentation(from: patch)
                }.value
                guard let presentation else {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Git Error"),
                        message: String(localized: "There are no repository changes to show."),
                        action: .dismissOnly
                    )
                    return
                }
                repositoryDiffPresentation = presentation
            } catch let error as GitActionsError {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Git Error"),
                    message: error.errorDescription ?? "Could not load repository changes.",
                    action: .dismissOnly
                )
            } catch {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Git Error"),
                    message: error.localizedDescription,
                    action: .dismissOnly
                )
            }
        }
    }

    private var isShowingNothingToCommitAlertBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isShowingNothingToCommitAlert },
            set: { viewModel.isShowingNothingToCommitAlert = $0 }
        )
    }

    // Opens the local session summary and refreshes both thread context usage and rate limits.
    func presentStatusSheet() {
        isShowingStatusSheet = true

        Task {
            await codex.refreshUsageStatus(threadId: thread.id)
        }
    }

    // Opens the thread goal sheet, optionally prefilled with leftover composer draft text.
    func presentGoalSheet(objectivePrefill: String?) {
        guard thread.runtimeProvider == .codex else { return }
        goalSheetObjectivePrefill = objectivePrefill
        // Remember the composer text backing the prefill so submission can consume it.
        // Cancelling the sheet leaves the draft untouched.
        goalSheetComposerConsumedInput = (objectivePrefill?.isEmpty == false) ? viewModel.input : nil
        isShowingGoalSheet = true
    }

    // Clears the composer draft once its text became the goal objective, so the same
    // text cannot be sent again as a normal chat message.
    private func consumeComposerDraftAfterGoalSubmission() {
        guard let consumedInput = goalSheetComposerConsumedInput,
              !consumedInput.isEmpty,
              viewModel.input == consumedInput else {
            return
        }
        viewModel.input = ""
        viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
        goalSheetComposerConsumedInput = nil
    }

    // Parses `/goal` or `/goal <objective>` typed inline (TUI parity). Returns the
    // objective remainder, or nil when the draft is not a goal command.
    static func inlineGoalCommandObjective(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/goal") else { return nil }
        let remainder = trimmed.dropFirst("/goal".count)
        guard remainder.isEmpty || remainder.first?.isWhitespace == true else { return nil }
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Keeps the goal chip accurate on open/resume even when the live
    // `thread/goal/updated` snapshot was missed (reconnect, mirrored threads).
    private func refreshThreadGoalSnapshot() async {
        guard thread.runtimeProvider == .codex else { return }
        await codex.refreshThreadGoalMirror(threadId: thread.id)
    }

    // One-tap resume back to the active goal state from the chip prompt.
    func resumeThreadGoal() {
        updateThreadGoal { try await codex.setThreadGoal(threadId: thread.id, status: .active) }
    }

    // "Stop" on the chip pauses the goal: continuation halts but state and accounting survive.
    func pauseThreadGoal() {
        updateThreadGoal { try await codex.setThreadGoal(threadId: thread.id, status: .paused) }
    }

    // "Remove" on the chip clears the goal after the inline confirmation.
    func removeThreadGoal() {
        updateThreadGoal { _ = try await codex.clearThreadGoal(threadId: thread.id) }
    }

    private func updateThreadGoal(_ operation: @escaping () async throws -> Void) {
        Task { @MainActor in
            do {
                try await operation()
            } catch {
                codex.lastErrorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    private func continueOnDesktopApp() {
        guard !isHandingOffToMac else { return }
        isHandingOffToMac = true

        Task { @MainActor in
            defer { isHandingOffToMac = false }

            do {
                let handoffService = DesktopHandoffService(codex: codex)
                try await handoffService.continueOnDesktopApp(threadId: thread.id)
            } catch {
                macHandoffErrorMessage = error.localizedDescription
            }
        }
    }

    // Starts a sibling chat scoped to the same cwd as the current thread.
    private func startSiblingChat() {
        Task { @MainActor in
            guard !isStartingSiblingChat else { return }
            guard !currentResolvedThread.isManagedWorktreeProject else { return }
            isStartingSiblingChat = true
            defer { isStartingSiblingChat = false }

            do {
                _ = try await codex.startThreadIfReady(preferredProjectPath: resolvedProjectPathForFollowUpThread())
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
    }

    private var gitSyncAlertBinding: Binding<TurnGitSyncAlert?> {
        Binding(
            get: { viewModel.gitSyncAlert },
            set: { newValue in
                if let newValue {
                    viewModel.gitSyncAlert = newValue
                } else {
                    viewModel.dismissGitSyncAlert()
                }
            }
        )
    }

    private var checkedOutElsewhereAlertIsPresented: Binding<Bool> {
        Binding(
            get: { checkedOutElsewhereAlert != nil },
            set: { isPresented in
                if !isPresented {
                    checkedOutElsewhereAlert = nil
                }
            }
        )
    }

    private var activeFullScreenCoverBinding: Binding<TurnFullScreenCoverRoute?> {
        Binding(
            get: {
                if isCameraPresentedBinding.wrappedValue {
                    return .camera
                }
                if let workspaceFilePreviewRequest {
                    return .workspaceFilePreview(workspaceFilePreviewRequest)
                }
                if let visualizationPreviewRequest {
                    return .visualizationPreview(visualizationPreviewRequest)
                }
                return nil
            },
            set: { nextValue in
                if nextValue == nil {
                    isCameraPresentedBinding.wrappedValue = false
                    workspaceFilePreviewRequest = nil
                    visualizationPreviewRequest = nil
                }
            }
        )
    }

    private var activeTurnSheetBinding: Binding<TurnSheetRoute?> {
        Binding(
            get: {
                if isShowingThreadPathSheet {
                    return .threadPath
                }
                if isShowingStatusSheet {
                    return .status
                }
                if isShowingGoalSheet {
                    return .goal
                }
                if voiceInput.isShowingSetupSheet {
                    return .voiceSetup
                }
                if let repositoryDiffPresentation {
                    return .repositoryDiff(repositoryDiffPresentation)
                }
                if assistantRevertSheetState != nil {
                    return .assistantRevert
                }
                return nil
            },
            set: { nextValue in
                if nextValue == nil {
                    isShowingThreadPathSheet = false
                    isShowingStatusSheet = false
                    if isShowingGoalSheet {
                        isShowingGoalSheet = false
                        goalSheetObjectivePrefill = nil
                        goalSheetComposerConsumedInput = nil
                    }
                    voiceInput.isShowingSetupSheet = false
                    repositoryDiffPresentation = nil
                    assistantRevertSheetState = nil
                }
            }
        )
    }

    func handleSend() {
        guard !isVoiceInputActive else { return }
        // `/goal <objective>` typed inline opens the goal sheet with the objective
        // prefilled instead of sending a chat message (Codex TUI parity).
        if let objective = Self.inlineGoalCommandObjective(in: viewModel.input) {
            viewModel.clearComposerAutocomplete()
            if objective.isEmpty {
                // A bare `/goal` carries no draft worth preserving; drop the token now.
                viewModel.input = ""
                viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
            }
            presentGoalSheet(objectivePrefill: objective.isEmpty ? nil : objective)
            isInputFocused = false
            return
        }
        viewModel.clearComposerAutocomplete()
        viewModel.sendTurn(codex: codex, subscriptions: subscriptions, threadID: thread.id)
        isInputFocused = false
    }

    @ViewBuilder
    private func composerStructuredPromptReplacement(message: CodexMessage) -> some View {
        let activeTurnID = codex.activeTurnID(for: thread.id)
        let renderSnapshot = codex.timelineState(for: thread.id).renderSnapshot
        let activeFileChangeStatus = FileChangeStatusSnapshot.activeTurnSnapshot(
            from: renderSnapshot.messages,
            activeTurnID: activeTurnID,
            isThreadRunning: renderSnapshot.isThreadRunning
        )
        let currentThread = currentResolvedThread
        let gitWorkingDirectory = currentThread.gitWorkingDirectory
        let showsGitControls = repoGitControlsVisible(
            for: currentThread,
            gitWorkingDirectory: gitWorkingDirectory
        )

        if let request = message.structuredUserInputRequest {
            let isDismissed = viewModel.isStructuredPlanPromptDismissed(request.requestID, codex: codex)
            let isDismissing = viewModel.isStructuredPlanPromptDismissing(request.requestID, codex: codex)

            if !isDismissed {
                StructuredUserInputCard(
                    request: request,
                    isInteractionLocked: isDismissing,
                    secondaryActionTitle: isDismissing ? "Closing..." : "ESC",
                    onSecondaryAction: isDismissing ? nil : {
                        isInputFocused = true
                        viewModel.dismissStructuredPlanPrompt(message, codex: codex, threadID: thread.id)
                    }
                )
                .id(request.requestID)
                .padding(.horizontal, 12)
                .padding(.top, 4)
            } else {
                composerWithSubagentAccessory(
                    currentThread: currentThread,
                    activeTurnID: activeTurnID,
                    isThreadRunning: renderSnapshot.isThreadRunning,
                    isEmptyThread: renderSnapshot.messages.isEmpty,
                    isWorktreeProject: currentThread.isManagedWorktreeProject,
                    activeFileChangeStatus: activeFileChangeStatus,
                    showsGitControls: showsGitControls,
                    gitWorkingDirectory: gitWorkingDirectory
                )
            }
        } else {
            composerWithSubagentAccessory(
                currentThread: currentThread,
                activeTurnID: activeTurnID,
                isThreadRunning: renderSnapshot.isThreadRunning,
                isEmptyThread: renderSnapshot.messages.isEmpty,
                isWorktreeProject: currentThread.isManagedWorktreeProject,
                activeFileChangeStatus: activeFileChangeStatus,
                showsGitControls: showsGitControls,
                gitWorkingDirectory: gitWorkingDirectory
            )
        }
    }

    private func handleGitActionSelection(
        _ action: TurnGitActionKind,
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) {
        guard canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory,
            requiresIdleThread: false
        ) else { return }
        viewModel.triggerGitAction(
            action,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: codex.activeTurnID(for: thread.id)
        )
    }

    func canRunGitAction(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?,
        requiresIdleThread: Bool = true
    ) -> Bool {
        viewModel.canRunGitAction(
            isConnected: codex.isConnected,
            isThreadRunning: isThreadRunning,
            hasGitWorkingDirectory: gitWorkingDirectory != nil,
            requiresIdleThread: requiresIdleThread
        )
    }

    // Re-resolves the active thread so handoff/reconnect UI always uses the freshest cwd + title.
    var currentResolvedThread: CodexThread {
        codex.thread(for: thread.id) ?? thread
    }

    // Keep top-bar Git visibility tied to the active repo, not to background thread-list refreshes.
    private func repoGitControlsVisible(
        for resolvedThread: CodexThread,
        gitWorkingDirectory: String?
    ) -> Bool {
        guard GitActionsService.isEnabled else { return false }
        return CodexThread.gitControlsVisible(
            for: resolvedThread,
            workingDirectory: gitWorkingDirectory,
            isConnected: codex.isConnected
        )
    }

    // Reuses the same running-thread gate as Stop/Git actions so worktree handoff never races a live run.
    private func isWorktreeHandoffAvailable(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) -> Bool {
        viewModel.isGitRepositoryInitialized && canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
    }

    // Centralizes the toolbar/composer availability rule so both entry points stay aligned.
    private func canHandOffToWorktree(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) -> Bool {
        isWorktreeHandoffAvailable(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        ) && !viewModel.isCreatingGitWorktree
    }

    func handleWorktreeHandoffTap(currentThread: CodexThread) {
        guard currentThread.runtimeProvider != .opencode else { return }
        if currentThread.isManagedWorktreeProject {
            Task { @MainActor in
                do {
                    let move = try await WorktreeFlowCoordinator.handoffThreadToLocal(
                        thread: currentThread,
                        codex: codex
                    )
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: move.projectPath,
                        threadID: thread.id
                    )
                    retiredWorktreeCleanupPath = move.retiredManagedWorktreePath
                    isRetiredWorktreeCleanupPresented = retiredWorktreeCleanupPath != nil
                } catch {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Local Handoff Failed"),
                        message: error.localizedDescription.isEmpty
                            ? "Could not hand off the thread back to Local."
                            : error.localizedDescription,
                        action: .dismissOnly
                    )
                }
            }
            return
        }

        guard let associatedWorktreePath = codex.associatedManagedWorktreePath(for: thread.id) else {
            worktreeOverlayRoute = .handoff
            return
        }

        Task { @MainActor in
            viewModel.isCreatingGitWorktree = true
            defer { viewModel.isCreatingGitWorktree = false }

            do {
                let outcome = try await WorktreeFlowCoordinator.handoffThreadToWorktree(
                    threadID: thread.id,
                    sourceProjectPath: currentThread.gitWorkingDirectory,
                    associatedWorktreePath: associatedWorktreePath,
                    codex: codex
                )

                switch outcome {
                case .moved(let move):
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: move.projectPath,
                        threadID: thread.id
                    )
                case .missingAssociatedWorktree:
                    worktreeOverlayRoute = .handoff
                }
            } catch {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Worktree Handoff Failed"),
                    message: error.localizedDescription.isEmpty
                        ? "Could not hand off the thread to the new worktree."
                        : error.localizedDescription,
                    action: .dismissOnly
                )
            }
        }
    }

    private func handleInitialAppear(activeTurnID: String?) {
        syncApprovalAlertPresentation()
        if initiallyAwaitingAssistantResponse && !hasConsumedInitialAssistantResponseTracking {
            hasConsumedInitialAssistantResponseTracking = true
            viewModel.isAwaitingAssistantResponse = true
            onInitialAssistantResponseTrackingConsumed?()
        }
        if let pendingComposerAction = codex.consumePendingComposerAction(for: thread.id) {
            viewModel.applyPendingComposerAction(pendingComposerAction)
            viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
            isInputFocused = true
        } else {
            viewModel.restoreSavedLocalDraftIfNeeded(codex: codex, threadID: thread.id)
        }
    }

    private func handlePhotoPickerItemsChanged(_ newItems: [PhotosPickerItem]) {
        viewModel.enqueuePhotoPickerItems(newItems, codex: codex, threadID: thread.id)
        viewModel.photoPickerItems = []
    }

    private func startAssistantRevertPreview(message: CodexMessage, gitWorkingDirectory: String?) {
        guard let gitWorkingDirectory,
              let changeSet = codex.readyChangeSet(forAssistantMessage: message),
              let presentation = codex.assistantRevertPresentation(
                for: message,
                workingDirectory: gitWorkingDirectory
              ),
              presentation.isEnabled else {
            return
        }

        assistantRevertSheetState = AssistantRevertSheetState(
            changeSet: changeSet,
            presentation: presentation,
            preview: nil,
            isLoadingPreview: true,
            isApplying: false,
            errorMessage: nil
        )

        Task { @MainActor in
            do {
                let preview = try await codex.previewRevert(
                    changeSet: changeSet,
                    workingDirectory: gitWorkingDirectory
                )
                guard assistantRevertSheetState?.id == changeSet.id else { return }
                assistantRevertSheetState?.preview = preview
                assistantRevertSheetState?.isLoadingPreview = false
            } catch {
                guard assistantRevertSheetState?.id == changeSet.id else { return }
                assistantRevertSheetState?.isLoadingPreview = false
                assistantRevertSheetState?.errorMessage = error.localizedDescription
            }
        }
    }

    private func confirmAssistantRevert(gitWorkingDirectory: String?) {
        guard let gitWorkingDirectory,
              var assistantRevertSheetState,
              let preview = assistantRevertSheetState.preview,
              preview.canRevert else {
            return
        }

        assistantRevertSheetState.isApplying = true
        assistantRevertSheetState.errorMessage = nil
        self.assistantRevertSheetState = assistantRevertSheetState

        let changeSet = assistantRevertSheetState.changeSet
        Task { @MainActor in
            do {
                let applyResult = try await codex.applyRevert(
                    changeSet: changeSet,
                    workingDirectory: gitWorkingDirectory
                )

                guard self.assistantRevertSheetState?.id == changeSet.id else { return }
                if applyResult.success {
                    if let status = applyResult.status {
                        viewModel.gitRepoSync = status
                    } else {
                        viewModel.scheduleGitStatusRefresh(
                            codex: codex,
                            workingDirectory: gitWorkingDirectory,
                            threadID: thread.id
                        )
                    }
                    self.assistantRevertSheetState = nil
                    return
                }

                self.assistantRevertSheetState?.isApplying = false
                let affectedFiles = self.assistantRevertSheetState?.preview?.affectedFiles
                    ?? changeSet.fileChanges.map(\.path)
                self.assistantRevertSheetState?.preview = RevertPreviewResult(
                    canRevert: false,
                    affectedFiles: affectedFiles,
                    conflicts: applyResult.conflicts,
                    unsupportedReasons: applyResult.unsupportedReasons,
                    stagedFiles: applyResult.stagedFiles
                )
                self.assistantRevertSheetState?.errorMessage = applyResult.conflicts.first?.message
                    ?? applyResult.unsupportedReasons.first
            } catch {
                guard self.assistantRevertSheetState?.id == changeSet.id else { return }
                self.assistantRevertSheetState?.isApplying = false
                self.assistantRevertSheetState?.errorMessage = error.localizedDescription
            }
        }
    }

    private func prepareThreadIfReady(
        gitWorkingDirectory: String?,
        showsGitControls: Bool
    ) async {
        let didPrepare = await codex.prepareThreadForDisplay(threadId: thread.id)
        guard didPrepare, !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        await codex.refreshContextWindowUsage(threadId: thread.id)
        guard !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
        guard !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        guard showsGitControls else { return }
        viewModel.refreshGitBranchTargets(
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id
        )
    }

    // Shares the same default base branch between the toolbar overlay and the empty-thread Local menu.
    private var preferredWorktreeBaseBranch: String {
        let currentBranch = viewModel.currentGitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentBranch.isEmpty {
            return currentBranch
        }

        let selectedBaseBranch = viewModel.selectedGitBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selectedBaseBranch.isEmpty {
            return selectedBaseBranch
        }
        return viewModel.gitDefaultBranch
    }

    // Creates a named worktree, then rebinds this same chat to that checkout.
    private func submitWorktreeHandoff(
        branchName: String,
        baseBranch: String,
        gitWorkingDirectory: String?,
        activeTurnID: String?
    ) {
        viewModel.requestCreateGitWorktree(
            named: branchName,
            fromBaseBranch: baseBranch,
            changeTransfer: .none,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: activeTurnID,
            onOpenWorktree: { result in
                guard !result.alreadyExisted else {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Branch Already Exists"),
                        message: "A worktree for '\(result.branch)' already exists. Choose a different name.",
                        action: .dismissOnly
                    )
                    return
                }

                Task { @MainActor in
                    do {
                        let outcome = try await WorktreeFlowCoordinator.handoffThreadToWorktree(
                            threadID: thread.id,
                            sourceProjectPath: gitWorkingDirectory,
                            associatedWorktreePath: result.worktreePath,
                            codex: codex
                        )

                        if case .moved(let move) = outcome {
                            worktreeOverlayRoute = nil
                            viewModel.refreshGitBranchTargets(
                                codex: codex,
                                workingDirectory: move.projectPath,
                                threadID: thread.id
                            )
                        }
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: String(localized: "Worktree Handoff Failed"),
                            message: error.localizedDescription.isEmpty
                                ? "Could not hand off the thread to the new worktree."
                                : error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
        )
    }

    // Forks the current conversation into the Local checkout when possible.
    func startLocalFork() {
        Task { @MainActor in
            guard !isForkingThread else { return }
            let sourceThread = currentResolvedThread
            guard WorktreeFlowCoordinator.localForkProjectPath(
                for: sourceThread,
                localCheckoutPath: viewModel.gitLocalCheckoutPath
            ) != nil else {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Local Fork Unavailable"),
                    message: sourceThread.isManagedWorktreeProject
                        ? "Could not resolve the Local checkout for this worktree thread."
                        : "Could not resolve the local project path for this thread.",
                    action: .dismissOnly
                )
                return
            }
            isForkingThread = true
            defer { isForkingThread = false }

            do {
                let forkedThread = try await WorktreeFlowCoordinator.forkThreadToLocal(
                    sourceThread: sourceThread,
                    localCheckoutPath: viewModel.gitLocalCheckoutPath,
                    codex: codex
                )
                openThread(forkedThread.id)
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
    }

    // Creates a named worktree, then forks the conversation into that checkout.
    private func submitForkIntoNewWorktree(
        branchName: String,
        baseBranch: String,
        gitWorkingDirectory: String?,
        activeTurnID: String?
    ) {
        viewModel.requestCreateGitWorktree(
            named: branchName,
            fromBaseBranch: baseBranch,
            changeTransfer: .none,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: activeTurnID,
            onOpenWorktree: { result in
                guard !result.alreadyExisted else {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Branch Already Exists"),
                        message: "A worktree for '\(result.branch)' already exists. Choose a different name.",
                        action: .dismissOnly
                    )
                    return
                }

                isForkingThread = true
                Task { @MainActor in
                    defer { isForkingThread = false }

                    do {
                        let forkedThread = try await codex.forkThreadIfReady(
                            from: thread.id,
                            target: .projectPath(result.worktreePath)
                        )
                        worktreeOverlayRoute = nil
                        openThread(forkedThread.id)
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: String(localized: "Worktree Fork Failed"),
                            message: error.localizedDescription.isEmpty
                                ? "Could not fork the thread into the new worktree."
                                : error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
        )
    }

    // Re-resolves the thread at action time so follow-up chats inherit the freshest cwd after sync/reconnect.
}


#Preview {
    NavigationStack {
        TurnView(
            thread: CodexThread(id: "thread_preview", title: "Preview"),
            isWakingMacDisplayRecovery: false
        )
            .environment(CodexService())
    }
}
