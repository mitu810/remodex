// FILE: TurnViewModel+GitActions.swift
// Purpose: Handles git actions, stacked commit/PR flows, and progress tracking for TurnViewModel.
// Layer: View Model
// Exports: TurnViewModel git action helpers
// Depends on: SwiftUI, CodexService

import SwiftUI

extension TurnViewModel {
    func triggerGitAction(
        _ action: TurnGitActionKind,
        codex: CodexService,
        workingDirectory: String?,
        threadID: String,
        activeTurnID: String?
    ) {
        guard !isRunningGitAction else { return }
        runningGitAction = action
        beginGitActionProgress(action)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.runningGitAction = nil
                self.gitActionProgress = nil
                self.inlineCommitAndPushPhase = nil
            }

            let gitService = GitActionsService(codex: codex, workingDirectory: workingDirectory)
            let gitWriterModel = codex.gitWriterModelIdentifier()

            do {
                switch action {
                case .initialize:
                    let result = try await gitService.initializeRepository()
                    if let status = result.status {
                        applyGitRepoSync(status)
                    }
                    let branchesResult = try? await gitService.branchesWithStatus()
                    if let branchesResult {
                        applyGitBranchTargets(branchesResult)
                    }

                case .syncNow:
                    let result = try await gitService.status()
                    applyGitRepoSync(result)
                    if result.state == "behind_only" {
                        let pullResult = try await gitService.pull()
                        if let status = pullResult.status {
                            applyGitRepoSync(status)
                        }
                    } else if result.state == "dirty_and_behind" {
                        gitSyncAlert = TurnGitSyncAlert(
                            title: String(localized: "Local changes need attention"),
                            message: "You have local changes and the remote branch moved ahead. Pull with rebase only if you're ready to reconcile those changes.",
                            action: .pullRebase
                        )
                    }

                case .commit:
                    let result = try await runStackedGitAction(
                        .commit,
                        gitService: gitService,
                        model: gitWriterModel
                    )
                    if let status = result.status { applyGitRepoSync(status) }
                    presentGitActionSuccess(.init(
                        kind: .commit,
                        title: String(localized: "Committed"),
                        subtitle: result.status?.currentBranch
                    ))

                case .push:
                    let result = try await runStackedGitAction(
                        .push,
                        gitService: gitService,
                        model: gitWriterModel
                    )
                    handleSuccessfulStackedGitAction(
                        result,
                        codex: codex,
                        workingDirectory: workingDirectory,
                        threadID: threadID
                    )
                    presentGitActionSuccess(.init(
                        kind: .push,
                        title: String(localized: "Pushed"),
                        subtitle: result.status?.currentBranch
                    ))

                case .commitAndPush:
                    guard gitRepoSync?.hasPushRemote == true else {
                        throw GitActionsError.bridgeError(
                            code: "no_remote",
                            message: String(localized: "Add a Git remote before using Commit & Push.")
                        )
                    }
                    let result = try await runStackedGitAction(
                        .commitAndPush,
                        gitService: gitService,
                        model: gitWriterModel
                    )
                    handleSuccessfulStackedGitAction(result, codex: codex, workingDirectory: workingDirectory, threadID: threadID)
                    presentGitActionSuccess(.init(
                        kind: .push,
                        title: String(localized: "Commit & push complete"),
                        subtitle: result.status?.currentBranch
                    ))

                case .commitPushCreatePR:
                    let result = try await runStackedGitAction(
                        .commitPushCreatePR,
                        gitService: gitService,
                        model: gitWriterModel
                    )
                    handleSuccessfulStackedGitAction(result, codex: codex, workingDirectory: workingDirectory, threadID: threadID)
                    presentGitActionSuccess(.init(
                        kind: .pullRequest(url: result.pullRequest.url),
                        title: String(localized: "Pull request opened"),
                        subtitle: result.pullRequest.url
                    ))

                case .createPR:
                    if let validationMessage = createPullRequestValidationMessage {
                        throw GitActionsError.bridgeError(code: "pull_request_unavailable", message: validationMessage)
                    }
                    let result = try await runStackedGitAction(
                        .createPR,
                        gitService: gitService,
                        model: gitWriterModel
                    )
                    handleSuccessfulStackedGitAction(result, codex: codex, workingDirectory: workingDirectory, threadID: threadID)
                    presentGitActionSuccess(.init(
                        kind: .pullRequest(url: result.pullRequest.url),
                        title: String(localized: "Pull request opened"),
                        subtitle: result.pullRequest.url
                    ))

                case .discardRuntimeChangesAndSync:
                    let unpushedCommitWarning: String
                    if let repoSync = gitRepoSync, repoSync.aheadCount > 0 {
                        let commitLabel = repoSync.aheadCount == 1 ? "1 local commit" : "\(repoSync.aheadCount) local commits"
                        unpushedCommitWarning = " This also deletes \(commitLabel) that have not been pushed."
                    } else {
                        unpushedCommitWarning = ""
                    }
                    gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Discard local changes?"),
                        message: "This resets the current branch to match the remote and removes local uncommitted changes.\(unpushedCommitWarning) This cannot be undone from the app.",
                        buttons: [
                            TurnGitSyncAlertButton(title: String(localized: "Cancel"), role: .cancel, action: .dismissOnly),
                            TurnGitSyncAlertButton(title: String(localized: "Discard Changes"), role: .destructive, action: .discardRuntimeChanges)
                        ]
                    )
                }
            } catch let error as GitActionsError {
                switch error {
                case .bridgeError(let code, _) where code == "nothing_to_commit":
                    isShowingNothingToCommitAlert = true
                default:
                    gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Git Error"),
                        message: error.errorDescription ?? "Operation failed.",
                        action: .dismissOnly
                    )
                }
            } catch {
                gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Git Error"),
                    message: error.localizedDescription,
                    action: .dismissOnly
                )
            }
        }
    }

    func inlineCommitAndPush(codex: CodexService, workingDirectory: String?, threadID: String) {
        guard !isRunningGitAction else { return }
        runningGitAction = .commitAndPush
        beginGitActionProgress(.commitAndPush)
        inlineCommitAndPushPhase = .committing

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.runningGitAction = nil
                self.gitActionProgress = nil
                self.inlineCommitAndPushPhase = nil
            }

            let gitService = GitActionsService(codex: codex, workingDirectory: workingDirectory)
            let gitWriterModel = codex.gitWriterModelIdentifier()
            do {
                let result = try await runStackedGitAction(
                    .commitAndPush,
                    gitService: gitService,
                    model: gitWriterModel
                )
                handleSuccessfulStackedGitAction(
                    result,
                    codex: codex,
                    workingDirectory: workingDirectory,
                    threadID: threadID
                )
                presentGitActionSuccess(.init(
                    kind: .push,
                    title: String(localized: "Commit & push complete"),
                    subtitle: result.status?.currentBranch
                ))
            } catch let error as GitActionsError {
                switch error {
                case .bridgeError(let code, _) where code == "nothing_to_commit":
                    isShowingNothingToCommitAlert = true
                default:
                    gitSyncAlert = TurnGitSyncAlert(
                        title: String(localized: "Git Error"),
                        message: error.errorDescription ?? "Operation failed.",
                        action: .dismissOnly
                    )
                }
            } catch {
                gitSyncAlert = TurnGitSyncAlert(
                    title: String(localized: "Git Error"),
                    message: error.localizedDescription,
                    action: .dismissOnly
                )
            }
        }
    }

    // Centralizes the mobile-to-bridge mapping for stacked Git publishing actions.
    // Drives `gitActionProgress` so the toast can reflect the live phase reported by the bridge.
    private func runStackedGitAction(
        _ action: TurnGitActionKind,
        gitService: GitActionsService,
        model: String?
    ) async throws -> GitStackedActionResult {
        guard let actionIdentifier = action.stackedActionIdentifier else {
            throw GitActionsError.bridgeError(code: "invalid_git_action", message: String(localized: "Unsupported Git action."))
        }

        let baseBranch = gitDefaultBranch.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let latestRepoSync = (try? await gitService.status()) ?? gitRepoSync
        if let latestRepoSync {
            applyGitRepoSync(latestRepoSync)
        }
        let branch = (latestRepoSync?.currentBranch ?? currentGitBranch).trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldCreateFeatureBranch = action == .commitPushCreatePR && (baseBranch.map { branch == $0 } ?? false)

        let hasWorkingTreeChanges = latestRepoSync?.isDirty ?? true
        let wantsCommitStep = action == .commit || ((action == .commitAndPush || action == .commitPushCreatePR) && hasWorkingTreeChanges)
        let needsCommitMessageGeneration = wantsCommitStep
        // Recompute the plan now that we know the feature-branch decision and commit-message intent.
        recomputeGitActionPlannedPhases(
            for: action,
            hasCustomCommitMessage: !needsCommitMessageGeneration,
            willCreateFeatureBranch: shouldCreateFeatureBranch,
            hasWorkingTreeChanges: hasWorkingTreeChanges
        )

        let commitMessage: String?
        if needsCommitMessageGeneration {
            advanceGitActionPhase(to: .generatingCommit)
            commitMessage = await generatedGitCommitMessageOrNil(gitService: gitService, model: model)
            completeGitActionPhase(.generatingCommit)
        } else {
            commitMessage = nil
        }

        return try await gitService.runStackedAction(
            action: actionIdentifier,
            commitMessage: commitMessage,
            model: model,
            baseBranch: baseBranch,
            featureBranch: shouldCreateFeatureBranch,
            onProgress: { [weak self] phase, status in
                self?.applyGitActionProgressEvent(phase: phase, status: status)
            }
        )
    }

    // MARK: Progress + success helpers

    private func beginGitActionProgress(_ action: TurnGitActionKind) {
        gitActionSuccessDismissTask?.cancel()
        gitActionSuccessDismissTask = nil
        gitActionSuccess = nil
        inlineCommitAndPushPhase = nil
        let phases = action.plannedPhases(
            repoSync: gitRepoSync,
            hasCustomCommitMessage: false,
            willCreateFeatureBranch: false,
            hasWorkingTreeChanges: gitRepoSync?.isDirty
        )
        gitActionProgress = TurnGitActionProgress(action: action, plannedPhases: phases)
    }

    private func recomputeGitActionPlannedPhases(
        for action: TurnGitActionKind,
        hasCustomCommitMessage: Bool,
        willCreateFeatureBranch: Bool,
        hasWorkingTreeChanges: Bool? = nil
    ) {
        guard var progress = gitActionProgress, progress.action == action else { return }
        let phases = action.plannedPhases(
            repoSync: gitRepoSync,
            hasCustomCommitMessage: hasCustomCommitMessage,
            willCreateFeatureBranch: willCreateFeatureBranch,
            hasWorkingTreeChanges: hasWorkingTreeChanges
        )
        progress = TurnGitActionProgress(
            action: action,
            plannedPhases: phases,
            currentPhase: progress.currentPhase,
            completedPhases: progress.completedPhases.intersection(phases),
            skippedPhases: progress.skippedPhases.intersection(phases)
        )
        gitActionProgress = progress
    }

    private func advanceGitActionPhase(to phase: TurnGitActionPhase) {
        guard var progress = gitActionProgress else { return }
        progress.currentPhase = phase
        gitActionProgress = progress
    }

    private func completeGitActionPhase(_ phase: TurnGitActionPhase) {
        guard var progress = gitActionProgress else { return }
        progress.completedPhases.insert(phase)
        if progress.currentPhase == phase {
            progress.currentPhase = nil
        }
        gitActionProgress = progress
    }

    private func applyGitActionProgressEvent(
        phase: TurnGitActionPhase,
        status: TurnGitActionPhaseStatus
    ) {
        guard var progress = gitActionProgress else { return }
        switch status {
        case .started:
            progress.currentPhase = phase
            // Mirror the bridge's commit phase to the inline button title.
            if phase == .commit {
                inlineCommitAndPushPhase = .committing
            } else if phase == .push {
                inlineCommitAndPushPhase = .pushing
            }
        case .completed:
            progress.completedPhases.insert(phase)
            progress.skippedPhases.remove(phase)
            if progress.currentPhase == phase {
                progress.currentPhase = nil
            }
        case .skipped:
            progress.skippedPhases.insert(phase)
            if progress.currentPhase == phase {
                progress.currentPhase = nil
            }
        }
        gitActionProgress = progress
    }

    private func presentGitActionSuccess(_ success: TurnGitActionSuccess) {
        gitActionSuccess = success
        gitActionSuccessDismissTask?.cancel()
        gitActionSuccessDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self, self.gitActionSuccess?.id == success.id else { return }
            self.gitActionSuccess = nil
        }
    }

    func dismissGitActionSuccess() {
        gitActionSuccessDismissTask?.cancel()
        gitActionSuccessDismissTask = nil
        gitActionSuccess = nil
    }

    // AI writing is a polish layer; Git actions must still work when the writer is unavailable.
    private func generatedGitCommitMessageOrNil(
        gitService: GitActionsService,
        model: String?
    ) async -> String? {
        do {
            return try await gitService.generateCommitMessage(model: model).fullMessage
        } catch {
            return nil
        }
    }

}
