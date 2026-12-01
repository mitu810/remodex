// FILE: ContentView+ConnectionFlow.swift
// Purpose: Handles ContentView sheets, pairing/reconnect actions, completion banners, and Mac context transitions.
// Layer: View
// Exports: ContentView connection flow helpers
// Depends on: SwiftUI, UIKit, CodexService, ContentViewModel

import SwiftUI
import UIKit

extension ContentView {
    func bridgeUpdateSheet(prompt: CodexBridgeUpdatePrompt) -> some View {
        BridgeUpdateSheet(
            prompt: prompt,
            isRetrying: isRetryingBridgeUpdate,
            onRetry: {
                retryBridgeConnectionAfterUpdate()
            },
            onScanNewQR: {
                presentManualScannerForBridgeRecovery()
            },
            onDismiss: {
                dismissPresentedRootSheet()
            }
        )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    func whatsNewSheet(version: String) -> some View {
        WhatsNewSheet(
            version: version,
            onDismiss: {
                dismissPresentedRootSheet()
            }
        )
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // Re-tries the saved relay session after the user updates the Mac package.
    private func retryBridgeConnectionAfterUpdate() {
        guard !isRetryingBridgeUpdate else {
            return
        }

        isRetryingBridgeUpdate = true

        Task {
            if codex.isConnected {
                dismissPresentedRootSheet()
                await codex.refreshBridgeVersionState()
                return
            }
            await viewModel.toggleConnection(codex: codex)
            await MainActor.run {
                isRetryingBridgeUpdate = false
            }
        }
    }

    // Switches the user back to the QR path when the old relay session is no longer useful.
    private func presentManualScannerForBridgeRecovery() {
        guard !isShowingManualScanner else {
            return
        }

        hasDismissedAutomaticScanner = false
        scannerCanReturnToOnboarding = false
        isShowingManualScanner = true
        dismissPresentedRootSheet()

        stopReconnectForManualPairing()
    }

    private func stopReconnectForManualPairing() {
        macSwitchTask?.cancel()
        viewModel.stopAutoReconnectForManualScan(codex: codex)
    }

    // Give the scanner exclusive ownership before a scanned invitation can arrive.
    func presentManualScannerAfterStoppingReconnect() {
        guard !isShowingManualScanner else {
            return
        }

        hasDismissedAutomaticScanner = false
        scannerCanReturnToOnboarding = false
        isShowingManualScanner = true

        stopReconnectForManualPairing()
    }

    func presentMyMacsScanner() {
        hasDismissedAutomaticScanner = true
        presentManualScannerAfterStoppingReconnect()
    }

    func presentMyMacsPairingCode() {
        hasDismissedAutomaticScanner = true
        presentManualPairingEntryAfterStoppingReconnect()
    }

    // Re-opens the scanner after the user backed out to the empty state without a saved pairing.
    func presentAutomaticScanner() {
        withAnimation {
            hasDismissedAutomaticScanner = false
        }
    }

    // Hides the scanner without forcing the user straight back into the camera on the next render pass.
    func dismissScannerToHome() {
        withAnimation {
            isShowingManualScanner = false
            hasDismissedAutomaticScanner = true
            scannerCanReturnToOnboarding = false
        }
    }

    // Lets first-run pairing step back into onboarding without changing later recovery flows.
    func returnFromScannerToOnboarding() {
        codex.shouldAutoReconnectOnForeground = false
        codex.connectionRecoveryState = .idle
        codex.lastErrorMessage = nil

        withAnimation {
            isShowingManualScanner = false
            hasDismissedAutomaticScanner = false
            scannerCanReturnToOnboarding = false
            hasSeenOnboarding = false
        }
    }

    // Keeps QR and code recovery as one quiet secondary row under the main reconnect CTA.
    var reconnectSecondaryActions: some View {
        HStack(spacing: 10) {
            secondaryReconnectActionButton(String(localized: "New QR Code")) {
                presentManualScannerAfterStoppingReconnect()
            }
            .disabled(isPreparingManualScanner)

            secondaryReconnectActionButton(String(localized: "Pair with Code")) {
                presentManualPairingEntryAfterStoppingReconnect()
            }
            .disabled(isPreparingManualScanner || isResolvingManualPairingCode)
        }
    }

    // Keeps the destructive saved-pair action visually separate from the reconnect controls.
    var reconnectFooterAction: some View {
        Button("Forget Pair") {
            forgetReconnectCandidate()
        }
        .font(AppFont.caption(weight: .semibold))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
    }

    // Mirrors the reconnect button corner language in a lighter outline-only treatment.
    private func secondaryReconnectActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppFont.subheadline(weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
        .foregroundStyle(.primary)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .buttonStyle(.plain)
    }

    // Opens manual code entry directly from the home state so the scanner stays QR-only.
    func presentManualPairingEntryAfterStoppingReconnect() {
        guard !isResolvingManualPairingCode else {
            return
        }

        manualPairingErrorMessage = nil
        let clipboardString = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !clipboardString.isEmpty {
            manualPairingCode = clipboardString
        }
        isShowingManualPairingEntry = true

        stopReconnectForManualPairing()
    }

    func submitManualPairingCode() {
        guard !isResolvingManualPairingCode else {
            return
        }

        let pendingCode = manualPairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pendingCode.isEmpty else {
            manualPairingErrorMessage = String(localized: "Enter a valid pairing code.")
            return
        }
        isResolvingManualPairingCode = true
        manualPairingErrorMessage = nil

        Task { @MainActor in
            defer { isResolvingManualPairingCode = false }

            stopReconnectForManualPairing()

            do {
                let pairingPayload: CodexPairingQRPayload
                switch validatePairingQRCode(pendingCode) {
                case .success(let payload):
                    pairingPayload = payload
                case .shortCode(let code):
                    pairingPayload = try await codex.resolvePairingCode(code)
                case .scanError(let message):
                    throw CodexSecureTransportError.invalidQR(message)
                case .bridgeUpdateRequired(let prompt):
                    codex.bridgeUpdatePrompt = prompt
                    return
                }

                isShowingManualPairingEntry = false
                manualPairingCode = ""
                withAnimation {
                    hasSeenOnboarding = true
                    isShowingManualScanner = false
                    hasDismissedAutomaticScanner = true
                    scannerCanReturnToOnboarding = false
                }
                startScannedMacSwitch(pairingPayload)
            } catch {
                manualPairingErrorMessage = error.localizedDescription
            }
        }
    }

    func startNewThreadFromMissingNotificationAlert() async {
        do {
            let thread = try await codex.startThread()
            selectedThread = thread
        } catch {
            codex.lastErrorMessage = codex.userFacingTurnErrorMessage(from: error)
        }
    }

    // Auto-hides the banner unless the user taps through to the finished chat first.
    func scheduleThreadCompletionBannerDismiss(for banner: CodexThreadCompletionBanner?) {
        threadCompletionBannerDismissTask?.cancel()

        guard let banner else {
            threadCompletionBannerDismissTask = nil
            return
        }

        threadCompletionBannerDismissTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if codex.threadCompletionBanner?.id == banner.id {
                    codex.threadCompletionBanner = nil
                }
            }
        }
    }

    // Lets the user jump straight to the chat that produced the ready sidebar badge.
    func openCompletedThreadFromBanner(_ banner: CodexThreadCompletionBanner) {
        threadCompletionBannerDismissTask?.cancel()
        codex.threadCompletionBanner = nil
        clearDisplayIslandOutcome(for: banner.threadId)
        syncDisplayIsland()

        guard let thread = codex.threads.first(where: { $0.id == banner.threadId }) else {
            return
        }

        openThreadFromSidebar(thread)
    }

    func dismissThreadCompletionBanner() {
        if let banner = codex.threadCompletionBanner {
            clearDisplayIslandOutcome(for: banner.threadId)
        }
        threadCompletionBannerDismissTask?.cancel()
        codex.threadCompletionBanner = nil
        syncDisplayIsland()
    }

    func clearDisplayIslandOutcome(for threadId: String) {
        displayIslandCoordinator.clearOutcome(
            for: threadId,
            codex: codex
        )
    }

    func syncDisplayIsland() {
        displayIslandCoordinator.sync(codex: codex)
    }

    // Keeps selected thread coherent with server list updates.
    func syncSelectedThread(with threads: [CodexThread]) {
        guard !isOpeningNewChatFromSidebar else { return }

        if let selected = selectedThread,
           !threads.contains(where: { $0.id == selected.id }) {
            if codex.activeThreadId == selected.id {
                return
            }
            selectedThread = codex.pendingNotificationOpenThreadID == nil ? threads.first : nil
            return
        }

        if let selected = selectedThread,
           let refreshed = threads.first(where: { $0.id == selected.id }) {
            selectedThread = refreshed
            return
        }

        if selectedThread == nil,
           codex.activeThreadId == nil,
           !suppressAutomaticThreadSelection,
           codex.pendingNotificationOpenThreadID == nil,
           let first = threads.first {
            selectedThread = first
        }
    }

    private func prepareForMacContextTransition() {
        hasDismissedAutomaticScanner = true
        suppressAutomaticThreadSelection = true
        selectedThread = nil
        codex.activeThreadId = nil
        if isSidebarOpen {
            closeSidebar()
        }
    }

    private func captureMacContextTransitionSnapshot() -> MacContextTransitionSnapshot {
        MacContextTransitionSnapshot(
            deviceID: codex.normalizedCurrentTrustedMacDeviceId,
            selectedThread: selectedThread,
            activeThreadId: codex.activeThreadId,
            suppressAutomaticThreadSelection: suppressAutomaticThreadSelection
        )
    }

    // Restores the chat selection only when the service kept an existing Mac alive after a failed saved-device switch.
    private func restoreMacContextTransitionSnapshotIfStillConnected(_ snapshot: MacContextTransitionSnapshot) {
        guard snapshot.deviceID == codex.normalizedCurrentTrustedMacDeviceId, codex.isSessionReady else { return }

        if let selectedThread = snapshot.selectedThread {
            self.selectedThread = codex.threads.first(where: { $0.id == selectedThread.id }) ?? selectedThread
        } else {
            self.selectedThread = nil
        }
        codex.activeThreadId = snapshot.activeThreadId
        suppressAutomaticThreadSelection = snapshot.suppressAutomaticThreadSelection
    }

    func connectPairedDevice(_ deviceID: String) async throws {
        let task = enqueueDeviceSwitch(navigateOnSuccess: false) {
            try await viewModel.switchToTrustedMac(deviceId: deviceID, codex: codex)
        } isAlreadyConnected: {
            codex.hasReadySession(for: deviceID)
        }
        try await task.value
        guard codex.hasReadySession(for: deviceID) else { throw CodexServiceError.disconnected }
    }

    func switchToTrustedMac(_ deviceId: String) {
        enqueueDeviceSwitch {
            try await self.viewModel.switchToTrustedMac(deviceId: deviceId, codex: self.codex)
        } isAlreadyConnected: {
            self.codex.hasReadySession(for: deviceId)
        }
    }

    func startScannedMacSwitch(_ pairingPayload: CodexPairingQRPayload) {
        enqueueDeviceSwitch {
            try await self.viewModel.switchToScannedMac(pairingPayload: pairingPayload, codex: self.codex)
        }
    }

    // Retire the previous owner synchronously; a delayed network callback cannot hold up the new selection.
    @discardableResult
    private func enqueueDeviceSwitch(
        navigateOnSuccess: Bool = true,
        _ operation: @escaping @MainActor () async throws -> Void,
        isAlreadyConnected: @escaping @MainActor () -> Bool = { false }
    ) -> Task<Void, Error> {
        macSwitchTask?.cancel()
        viewModel.requestMacSwitchCancellation(codex: codex)
        let requestID = UUID()
        macSwitchRequestID = requestID
        let task = Task<Void, Error> {
            defer {
                if macSwitchRequestID == requestID {
                    macSwitchRequestID = nil
                    macSwitchTask = nil
                    if codex.shouldAutoReconnectOnForeground {
                        Task { await attemptSavedMacReconnectRecoveryIfNeeded() }
                    }
                }
            }
            guard !Task.isCancelled, macSwitchRequestID == requestID else { throw CancellationError() }
            guard !isAlreadyConnected() else { return }
            let contextTransitionSnapshot = captureMacContextTransitionSnapshot()
            prepareForMacContextTransition()
            do {
                try await operation()
                if navigateOnSuccess && !Task.isCancelled {
                    navigationPath.removeAll()
                }
            } catch {
                if macSwitchRequestID == requestID {
                    restoreMacContextTransitionSnapshotIfStillConnected(contextTransitionSnapshot)
                }
                throw error
            }
        }
        macSwitchTask = task
        return task
    }

    func cancelMacSwitch() {
        guard let macSwitchTask else {
            return
        }

        macSwitchTask.cancel()
        viewModel.requestMacSwitchCancellation(codex: codex)
    }

    func forgetReconnectCandidate() {
        if let deviceId = codex.normalizedCurrentTrustedMacDeviceId {
            forgetTrustedMac(deviceId)
        } else {
            codex.forgetReconnectCandidate()
        }
    }

    func forgetTrustedMac(_ deviceId: String) {
        guard codex.normalizedCurrentTrustedMacDeviceId == deviceId || viewModel.switchingMacDeviceId == deviceId else {
            codex.forgetTrustedMac(deviceId: deviceId)
            return
        }
        enqueueDeviceSwitch {
            try await viewModel.forgetDeviceAndConnectFallback(deviceId, codex: codex)
        }
    }
}
