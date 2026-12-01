// FILE: TurnViewModel+ComposerInput.swift
// Purpose: Handles composer autocomplete, mentions, slash commands, and image/file attachment intake.
// Layer: View Model
// Exports: TurnViewModel composer input helpers
// Depends on: SwiftUI, PhotosUI, CodexService

import SwiftUI
import PhotosUI

extension TurnViewModel {
    func setPlanModeArmed(_ isArmed: Bool) {
        isPlanModeArmed = isArmed
    }

    func clearFileAutocomplete() {
        resetFileAutocompleteState()
    }

    func clearSkillAutocomplete() {
        resetSkillAutocompleteState()
    }

    func clearPluginAutocomplete() {
        resetPluginAutocompleteState()
    }

    func clearComposerAutocomplete() {
        resetFileAutocompleteState()
        resetSkillAutocompleteState()
        resetPluginAutocompleteState()
        resetSlashCommandState(clearPendingSelection: true)
    }

    // Dismisses only the transient slash-command picker without touching confirmed composer chips.
    func closeSlashCommandPanel() {
        resetSlashCommandState(clearPendingSelection: true)
    }

    // Clears the transient slash token before routing the user into another composer flow.
    func prepareForThreadRerouteFromSlashCommand() {
        removeTrailingSlashCommandTokenFromInputIfNeeded()
        resetSlashCommandState(clearPendingSelection: true)
    }

    // Applies one-shot composer state that a fresh thread should show on first open.
    func applyPendingComposerAction(_ action: CodexPendingThreadComposerAction) {
        switch action {
        case .codeReview(let target):
            armCodeReviewSelection(
                command: .codeReview,
                target: Self.turnComposerReviewTarget(for: target)
            )
        }
    }

    func removeComposerAttachment(id: String) {
        attachmentLoadTasks[id]?.cancel()
        attachmentLoadTasks[id] = nil
        detachedAttachmentLoadIDs.remove(id)
        composerAttachments.removeAll(where: { $0.id == id })
    }

    // Debounces server-side fuzzy search when input ends with a valid `@query` token.
    func onInputChangedForFileAutocomplete(
        _ text: String,
        codex: CodexService,
        thread: CodexThread,
        activeTurnID: String?
    ) {
        guard !isComposerInteractionLocked(activeTurnID: activeTurnID),
              codex.isConnected,
              let root = normalizedAutocompleteRoot(for: thread),
              let token = Self.trailingFileAutocompleteToken(in: text) else {
            resetFileAutocompleteState()
            return
        }

        // Keeps a confirmed `@file` mention closed once the user resumes normal prose after it.
        guard !Self.hasClosedConfirmedFileMentionPrefix(
            in: text,
            confirmedMentions: composerMentionedFiles
        ) else {
            resetFileAutocompleteState()
            return
        }

        // Keep one autocomplete namespace visible at a time.
        resetSkillAutocompleteState()
        resetSlashCommandState(clearPendingSelection: true)

        let query = token.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 1 else {
            fileAutocompleteDebounceTask?.cancel()
            fileAutocompleteDebounceTask = nil
            fileAutocompleteItems = []
            fileAutocompleteQuery = query
            isFileAutocompleteLoading = false
            isFileAutocompleteVisible = false
            return
        }

        fileAutocompleteQuery = query
        isFileAutocompleteVisible = true
        isFileAutocompleteLoading = true
        fileAutocompleteDebounceTask?.cancel()

        let searchRoots = [root]
        let expectedQuery = query
        let cancellationToken = fileAutocompleteCancellationToken(for: thread.id)

        fileAutocompleteDebounceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(nanoseconds: fileAutocompleteDebounceNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            do {
                let matches = try await codex.fuzzyFileSearch(
                    query: expectedQuery,
                    roots: searchRoots,
                    cancellationToken: cancellationToken
                )
                guard !Task.isCancelled else { return }

                // Drops stale responses if the user already typed another query.
                guard self.fileAutocompleteQuery == expectedQuery else { return }

                self.fileAutocompleteItems = Array(matches.prefix(self.maxFileAutocompleteItems))
                self.isFileAutocompleteLoading = false
                self.isFileAutocompleteVisible = true
            } catch {
                guard self.fileAutocompleteQuery == expectedQuery else { return }
                self.fileAutocompleteItems = []
                self.isFileAutocompleteLoading = false
                self.isFileAutocompleteVisible = false
            }
        }
    }

    // Debounces skill suggestions when input ends with a valid `$query` token.
    func onInputChangedForSkillAutocomplete(
        _ text: String,
        codex: CodexService,
        thread: CodexThread,
        activeTurnID: String?
    ) {
        composerMentionedSkills.removeAll { mention in
            !Self.containsBoundedSkillToken(named: mention.name, in: text)
        }

        guard !isComposerInteractionLocked(activeTurnID: activeTurnID),
              codex.isConnected,
              let token = Self.trailingSkillAutocompleteToken(in: text) else {
            resetSkillAutocompleteState()
            return
        }

        // Keep one autocomplete namespace visible at a time.
        resetFileAutocompleteState()
        resetPluginAutocompleteState()
        resetSlashCommandState(clearPendingSelection: true)

        let query = token.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRoot = normalizedAutocompleteRoot(for: thread)
        let cacheKey = autocompleteCacheKey(forRoot: normalizedRoot)
        skillAutocompleteQuery = query
        skillAutocompleteTrigger = String(token.trigger)
        let hasCachedSkillIndex = cachedSkillSearchIndexByRoot[cacheKey] != nil
        let rootIsUnsupported = unsupportedSkillsAutocompleteRoots.contains(cacheKey)
        isSkillAutocompleteLoading = !hasCachedSkillIndex && !rootIsUnsupported
        if let cachedIndex = cachedSkillSearchIndexByRoot[cacheKey] {
            skillAutocompleteItems = filteredSkillAutocompleteItems(for: query, indexedSkills: cachedIndex)
            let shouldRefreshCachedMiss = shouldRefreshSkillAutocompleteMiss(
                query: query,
                cachedItems: skillAutocompleteItems,
                cacheKey: cacheKey
            )
            isSkillAutocompleteLoading = shouldRefreshCachedMiss
            isSkillAutocompleteVisible = !skillAutocompleteItems.isEmpty || shouldRefreshCachedMiss
        } else {
            skillAutocompleteItems = []
            isSkillAutocompleteVisible = isSkillAutocompleteLoading
        }
        skillAutocompleteDebounceTask?.cancel()

        let expectedQuery = query

        skillAutocompleteDebounceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(nanoseconds: skillAutocompleteDebounceNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            do {
                if unsupportedSkillsAutocompleteRoots.contains(cacheKey),
                   cachedSkillSearchIndexByRoot[cacheKey] == nil {
                    guard self.skillAutocompleteQuery == expectedQuery else { return }
                    self.skillAutocompleteItems = []
                    self.isSkillAutocompleteLoading = false
                    self.isSkillAutocompleteVisible = false
                    return
                }

                let indexedSkills: [TurnSkillSearchIndexEntry]
                if let cachedIndex = self.cachedSkillSearchIndexByRoot[cacheKey] {
                    let cachedItems = self.filteredSkillAutocompleteItems(
                        for: expectedQuery,
                        indexedSkills: cachedIndex
                    )
                    if self.shouldRefreshSkillAutocompleteMiss(
                        query: expectedQuery,
                        cachedItems: cachedItems,
                        cacheKey: cacheKey
                    ) {
                        let listedSkills = try await codex.listSkills(
                            cwds: normalizedRoot.map { [$0] },
                            forceReload: true
                        )
                        guard !Task.isCancelled else { return }
                        indexedSkills = listedSkills
                            .filter { $0.enabled }
                            .map(TurnSkillSearchIndexEntry.init(skill:))
                        self.cachedSkillSearchIndexByRoot[cacheKey] = indexedSkills
                        self.rememberSkillAutocompleteMissRefresh(
                            query: expectedQuery,
                            cacheKey: cacheKey,
                            indexedSkills: indexedSkills
                        )
                    } else {
                        indexedSkills = cachedIndex
                    }
                } else {
                    let listedSkills = try await codex.listSkills(
                        cwds: normalizedRoot.map { [$0] },
                        forceReload: false
                    )
                    guard !Task.isCancelled else { return }
                    indexedSkills = listedSkills
                        .filter { $0.enabled }
                        .map(TurnSkillSearchIndexEntry.init(skill:))
                    self.cachedSkillSearchIndexByRoot[cacheKey] = indexedSkills
                    self.clearSkillAutocompleteMissRefreshes(cacheKey: cacheKey)
                }

                guard !Task.isCancelled else { return }
                guard self.skillAutocompleteQuery == expectedQuery else { return }

                self.skillAutocompleteItems = self.filteredSkillAutocompleteItems(
                    for: expectedQuery,
                    indexedSkills: indexedSkills
                )
                self.isSkillAutocompleteLoading = false
                self.isSkillAutocompleteVisible = !self.skillAutocompleteItems.isEmpty
            } catch {
                guard self.skillAutocompleteQuery == expectedQuery else { return }

                if Self.isMethodNotFoundRPCError(error) {
                    self.unsupportedSkillsAutocompleteRoots.insert(cacheKey)
                }

                self.skillAutocompleteItems = []
                self.isSkillAutocompleteLoading = false
                self.isSkillAutocompleteVisible = false
            }
        }
    }

    // Debounces installed Codex plugin suggestions for `@plugin` composer mentions.
    func onInputChangedForPluginAutocomplete(
        _ text: String,
        codex: CodexService,
        thread: CodexThread,
        activeTurnID: String?
    ) {
        guard !isComposerInteractionLocked(activeTurnID: activeTurnID),
              codex.isConnected,
              let root = normalizedAutocompleteRoot(for: thread),
              let token = Self.trailingPluginAutocompleteToken(in: text) else {
            resetPluginAutocompleteState()
            return
        }

        resetSkillAutocompleteState()
        resetSlashCommandState(clearPendingSelection: true)

        let query = token.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRoot = root
        pluginAutocompleteQuery = query
        isPluginAutocompleteVisible = true
        let hasCachedPluginIndex = cachedPluginSearchIndexByRoot[normalizedRoot] != nil
        let rootIsUnsupported = unsupportedPluginsAutocompleteRoots.contains(normalizedRoot)
        isPluginAutocompleteLoading = !hasCachedPluginIndex && !rootIsUnsupported
        if let cachedIndex = cachedPluginSearchIndexByRoot[normalizedRoot] {
            pluginAutocompleteItems = filteredPluginAutocompleteItems(for: query, indexedPlugins: cachedIndex)
            isPluginAutocompleteVisible = !pluginAutocompleteItems.isEmpty
        } else {
            pluginAutocompleteItems = []
        }
        pluginAutocompleteDebounceTask?.cancel()

        let expectedQuery = query

        pluginAutocompleteDebounceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                try await Task.sleep(nanoseconds: pluginAutocompleteDebounceNanoseconds)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            do {
                if unsupportedPluginsAutocompleteRoots.contains(normalizedRoot),
                   cachedPluginSearchIndexByRoot[normalizedRoot] == nil {
                    guard self.pluginAutocompleteQuery == expectedQuery else { return }
                    self.pluginAutocompleteItems = []
                    self.isPluginAutocompleteLoading = false
                    self.isPluginAutocompleteVisible = false
                    return
                }

                let indexedPlugins: [TurnPluginSearchIndexEntry]
                if let cachedIndex = self.cachedPluginSearchIndexByRoot[normalizedRoot] {
                    indexedPlugins = cachedIndex
                } else {
                    let listedPlugins = try await codex.listPlugins(cwds: [normalizedRoot], forceReload: false)
                    guard !Task.isCancelled else { return }
                    indexedPlugins = listedPlugins
                        .map(TurnPluginSearchIndexEntry.init(plugin:))
                    self.cachedPluginSearchIndexByRoot[normalizedRoot] = indexedPlugins
                }

                guard !Task.isCancelled else { return }
                guard self.pluginAutocompleteQuery == expectedQuery else { return }

                self.pluginAutocompleteItems = self.filteredPluginAutocompleteItems(
                    for: expectedQuery,
                    indexedPlugins: indexedPlugins
                )
                self.isPluginAutocompleteLoading = false
                self.isPluginAutocompleteVisible = !self.pluginAutocompleteItems.isEmpty
            } catch {
                guard self.pluginAutocompleteQuery == expectedQuery else { return }

                if Self.isMethodNotFoundRPCError(error) {
                    self.unsupportedPluginsAutocompleteRoots.insert(normalizedRoot)
                }

                self.pluginAutocompleteItems = []
                self.isPluginAutocompleteLoading = false
                self.isPluginAutocompleteVisible = false
            }
        }
    }

    // Replaces `@query` with `@filename` in text and adds chip above input.
    func onSelectFileAutocomplete(_ item: CodexFuzzyFileMatch) {
        clearComposerReviewSelectionIfNeededForNonReviewContent()

        let fullPath = item.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? item.fileName
            : item.path

        // Replace @query with @filename inline in the text.
        if let updatedInput = Self.replacingTrailingFileAutocompleteToken(
            in: input, with: item.fileName
        ) {
            input = updatedInput
        }

        if !composerMentionedFiles.contains(where: { $0.path == fullPath }) {
            composerMentionedFiles.append(
                TurnComposerMentionedFile(fileName: item.fileName, path: fullPath)
            )
        }
        resetFileAutocompleteState()
    }

    // Replaces `@query` with `@plugin` and stores the app-server mention item for turn/start.
    func onSelectPluginAutocomplete(_ plugin: CodexPluginMetadata) {
        clearComposerReviewSelectionIfNeededForNonReviewContent()

        let normalizedPluginName = plugin.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMentionPath = plugin.mentionPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPluginName.isEmpty, !normalizedMentionPath.isEmpty else {
            resetPluginAutocompleteState()
            return
        }

        if let updatedInput = Self.replacingTrailingPluginAutocompleteToken(
            in: input,
            with: normalizedPluginName
        ) {
            input = updatedInput
        }

        if !composerMentionedPlugins.contains(where: { $0.path == normalizedMentionPath }) {
            composerMentionedPlugins.append(
                TurnComposerMentionedPlugin(
                    name: normalizedPluginName,
                    path: normalizedMentionPath,
                    displayName: plugin.displayName
                )
            )
        }

        resetPluginAutocompleteState()
    }

    // Replaces `$query` or `/query` with the selected skill token and stores the turn/start mention.
    func onSelectSkillAutocomplete(_ skill: CodexSkillMetadata) {
        clearComposerReviewSelectionIfNeededForNonReviewContent()

        let normalizedSkillName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSkillName.isEmpty else {
            resetSkillAutocompleteState()
            return
        }

        if let updatedInput = Self.replacingTrailingSkillAutocompleteToken(
            in: input, with: normalizedSkillName
        ) {
            input = updatedInput
        }

        let normalizedPath = skill.path?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !composerMentionedSkills.contains(where: { $0.name.caseInsensitiveCompare(normalizedSkillName) == .orderedSame }) {
            composerMentionedSkills.append(
                TurnComposerMentionedSkill(
                    name: normalizedSkillName,
                    path: (normalizedPath?.isEmpty == false) ? normalizedPath : nil,
                    description: skill.description
                )
            )
        }

        resetSkillAutocompleteState()
    }

    // Keeps `/` command discovery separate from @/$ autocomplete while supporting a bare trailing slash.
    func onInputChangedForSlashCommandAutocomplete(
        _ text: String,
        activeTurnID: String?
    ) {
        clearComposerReviewSelectionIfNeededForInput(text)

        guard !isComposerInteractionLocked(activeTurnID: activeTurnID) else {
            resetSlashCommandState(clearPendingSelection: true)
            return
        }

        switch slashCommandPanelState {
        case .codeReviewTargets, .forkDestinations:
            return
        case .hidden, .commands:
            break
        }

        guard let token = Self.trailingSlashCommandToken(in: text) else {
            if case .commands = slashCommandPanelState {
                resetSlashCommandState()
            }
            return
        }

        let matchingCommands = TurnComposerSlashCommand.filtered(matching: token.query)
        guard token.query.isEmpty || !matchingCommands.isEmpty else {
            if case .commands = slashCommandPanelState {
                resetSlashCommandState()
            }
            return
        }

        resetFileAutocompleteState()
        resetSkillAutocompleteState()
        resetPluginAutocompleteState()
        slashCommandPanelState = .commands(query: token.query)
    }

    // Turns the selected slash command into the matching inline composer behavior.
    func onSelectSlashCommand(
        _ command: TurnComposerSlashCommand,
        availableForkDestinations: [TurnComposerForkDestination] = [.local]
    ) {
        switch command {
        case .codeReview:
            removeTrailingSlashCommandTokenFromInputIfNeeded()
            armCodeReviewSelection(command: command, target: nil)
        case .compact:
            removeTrailingSlashCommandTokenFromInputIfNeeded()
            resetSlashCommandState(clearPendingSelection: true)
        case .feedback:
            removeTrailingSlashCommandTokenFromInputIfNeeded()
            resetSlashCommandState(clearPendingSelection: true)
        case .fork:
            slashCommandPanelState = .forkDestinations(availableForkDestinations)
        case .goal:
            removeTrailingSlashCommandTokenFromInputIfNeeded()
            resetSlashCommandState(clearPendingSelection: true)
        case .status:
            removeTrailingSlashCommandTokenFromInputIfNeeded()
            resetSlashCommandState(clearPendingSelection: true)
        case .subagents:
            armSubagentsSelection()
        }
    }

    func onSelectCodeReviewTarget(_ target: TurnComposerReviewTarget) {
        removeTrailingSlashCommandTokenFromInputIfNeeded()
        armCodeReviewSelection(command: .codeReview, target: target)
    }

    // Keeps slash token cleanup and submenu dismissal consistent before a fork flow reroutes threads.
    func onSelectForkDestination(_ destination: TurnComposerForkDestination) {
        prepareForThreadRerouteFromSlashCommand()
    }

    func clearComposerReviewSelection() {
        composerReviewSelection = nil
        resetSlashCommandState()
    }

    func clearSubagentsSelection() {
        isSubagentsSelectionArmed = false
        resetSlashCommandState(clearPendingSelection: true)
    }

    func removeMentionedFile(id: String) {
        if let mention = composerMentionedFiles.first(where: { $0.id == id }), mention.uploadedDeviceID == nil {
            let ambiguousKeys = Self.ambiguousFileNameAliasKeys(in: composerMentionedFiles)
            let collisionKey = Self.fileNameAliasCollisionKey(for: mention.fileName)
            let allowFileNameAliases = collisionKey.map { !ambiguousKeys.contains($0) } ?? true
            input = Self.removingFileMentionAliases(
                for: mention,
                from: input,
                allowFileNameAliases: allowFileNameAliases
            )
        }
        composerMentionedFiles.removeAll(where: { $0.id == id })
    }

    func removeMentionedSkill(id: String) {
        if let mention = composerMentionedSkills.first(where: { $0.id == id }) {
            input = Self.removeBoundedToken("$\(mention.name)", from: input)
            input = Self.removeBoundedToken("/\(mention.name)", from: input)
        }
        composerMentionedSkills.removeAll(where: { $0.id == id })
    }

    func removeMentionedPlugin(id: String) {
        if let mention = composerMentionedPlugins.first(where: { $0.id == id }) {
            input = Self.removeBoundedToken("@\(mention.name)", from: input)
        }
        composerMentionedPlugins.removeAll(where: { $0.id == id })
    }

    func openCamera(codex: CodexService) {
        guard remainingAttachmentSlots > 0 else {
            codex.lastErrorMessage = "You can attach up to \(maxComposerImages) images per message."
            return
        }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            codex.lastErrorMessage = "Camera is not available on this device."
            return
        }
        isCameraPresented = true
    }

    func enqueueCapturedImageData(_ data: Data, codex: CodexService, threadID: String) {
        enqueuePastedImageData([data], codex: codex, threadID: threadID)
    }

    func openPhotoLibraryPicker(codex: CodexService) {
        guard remainingAttachmentSlots > 0 else {
            codex.lastErrorMessage = "You can attach up to \(maxComposerImages) images per message."
            return
        }

        isPhotoPickerPresented = true
    }

    // Converts the picker results into loading slots and async image pipeline jobs.
    func enqueuePhotoPickerItems(_ items: [PhotosPickerItem], codex: CodexService, threadID: String) {
        guard !items.isEmpty else {
            return
        }

        let intakePlan = TurnComposerAttachmentIntakePlan.make(
            requestedCount: items.count,
            remainingSlots: remainingAttachmentSlots
        )

        guard intakePlan.acceptedCount > 0 else {
            codex.lastErrorMessage = "You can attach up to \(maxComposerImages) images per message."
            return
        }

        let acceptedItems = Array(items.prefix(intakePlan.acceptedCount))
        if intakePlan.hasOverflow {
            codex.lastErrorMessage = "Only \(maxComposerImages) images are allowed per message."
        }

        clearComposerReviewSelectionIfNeededForNonReviewContent()

        let attachmentJobs = acceptedItems.map { item in
            (id: UUID().uuidString, item: item)
        }
        for job in attachmentJobs {
            composerAttachments.append(TurnComposerImageAttachment(id: job.id, state: .loading))
        }
        saveLocalDraft(codex: codex, threadID: threadID)
        let expectedDraftMergeRevision = codex.composerDraftMergeRevision(for: threadID)
        let expectedDraftMergeEpoch = codex.composerDraftMergeEpoch
        let attachmentOrder = composerAttachments.map(\.id)

        for job in attachmentJobs {
            attachmentLoadTasks[job.id] = Task { @MainActor [weak self] in
                let state = await Self.loadComposerAttachmentState(from: job.item)
                guard !Task.isCancelled else { return }
                Self.completeAttachmentLoad(
                    state,
                    id: job.id,
                    viewModel: self,
                    expectedDraftMergeRevision: expectedDraftMergeRevision,
                    expectedDraftMergeEpoch: expectedDraftMergeEpoch,
                    attachmentOrder: attachmentOrder,
                    codex: codex,
                    threadID: threadID
                )
            }
        }
    }

    // Reuses the picker intake pipeline so pasted images obey the same limits and processing.
    func enqueuePastedImageData(_ imageDataItems: [Data], codex: CodexService, threadID: String) {
        guard !imageDataItems.isEmpty else {
            return
        }

        let intakePlan = TurnComposerAttachmentIntakePlan.make(
            requestedCount: imageDataItems.count,
            remainingSlots: remainingAttachmentSlots
        )

        guard intakePlan.acceptedCount > 0 else {
            codex.lastErrorMessage = "You can attach up to \(maxComposerImages) images per message."
            return
        }

        let acceptedItems = Array(imageDataItems.prefix(intakePlan.acceptedCount))
        if intakePlan.hasOverflow {
            codex.lastErrorMessage = "Only \(maxComposerImages) images are allowed per message."
        }

        clearComposerReviewSelectionIfNeededForNonReviewContent()

        let attachmentJobs = acceptedItems.map { imageData in
            (id: UUID().uuidString, imageData: imageData)
        }
        for job in attachmentJobs {
            composerAttachments.append(TurnComposerImageAttachment(id: job.id, state: .loading))
        }
        saveLocalDraft(codex: codex, threadID: threadID)
        let expectedDraftMergeRevision = codex.composerDraftMergeRevision(for: threadID)
        let expectedDraftMergeEpoch = codex.composerDraftMergeEpoch
        let attachmentOrder = composerAttachments.map(\.id)

        for job in attachmentJobs {
            attachmentLoadTasks[job.id] = Task { @MainActor [weak self] in
                let state = await Self.loadComposerAttachmentState(fromData: job.imageData)
                guard !Task.isCancelled else { return }
                Self.completeAttachmentLoad(
                    state,
                    id: job.id,
                    viewModel: self,
                    expectedDraftMergeRevision: expectedDraftMergeRevision,
                    expectedDraftMergeEpoch: expectedDraftMergeEpoch,
                    attachmentOrder: attachmentOrder,
                    codex: codex,
                    threadID: threadID
                )
            }
        }
    }

    private func updateComposerAttachment(
        id: String,
        state: TurnComposerImageAttachmentState,
        codex: CodexService,
        threadID: String,
        advancesAttachmentMergeRevision: Bool = true
    ) {
        guard let index = composerAttachments.firstIndex(where: { $0.id == id }) else {
            return
        }

        composerAttachments[index].state = state
        saveLocalDraft(
            codex: codex,
            threadID: threadID,
            persistToDisk: true,
            advancesAttachmentMergeRevision: advancesAttachmentMergeRevision
        )
    }

    // Routes a finished decode into a surviving tile, or into the saved draft if it is still merge-safe.
    static func completeAttachmentLoad(
        _ state: TurnComposerImageAttachmentState,
        id attachmentID: String,
        viewModel: TurnViewModel?,
        expectedDraftMergeRevision: Int,
        expectedDraftMergeEpoch: Int = 0,
        attachmentOrder: [String] = [],
        codex: CodexService,
        threadID: String
    ) {
        guard codex.composerDraftMergeEpoch == expectedDraftMergeEpoch else {
            viewModel?.attachmentLoadTasks[attachmentID] = nil
            return
        }

        if let viewModel {
            if viewModel.detachedAttachmentLoadIDs.remove(attachmentID) != nil {
                if state == .failed,
                   viewModel.composerAttachments.contains(where: { $0.id == attachmentID }) {
                    viewModel.updateComposerAttachment(
                        id: attachmentID,
                        state: state,
                        codex: codex,
                        threadID: threadID,
                        advancesAttachmentMergeRevision: false
                    )
                    return
                }
                mergeDecodedAttachmentIntoSavedDraft(
                    state,
                    id: attachmentID,
                    expectedDraftMergeRevision: expectedDraftMergeRevision,
                    expectedDraftMergeEpoch: expectedDraftMergeEpoch,
                    attachmentOrder: attachmentOrder,
                    codex: codex,
                    threadID: threadID
                )
                return
            }
            defer { viewModel.attachmentLoadTasks[attachmentID] = nil }
            guard viewModel.composerAttachments.contains(where: { $0.id == attachmentID }) else {
                return
            }
            viewModel.updateComposerAttachment(
                id: attachmentID,
                state: state,
                codex: codex,
                threadID: threadID,
                advancesAttachmentMergeRevision: false
            )
            return
        }
        mergeDecodedAttachmentIntoSavedDraft(
            state,
            id: attachmentID,
            expectedDraftMergeRevision: expectedDraftMergeRevision,
            expectedDraftMergeEpoch: expectedDraftMergeEpoch,
            attachmentOrder: attachmentOrder,
            codex: codex,
            threadID: threadID
        )
    }

    // The draft snapshot saved on disappear only keeps .ready attachments, so a late decode
    // merges only while the pending loading attachment and Mac-scoped draft storage still match.
    private static func mergeDecodedAttachmentIntoSavedDraft(
        _ state: TurnComposerImageAttachmentState,
        id attachmentID: String,
        expectedDraftMergeRevision: Int,
        expectedDraftMergeEpoch: Int,
        attachmentOrder: [String],
        codex: CodexService,
        threadID: String
    ) {
        guard case .ready = state else { return }
        guard codex.composerDraftMergeEpoch == expectedDraftMergeEpoch else { return }
        guard codex.composerDraftMergeRevision(for: threadID) == expectedDraftMergeRevision else { return }
        guard codex.canMergePendingComposerAttachment(id: attachmentID, for: threadID) else { return }
        let existing = codex.composerDraft(for: threadID)
        var attachments = existing?.attachments ?? []
        guard !attachments.contains(where: { $0.id == attachmentID }) else {
            codex.markPendingComposerAttachmentMerged(id: attachmentID, for: threadID)
            return
        }
        attachments.append(TurnComposerImageAttachment(id: attachmentID, state: state))
        attachments = orderedDraftAttachments(attachments, attachmentOrder: attachmentOrder)

        let merged = TurnComposerLocalDraft(
            input: existing?.input ?? "",
            mentionedFiles: existing?.mentionedFiles ?? [],
            mentionedSkills: existing?.mentionedSkills ?? [],
            mentionedPlugins: existing?.mentionedPlugins ?? [],
            attachments: attachments,
            reviewSelection: existing?.reviewSelection,
            isPlanModeArmed: existing?.isPlanModeArmed ?? false,
            isSubagentsSelectionArmed: existing?.isSubagentsSelectionArmed ?? false,
            updatedAt: Date()
        )
        codex.setComposerDraft(
            merged,
            for: threadID,
            persistToDisk: true,
            advancesAttachmentMergeRevision: false
        )
        codex.markPendingComposerAttachmentMerged(id: attachmentID, for: threadID)
    }

    private static func orderedDraftAttachments(
        _ attachments: [TurnComposerImageAttachment],
        attachmentOrder: [String]
    ) -> [TurnComposerImageAttachment] {
        guard !attachmentOrder.isEmpty else {
            return attachments
        }

        var orderByID: [String: Int] = [:]
        for (index, id) in attachmentOrder.enumerated() where orderByID[id] == nil {
            orderByID[id] = index
        }

        return attachments.enumerated()
            .sorted { lhs, rhs in
                let lhsOrder = orderByID[lhs.element.id] ?? Int.max
                let rhsOrder = orderByID[rhs.element.id] ?? Int.max
                if lhsOrder != rhsOrder {
                    return lhsOrder < rhsOrder
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
