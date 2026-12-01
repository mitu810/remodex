// FILE: TurnView+ControlsAndVoice.swift
// Purpose: Handles TurnView bindings, model/reasoning options, voice capture handlers, and empty/loading states.
// Layer: View
// Exports: TurnView controls and voice helpers
// Depends on: SwiftUI, PhotosUI, UIKit, CodexService, TurnViewModel

import SwiftUI
import PhotosUI
import UIKit

extension TurnView {
    func resolvedProjectPathForFollowUpThread() -> String? {
        let currentThread = codex.thread(for: thread.id) ?? thread
        guard !SidebarThreadGrouping.isRootlessChatThread(currentThread) else {
            return nil
        }
        return currentThread.normalizedProjectPath
    }

    // Creates a fresh thread in the same project and opens it straight into the review flow.
    private func startCodeReviewThread(target: TurnComposerReviewTarget) {
        Task { @MainActor in
            do {
                _ = try await codex.startThreadIfReady(
                    preferredProjectPath: resolvedProjectPathForFollowUpThread(),
                    pendingComposerAction: .codeReview(target: target.codexPendingTarget)
                )
                viewModel.clearComposerReviewSelection()
                viewModel.saveLocalDraft(codex: codex, threadID: thread.id, persistToDisk: true)
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
    }

    var isPhotoPickerPresentedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isPhotoPickerPresented },
            set: { viewModel.isPhotoPickerPresented = $0 }
        )
    }

    var isCameraPresentedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isCameraPresented },
            set: { viewModel.isCameraPresented = $0 }
        )
    }

    var photoPickerItemsBinding: Binding<[PhotosPickerItem]> {
        Binding(
            get: { viewModel.photoPickerItems },
            set: { viewModel.photoPickerItems = $0 }
        )
    }

    // MARK: - Derived UI state

    private var orderedModelOptions: [CodexModelOption] {
        TurnComposerMetaMapper.orderedModels(from: codex.availableModels)
    }

    private var reasoningDisplayOptions: [TurnComposerReasoningDisplayOption] {
        TurnComposerMetaMapper.reasoningDisplayOptions(
            from: codex.supportedReasoningEffortsForSelectedModel(threadId: thread.id).map(\.reasoningEffort)
        )
    }

    private var selectedModelTitle: String {
        if currentResolvedThread.runtimeProvider == .opencode {
            let modelID = currentResolvedThread.model
            return TurnComposerMetaMapper.openCodeRuntimeLabelParts(
                modelID: modelID,
                option: codex.openCodeModel(id: modelID)
            ).modelPart
        }
        if let selectedModel = codex.selectedModelOption(threadId: thread.id) {
            return TurnComposerMetaMapper.modelTitle(for: selectedModel)
        }

        return TurnComposerMetaMapper.modelTitle(
            forIdentifier: codex.visibleSelectedModelIDForComposer(threadId: thread.id)
        )
    }

    private var approvalForThread: CodexApprovalRequest? {
        codex.pendingApproval(for: thread.id)
    }

    var approvalRequestChangeToken: String? {
        guard let request = approvalForThread else {
            return nil
        }

        let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return [request.id, reason, command].joined(separator: "|")
    }

    func syncApprovalAlertPresentation() {
        alertApprovalRequest = approvalForThread
        isApprovalAlertPresented = alertApprovalRequest != nil
    }

    func restoreApprovalAlert(afterFailureOf request: CodexApprovalRequest) {
        alertApprovalRequest = approvalForThread ?? request
        isApprovalAlertPresented = alertApprovalRequest != nil
    }

    private var parentThread: CodexThread? {
        guard let parentThreadId = thread.parentThreadId else {
            return nil
        }

        return codex.thread(for: parentThreadId)
    }

    func threadNavigationContext(for thread: CodexThread) -> TurnThreadNavigationContext? {
        guard let path = thread.gitWorkingDirectory,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let fullPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = fullPath.pathDisplayName
        return TurnThreadNavigationContext(
            folderName: folderName,
            subtitle: folderName,
            fullPath: fullPath
        )
    }

    @ViewBuilder
    func composerWithSubagentAccessory(
        currentThread: CodexThread,
        activeTurnID: String?,
        isThreadRunning: Bool,
        isEmptyThread: Bool,
        isWorktreeProject: Bool,
        activeFileChangeStatus: FileChangeStatusSnapshot?,
        showsGitControls: Bool,
        gitWorkingDirectory: String?
    ) -> some View {
        let suggestionSource = composerSuggestionSource(for: currentThread)
        VStack(spacing: 8) {
            if let parentThread = parentThread {
                SubagentParentAccessoryCard(
                    parentTitle: parentThread.displayTitle,
                    agentLabel: codex.resolvedSubagentDisplayLabel(threadId: thread.id, agentId: thread.agentId)
                        ?? String(localized: "Subagent"),
                    onTap: { openThread(parentThread.id) }
                )
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if isForkingThread {
                forkLoadingNotice
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            TurnComposerHostView(
                viewModel: viewModel,
                codex: codex,
                thread: currentThread,
                usesThreadRuntimeSettings: true,
                suggestionButton: composerSuggestionButton(for: currentThread, source: suggestionSource),
                activeTurnID: activeTurnID,
                isThreadRunning: isThreadRunning,
                isEmptyThread: isEmptyThread,
                isWorktreeProject: isWorktreeProject,
                activeFileChangeStatus: activeFileChangeStatus,
                threadGoal: currentThread.runtimeProvider == .codex ? codex.goalByThreadID[thread.id] : nil,
                canForkLocally: currentThread.runtimeProvider == .codex && showsGitControls && gitWorkingDirectory != nil && WorktreeFlowCoordinator.localForkProjectPath(
                    for: currentThread,
                    localCheckoutPath: viewModel.gitLocalCheckoutPath
                ) != nil,
                isInputFocused: $isInputFocused,
                orderedModelOptions: orderedModelOptions,
                selectedModelTitle: selectedModelTitle,
                reasoningDisplayOptions: reasoningDisplayOptions,
                showsGitControls: showsGitControls && viewModel.isGitRepositoryInitialized,
                isGitBranchSelectorEnabled: viewModel.isGitRepositoryInitialized && canRunGitAction(
                    isThreadRunning: isThreadRunning,
                    gitWorkingDirectory: gitWorkingDirectory
                ),
                onSelectGitBranch: { branch in
                    guard canRunGitAction(
                        isThreadRunning: isThreadRunning,
                        gitWorkingDirectory: gitWorkingDirectory
                    ) else { return }

                    if let worktreePath = viewModel.worktreePathForCheckedOutElsewhereBranch(branch) {
                        if let target = TurnWorktreeRouting.comparableProjectPath(worktreePath),
                           target == TurnWorktreeRouting.comparableProjectPath(currentThread.normalizedProjectPath) {
                            return
                        }

                        let existingThread = WorktreeFlowCoordinator.liveThreadForCheckedOutElsewhereBranch(
                            projectPath: worktreePath,
                            codex: codex,
                            currentThread: currentThread
                        )
                        checkedOutElsewhereAlert = CheckedOutElsewhereAlert(
                            branch: branch,
                            threadID: existingThread?.id
                        )
                        return
                    }

                    viewModel.requestSwitchGitBranch(
                        to: branch,
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id,
                        activeTurnID: activeTurnID
                    )
                },
                onCreateGitBranch: { branchName in
                    guard canRunGitAction(
                        isThreadRunning: isThreadRunning,
                        gitWorkingDirectory: gitWorkingDirectory
                    ) else { return }

                    viewModel.requestCreateGitBranch(
                        named: branchName,
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id,
                        activeTurnID: activeTurnID
                    )
                },
                onRefreshGitBranches: {
                    guard showsGitControls, viewModel.isGitRepositoryInitialized else { return }
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id
                    )
                },
                onStartCodeReviewThread: startCodeReviewThread,
                onStartForkThreadLocally: startLocalFork,
                onOpenForkWorktree: {
                    guard currentThread.runtimeProvider == .codex else { return }
                    worktreeOverlayRoute = .fork
                },
                onOpenWorktreeHandoff: {
                    guard currentThread.runtimeProvider == .codex else { return }
                    handleWorktreeHandoffTap(currentThread: currentThread)
                },
                onOpenFeedbackMail: {
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: codex.lastErrorMessage,
                        threadId: thread.id,
                        isConnected: codex.isConnected,
                        cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onShowStatus: presentStatusSheet,
                onShowGoal: { objectivePrefill in
                    presentGoalSheet(objectivePrefill: objectivePrefill)
                },
                onRemoveGoal: { removeThreadGoal() },
                onResumeGoal: { resumeThreadGoal() },
                onPauseGoal: { pauseThreadGoal() },
                voiceButtonPresentation: voiceButtonPresentation,
                isVoiceInputActive: isVoiceInputActive,
                isVoiceRecording: voiceInput.isRecording,
                voiceAudioLevels: voiceInput.audioLevels,
                voiceRecordingDuration: voiceInput.recordingDuration,
                onTapVoice: handleVoiceButtonTap,
                onCancelVoiceRecording: cancelVoiceInputIfNeeded,
                onSend: handleSend,
                allowsCollapsedComposer: false
            )
        }
        .task(id: suggestionSource) {
            guard let source = suggestionSource else { return }
            // Let navigation and draft restoration settle before requesting a sample.
            try? await Task.sleep(for: .milliseconds(400))
            if let preparing = codex.prepareThreadDisplayTaskByThreadID[source.threadID],
               await !preparing.value { return }
            guard !Task.isCancelled, composerSuggestionSource(for: currentThread) == source else { return }
            codex.requestComposerSuggestion(source)
        }
    }

    private func composerSuggestionButton(
        for currentThread: CodexThread, source: ComposerSuggestionSource?
    ) -> TurnComposerSuggestionButton? {
        guard let source, let suggestion = codex.composerSuggestions[source.threadID],
              suggestion.source == source, let text = suggestion.text else { return nil }
        return TurnComposerSuggestionButton(text: text) {
            guard composerSuggestionSource(for: currentThread) == source,
                  let draft = codex.takeComposerSuggestion(source) else { return }
            viewModel.input = draft
            viewModel.saveLocalDraft(codex: codex, threadID: source.threadID)
            isInputFocused = true
        }
    }

    private func composerSuggestionSource(for currentThread: CodexThread) -> ComposerSuggestionSource? {
        guard currentThread.runtimeProvider == .codex, currentThread.parentThreadId == nil,
              scenePhase == .active, codex.isSessionReady,
              viewModel.input.isEmpty, !viewModel.hasComposerDraftContent, !viewModel.isSending,
              !isVoiceInputActive, !isForkingThread,
              viewModel.queuedCount(codex: codex, threadID: currentThread.id) == 0,
              let deviceID = codex.secureSession?.macDeviceId,
              let turnID = codex.timelineState(for: currentThread.id).renderSnapshot.composerSuggestionTurnID
        else { return nil }
        return ComposerSuggestionSource(deviceID: deviceID, threadID: currentThread.id, turnID: turnID)
    }

    var isVoiceInputActive: Bool {
        voiceInput.isInputActive
    }

    // Mirrors the mic CTA state so the composer can swap between ready, record, and stop.
    private var voiceButtonPresentation: TurnComposerVoiceButtonPresentation {
        voiceInput.buttonPresentation(isConnected: codex.isConnected)
    }

    // Switches the mic button between login, recording, and transcription states.
    private func handleVoiceButtonTap() {
        voiceInput.handleButtonTap(
            codex: codex,
            onTranscript: applyVoiceTranscript,
            onDismissInput: dismissVoiceInputFocus
        )
    }

    // User-initiated cancel should abort both capture and any just-started transcription race.
    private func cancelVoiceInputIfNeeded() {
        voiceInput.cancelInputIfNeeded()
    }

    func handleVoiceRecordingDuration(_ duration: TimeInterval) {
        voiceInput.handleRecordingDuration(
            duration,
            codex: codex,
            onTranscript: applyVoiceTranscript,
            onDismissInput: dismissVoiceInputFocus
        )
    }

    // Losing the active scene stops capture; completion is best-effort while this view stays alive.
    func handleVoiceScenePhaseChange(_ phase: ScenePhase) {
        voiceInput.handleScenePhaseChange(
            phase,
            codex: codex,
            onTranscript: applyVoiceTranscript,
            onDismissInput: dismissVoiceInputFocus
        )
    }

    // Navigation away cancels voice work instead of promising background completion.
    func handleVoiceViewDisappear() {
        voiceInput.handleViewDisappear(
            scenePhase: scenePhase,
            codex: codex,
            onTranscript: applyVoiceTranscript,
            onDismissInput: dismissVoiceInputFocus
        )
    }

    // Resets UI state when iOS invalidates the mic route underneath an active recording.
    func handleVoiceCaptureInvalidation() {
        voiceInput.handleCaptureInvalidation(codex: codex)
    }

    func handleVoiceRecoveryAction(_ action: VoiceRecoveryAction) {
        switch action {
        case .reconnect:
            reconnectAction?()
        case .openMacLogin:
            voiceInput.startVoiceLoginOnMac(codex: codex)
        case .showSetupHelp:
            voiceInput.isShowingSetupSheet = true
        case .openSystemSettings:
            guard let settingsURL = URL(string: UIApplication.openSettingsURLString) else {
                return
            }
            openURL(settingsURL)
        case .none:
            break
        }
    }

    func handleConnectionRecoveryAction() {
        if shouldOfferWakeSavedMacDisplayAction {
            wakeMacDisplayAction?()
            return
        }

        reconnectAction?()
    }

    private func applyVoiceTranscript(_ transcript: String) {
        viewModel.appendVoiceTranscript(transcript)
        viewModel.saveLocalDraft(codex: codex, threadID: thread.id, persistToDisk: true)
    }

    private func dismissVoiceInputFocus() {
        // Keep voice flows keyboard-free; users can tap into the draft afterward if they want to edit.
        isInputFocused = false
    }

    private var forkLoadingNotice: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Text("Creating fork...")
                    .font(AppFont.subheadline(weight: .semibold))
                Text("Opening the new chat")
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .adaptiveGlass(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    func openThread(_ threadId: String) {
        codex.activeThreadId = threadId
        codex.markThreadAsViewed(threadId)
        Task { @MainActor in
            // Coalesces with the destination view's lifecycle trigger so cross-thread
            // jumps run a single resume/history pipeline instead of a duplicate sync.
            await codex.prepareThreadForDisplay(threadId: threadId)
        }
    }

    // MARK: - Empty State

    private var loadingState: some View {
        ChatEmptyStatePlaceholder(
            title: Text("Loading chat..."),
            subtitle: String(localized: "Fetching the latest messages for this conversation.")
        )
    }

    func resolvedEmptyState(for phase: CodexService.ThreadDisplayPhase) -> AnyView {
        switch phase {
        case .loading:
            return AnyView(loadingState)
        case .empty, .ready:
            return AnyView(emptyState)
        }
    }

    var emptyState: some View {
        ChatEmptyStatePlaceholder(
            title: ChatEmptyStateTitleBuilder.makeTitle(for: emptyStateFolderName),
            subtitle: String(localized: "Chats are End-to-end encrypted")
        )
    }

    private var emptyStateFolderName: String? {
        let resolvedThread = currentResolvedThread
        guard !SidebarThreadGrouping.isRootlessChatThread(resolvedThread),
              let cwd = resolvedThread.gitWorkingDirectory else { return nil }
        let display = cwd.pathDisplayName
        // Defensive: pathDisplayName falls back to the input, so only nil out
        // when there's no usable folder portion at all (empty cwd after split).
        return display.isEmpty ? nil : display
    }
}
