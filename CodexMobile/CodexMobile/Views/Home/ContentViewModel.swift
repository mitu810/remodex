// FILE: ContentViewModel.swift
// Purpose: Owns non-visual orchestration logic for the root screen (connection, relay pairing, sync throttling).
// Layer: ViewModel
// Exports: ContentViewModel
// Depends on: CryptoKit, Foundation, Observation, CodexService, SecureStore

import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class ContentViewModel {
    private var hasAttemptedInitialAutoConnect = false
    private var lastSidebarOpenSyncAt: Date = .distantPast
    private let autoReconnectBackoffNanoseconds: [UInt64] = [1_000_000_000, 3_000_000_000]
    private let slowReconnectBackoffNanoseconds: UInt64 = 30_000_000_000
    private let launchReconnectAttemptLimit = 10
    private let reconnectSleepChunkNanoseconds: UInt64 = 100_000_000
    private(set) var isRunningAutoReconnect = false
    private(set) var isRunningManualReconnect = false
    private var autoReconnectGeneration = 0
    private var manualReconnectGeneration = 0
    private var deviceSwitchID: UUID?
    @ObservationIgnored private var restoreInterruptedQRPairing: (() -> Void)?
    var isSwitchingMac: Bool { switchingMacDeviceId != nil }
    private(set) var switchingMacDeviceId: String?
    private(set) var macSwitchNotice: String?
    private var shouldCancelManualReconnect = false
    // Test hooks keep reconnect verification fast without changing production retry behavior.
    @ObservationIgnored var reconnectAttemptLimitOverride: Int?
    @ObservationIgnored var launchReconnectAttemptLimitOverride: Int?
    @ObservationIgnored var connectOverride: ((CodexService, String) async throws -> Void)?
    @ObservationIgnored var reconnectSleepOverride: ((UInt64) async -> Void)?
    @ObservationIgnored var reconnectSleepChunkNanosecondsOverride: UInt64?

    private struct RelaySessionSnapshot {
        let relaySessionId: String?
        let relayUrl: String?
        let relayMacDeviceId: String?
        let relayMacIdentityPublicKey: String?
        let relayProtocolVersion: Int
        let lastAppliedBridgeOutboundSeq: Int
        let lastAppliedBridgeReplayEpoch: String?
        let shouldForceQRBootstrapOnNextHandshake: Bool
        let trustedReconnectFailureCount: Int
        let secureConnectionState: CodexSecureConnectionState
        let secureMacFingerprint: String?
    }

    var isAttemptingAutoReconnect: Bool {
        isRunningAutoReconnect
    }

    var isAttemptingManualReconnect: Bool {
        isRunningManualReconnect
    }

    // Throttles sidebar-open sync requests to avoid redundant thread refresh churn.
    func shouldRequestSidebarFreshSync(isConnected: Bool) -> Bool {
        guard isConnected else {
            return false
        }

        let now = Date()
        guard now.timeIntervalSince(lastSidebarOpenSyncAt) >= 0.8 else {
            return false
        }

        lastSidebarOpenSyncAt = now
        return true
    }

    // Connects or disconnects the relay.
    func toggleConnection(codex: CodexService) async {
        if codex.isSessionReady {
            await codex.disconnect()
            codex.clearSavedRelaySession()
            return
        }

        guard !isRunningManualReconnect else {
            return
        }

        // Flips the UI into an immediate busy state before the reconnect handoff reaches the socket layer.
        shouldCancelManualReconnect = false
        isRunningManualReconnect = true
        manualReconnectGeneration &+= 1
        let generation = manualReconnectGeneration
        let shouldContinue = { self.manualReconnectGeneration == generation && self.shouldContinueManualReconnect }
        defer {
            if manualReconnectGeneration == generation { isRunningManualReconnect = false }
        }

        await stopAutoReconnectForManualRetry(codex: codex)

        guard shouldContinue() else { return }
        do {
            try await connectWithAutoRecovery(
                codex: codex,
                performAutoRetry: true,
                continueWhile: shouldContinue,
                serverURLProvider: {
                    try await self.resolveReconnectURLRetryingNetworkFailure(
                        codex: codex,
                        deviceID: codex.normalizedCurrentTrustedMacDeviceId,
                        continueWhile: shouldContinue
                    )
                }
            )
        } catch {
            if !shouldContinue() || isCancellationLikeError(error) {
                return
            }
            if codex.lastErrorMessage?.isEmpty ?? true {
                codex.lastErrorMessage = codex.userFacingConnectFailureMessage(error)
            }
        }
    }

    // Lets a manual reconnect tap interrupt a stuck foreground recovery loop.
    func stopAutoReconnectForManualRetry(codex: CodexService) async {
        guard isRunningAutoReconnect || codex.isConnecting || codex.shouldAutoReconnectOnForeground else {
            return
        }

        codex.shouldAutoReconnectOnForeground = false
        codex.connectionRecoveryState = .retrying(attempt: 0, message: "Preparing reconnect...")
        codex.lastErrorMessage = nil
        invalidateAutoReconnect()
        codex.cancelTrustedSessionResolve()

        if codex.isConnecting || codex.isConnected {
            await codex.disconnect()
        }

    }

    // Lets the manual QR flow take over instead of competing with the foreground reconnect loop.
    func stopAutoReconnectForManualScan(codex: CodexService) {
        if deviceSwitchID != nil {
            requestMacSwitchCancellation(codex: codex)
            codex.shouldAutoReconnectOnForeground = false
        } else {
            cancelReconnectWork(codex: codex)
        }
    }

    private func cancelReconnectWork(codex: CodexService) {
        shouldCancelManualReconnect = true
        manualReconnectGeneration &+= 1
        isRunningManualReconnect = false
        invalidateAutoReconnect()
        codex.shouldAutoReconnectOnForeground = false
        codex.connectionRecoveryState = .idle
        codex.lastErrorMessage = nil
        codex.cancelTrustedSessionResolve()

        // Always tear down any lingering socket, pending RPCs, or secure handshake state,
        // even if `isConnecting` / `isConnected` already flipped during a prior drop.
        codex.disconnectImmediately()
    }

    private func invalidateAutoReconnect() {
        autoReconnectGeneration &+= 1
        isRunningAutoReconnect = false
    }

    // Attempts one automatic connection on app launch using saved relay session.
    func attemptAutoConnectOnLaunchIfNeeded(codex: CodexService) async {
        guard !hasAttemptedInitialAutoConnect else {
            return
        }
        hasAttemptedInitialAutoConnect = true

        guard !codex.isConnected, !codex.isConnecting else {
            return
        }

        guard codex.hasReconnectCandidate else {
            return
        }

        // Cold launches after device sleep often start before the bridge has re-registered
        // its fresh relay session, so use the foreground recovery loop instead of one short attempt.
        await reconnectAsOnLaunch(codex: codex)
    }

    private func reconnectAsOnLaunch(codex: CodexService, selectedDevice: String? = nil) async {
        codex.shouldAutoReconnectOnForeground = true
        await attemptAutoReconnectOnForegroundIfNeeded(
            codex: codex,
            maxAttempts: launchReconnectAttemptLimitOverride ?? launchReconnectAttemptLimit,
            selectedDevice: selectedDevice
        )
    }

    // Reconnects after benign background disconnects.
    func attemptAutoReconnectOnForegroundIfNeeded(codex: CodexService) async {
        await attemptAutoReconnectOnForegroundIfNeeded(
            codex: codex,
            maxAttempts: reconnectAttemptLimitOverride ?? 50
        )
    }

    // Reconnects after wake/cold-launch while allowing trusted session resolve to become live.
    private func attemptAutoReconnectOnForegroundIfNeeded(
        codex: CodexService,
        maxAttempts: Int,
        selectedDevice: String? = nil
    ) async {
        guard canContinueForegroundReconnect(codex, selectedDevice: selectedDevice),
              !isRunningAutoReconnect, !isRunningManualReconnect else {
            return
        }

        isRunningAutoReconnect = true
        autoReconnectGeneration &+= 1
        let generation = autoReconnectGeneration
        defer {
            if autoReconnectGeneration == generation { isRunningAutoReconnect = false }
        }

        var attempt = 0

        while autoReconnectGeneration == generation && canContinueForegroundReconnect(codex, selectedDevice: selectedDevice) {
            if let selectedDevice, codex.normalizedCurrentTrustedMacDeviceId != selectedDevice { return }
            if codex.isSessionReady {
                finishSuccessfulReconnect(codex)
                return
            }

            if codex.isConnecting {
                await sleepForReconnectBackoff(
                    300_000_000,
                    continueWhile: {
                        self.autoReconnectGeneration == generation
                            && self.canContinueForegroundReconnect(codex, selectedDevice: selectedDevice)
                    }
                )
                continue
            }

            let resolvingDeviceId = codex.normalizedCurrentTrustedMacDeviceId
            let reconnectResolution = await autoRecoveryReconnectURLResolution(codex: codex, selectedDevice: selectedDevice)
            guard autoReconnectGeneration == generation else { return }
            if let selectedDevice, codex.normalizedCurrentTrustedMacDeviceId != selectedDevice { return }
            if reconnectResolution.url == nil, resolvingDeviceId != codex.normalizedCurrentTrustedMacDeviceId {
                attempt = 0
                continue
            }
            guard reconnectResolution.shouldKeepRetrying else {
                codex.shouldAutoReconnectOnForeground = false
                codex.connectionRecoveryState = .idle
                return
            }
            guard canContinueForegroundReconnect(codex, selectedDevice: selectedDevice) else { return }

            guard let fullURL = reconnectResolution.url else {
                codex.lastErrorMessage = nil
                codex.connectionRecoveryState = .retrying(
                    attempt: max(1, attempt + 1),
                    message: "Reconnecting..."
                )
                let backoff = foregroundReconnectBackoff(attemptIndex: attempt, fastAttemptLimit: maxAttempts)
                attempt = min(attempt + 1, maxAttempts)
                await waitForForegroundReconnect(backoff, codex: codex, generation: generation, selectedDevice: selectedDevice)
                continue
            }
            do {
                codex.connectionRecoveryState = .retrying(
                    attempt: max(1, attempt + 1),
                    message: "Reconnecting..."
                )
                try await connect(codex: codex, serverURL: fullURL)
                guard autoReconnectGeneration == generation else { return }
                finishSuccessfulReconnect(codex)
                return
            } catch {
                guard autoReconnectGeneration == generation else { return }
                if let resolvingDeviceId, codex.trustedMacRecord(for: resolvingDeviceId) == nil {
                    attempt = 0
                    continue
                }
                if codex.secureConnectionState == .rePairRequired {
                    codex.connectionRecoveryState = .idle
                    codex.shouldAutoReconnectOnForeground = false
                    if codex.lastErrorMessage?.isEmpty ?? true {
                        codex.lastErrorMessage = codex.userFacingConnectFailureMessage(error)
                    }
                    return
                }

                if isCancellationLikeError(error) {
                    codex.connectionRecoveryState = .idle
                    return
                }

                if !codex.shouldAutoReconnectOnForeground {
                    codex.connectionRecoveryState = .idle
                    return
                }

                let isRetryable = codex.isRecoverableTransientConnectionError(error)
                    || codex.isBenignBackgroundDisconnect(error)
                    || codex.isRetryableSavedSessionConnectError(error)

                guard isRetryable else {
                    codex.connectionRecoveryState = .idle
                    codex.shouldAutoReconnectOnForeground = false
                    codex.lastErrorMessage = codex.userFacingConnectFailureMessage(error)
                    return
                }

                codex.lastErrorMessage = nil
                codex.connectionRecoveryState = .retrying(
                    attempt: attempt + 1,
                    message: codex.recoveryStatusMessage(for: error)
                )

                let backoff = foregroundReconnectBackoff(attemptIndex: attempt, fastAttemptLimit: maxAttempts)
                attempt = min(attempt + 1, maxAttempts)
                await waitForForegroundReconnect(backoff, codex: codex, generation: generation, selectedDevice: selectedDevice)
            }
        }
    }

    private func canContinueForegroundReconnect(_ codex: CodexService, selectedDevice: String?) -> Bool {
        let ownsSelection = selectedDevice != nil && switchingMacDeviceId == selectedDevice
        return codex.shouldAutoReconnectOnForeground && codex.isAppInForeground && !Task.isCancelled
            && (!isSwitchingMac || ownsSelection)
    }

    private func foregroundReconnectBackoff(attemptIndex: Int, fastAttemptLimit: Int) -> UInt64 {
        if attemptIndex >= fastAttemptLimit - 1 {
            return slowReconnectBackoffNanoseconds
        }
        return autoReconnectBackoffNanoseconds[min(attemptIndex, autoReconnectBackoffNanoseconds.count - 1)]
    }

    private func waitForForegroundReconnect(_ backoff: UInt64, codex: CodexService, generation: Int, selectedDevice: String?) async {
        guard generation == autoReconnectGeneration else { return }
        // The selection is committed. Keep retrying that device, but release the
        // switch UI so the user can retry immediately or open the pairing scanner.
        if let selectedDevice, switchingMacDeviceId == selectedDevice {
            switchingMacDeviceId = nil
        }
        let routeRevision = codex.networkRouteRevision
        await sleepForReconnectBackoff(backoff, continueWhile: {
            self.autoReconnectGeneration == generation && self.canContinueForegroundReconnect(codex, selectedDevice: selectedDevice)
                && codex.networkRouteRevision == routeRevision
        })
    }

    private func finishSuccessfulReconnect(_ codex: CodexService) {
        codex.connectionRecoveryState = .idle
        codex.lastErrorMessage = nil
        codex.shouldAutoReconnectOnForeground = false
        codex.clearPreviousTrustedMacDeviceId()
        macSwitchNotice = nil
    }
}

extension ContentViewModel {
    private enum ReconnectURLResolution {
        case use(String)
        case fallbackToSaved
        case networkUnavailable
        case retryLater
        case stop
    }

    private struct AutoRecoveryReconnectURLResolution {
        let url: String?
        let shouldKeepRetrying: Bool
    }

    func connect(codex: CodexService, serverURL: String) async throws {
        if let connectOverride {
            try await connectOverride(codex, serverURL)
            return
        }

        try await codex.connect(
            serverURL: serverURL,
            token: "",
            role: "iphone"
        )
    }

    // Re-resolves the reconnect target on every retry so bridge restarts cannot pin
    // launch/manual recovery loops to one stale saved session id.
    func connectWithAutoRecovery(
        codex: CodexService,
        performAutoRetry: Bool,
        continueWhile shouldContinue: (() -> Bool)? = nil,
        serverURLProvider: () async throws -> String?
    ) async throws {
        guard !isRunningAutoReconnect else {
            return
        }

        isRunningAutoReconnect = true
        autoReconnectGeneration &+= 1
        let generation = autoReconnectGeneration
        defer {
            if autoReconnectGeneration == generation { isRunningAutoReconnect = false }
        }

        let maxAttemptIndex = performAutoRetry ? autoReconnectBackoffNanoseconds.count : 0
        var lastError: Error?

        for attemptIndex in 0...maxAttemptIndex {
            guard autoReconnectGeneration == generation else { throw CancellationError() }
            if Task.isCancelled {
                codex.connectionRecoveryState = .idle
                throw CancellationError()
            }

            guard shouldContinue?() ?? true else {
                codex.connectionRecoveryState = .idle
                throw CancellationError()
            }

            let providedURL = try await serverURLProvider()
            guard autoReconnectGeneration == generation else { throw CancellationError() }
            guard let serverURL = providedURL else {
                codex.connectionRecoveryState = .idle
                return
            }

            guard shouldContinue?() ?? true else {
                codex.connectionRecoveryState = .idle
                throw CancellationError()
            }

            do {
                try await connect(codex: codex, serverURL: serverURL)
                guard autoReconnectGeneration == generation else { throw CancellationError() }
                finishSuccessfulReconnect(codex)
                return
            } catch {
                guard autoReconnectGeneration == generation else { throw CancellationError() }
                if isCancellationLikeError(error) {
                    codex.connectionRecoveryState = .idle
                    throw error
                }

                lastError = error
                if codex.secureConnectionState == .rePairRequired {
                    codex.connectionRecoveryState = .idle
                    codex.shouldAutoReconnectOnForeground = false
                    if codex.lastErrorMessage?.isEmpty ?? true {
                        codex.lastErrorMessage = codex.userFacingConnectFailureMessage(error)
                    }
                    throw error
                }

                let isRetryable = codex.isRecoverableTransientConnectionError(error)
                    || codex.isBenignBackgroundDisconnect(error)
                    || codex.isRetryableSavedSessionConnectError(error)

                guard performAutoRetry,
                      isRetryable,
                      attemptIndex < autoReconnectBackoffNanoseconds.count else {
                    codex.connectionRecoveryState = .idle
                    codex.shouldAutoReconnectOnForeground = false
                    codex.lastErrorMessage = codex.userFacingConnectFailureMessage(error)
                    throw error
                }

                codex.lastErrorMessage = nil
                codex.connectionRecoveryState = .retrying(
                    attempt: attemptIndex + 1,
                    message: codex.recoveryStatusMessage(for: error)
                )
                await sleepForReconnectBackoff(
                    autoReconnectBackoffNanoseconds[attemptIndex],
                    continueWhile: shouldContinue
                )
                guard autoReconnectGeneration == generation else { throw CancellationError() }
                if Task.isCancelled {
                    codex.connectionRecoveryState = .idle
                    throw CancellationError()
                }
            }
        }

        if let lastError {
            codex.connectionRecoveryState = .idle
            codex.shouldAutoReconnectOnForeground = false
            codex.lastErrorMessage = codex.userFacingConnectFailureMessage(lastError)
            throw lastError
        }
    }

    // Chooses the best reconnect path: resolve the live trusted-Mac session first, then fall back to the saved QR session.
    func preferredReconnectURL(codex: CodexService) async -> String? {
        await preferredReconnectURL(
            codex: codex,
            targetMacDeviceId: codex.normalizedCurrentTrustedMacDeviceId
        )
    }

    // Resolves a reconnect URL for an explicit Mac target, instead of implicitly following the current one.
    func preferredReconnectURL(
        codex: CodexService,
        targetMacDeviceId: String?
    ) async -> String? {
        switch await trustedReconnectResolution(
            codex: codex,
            targetMacDeviceId: targetMacDeviceId
        ) {
        case .use(let resolvedURL):
            return resolvedURL
        case .fallbackToSaved:
            return savedReconnectURL(codex: codex, targetMacDeviceId: targetMacDeviceId)
        case .retryLater, .networkUnavailable:
            return nil
        case .stop:
            return nil
        }
    }

    // Keeps launch/foreground recovery alive while the bridge is still re-registering after sleep.
    private func autoRecoveryReconnectURLResolution(codex: CodexService, selectedDevice: String? = nil) async -> AutoRecoveryReconnectURLResolution {
        let targetMacDeviceId = codex.normalizedCurrentTrustedMacDeviceId
        switch await trustedReconnectResolution(
            codex: codex,
            targetMacDeviceId: targetMacDeviceId,
            allowsDeviceFallback: selectedDevice == nil
        ) {
        case .use(let resolvedURL):
            return AutoRecoveryReconnectURLResolution(url: resolvedURL, shouldKeepRetrying: true)
        case .fallbackToSaved:
            if let savedURL = savedReconnectURL(codex: codex, targetMacDeviceId: targetMacDeviceId) {
                return AutoRecoveryReconnectURLResolution(url: savedURL, shouldKeepRetrying: true)
            }
            return AutoRecoveryReconnectURLResolution(
                url: nil,
                shouldKeepRetrying: codex.hasTrustedMacReconnectCandidate
            )
        case .retryLater, .networkUnavailable:
            return AutoRecoveryReconnectURLResolution(url: nil, shouldKeepRetrying: true)
        case .stop:
            return AutoRecoveryReconnectURLResolution(url: nil, shouldKeepRetrying: false)
        }
    }

    // Resolves a trusted-Mac session when possible and tells the caller whether to use, fall back, or stop.
    private func trustedReconnectResolution(codex: CodexService) async -> ReconnectURLResolution {
        await trustedReconnectResolution(
            codex: codex,
            targetMacDeviceId: codex.normalizedCurrentTrustedMacDeviceId
        )
    }

    private func trustedReconnectResolution(
        codex: CodexService,
        targetMacDeviceId: String?,
        allowsDeviceFallback: Bool = true
    ) async -> ReconnectURLResolution {
        let generation = autoReconnectGeneration
        let normalizedTargetMacDeviceId = normalizedMacDeviceId(targetMacDeviceId)
        guard let targetMacDeviceId = normalizedTargetMacDeviceId,
              let trustedMac = codex.trustedMacRecord(for: targetMacDeviceId),
              trustedMac.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            logMacSwitchState("resolve-skip-no-trusted-target", targetMacDeviceId: normalizedTargetMacDeviceId, codex: codex)
            return .fallbackToSaved
        }

        do {
            logMacSwitchState("resolve-start", targetMacDeviceId: targetMacDeviceId, codex: codex)
            guard let trustedReconnectURL = try await resolvedTrustedReconnectURL(
                codex: codex,
                targetMacDeviceId: targetMacDeviceId
            ) else {
                logMacSwitchState("resolve-empty", targetMacDeviceId: targetMacDeviceId, codex: codex)
                return .fallbackToSaved
            }
            logMacSwitchState("resolve-use-live-session", targetMacDeviceId: targetMacDeviceId, codex: codex)
            return .use(trustedReconnectURL)
        } catch let error as CodexTrustedSessionResolveError {
            guard generation == autoReconnectGeneration, !Task.isCancelled else { return .stop }
            logMacSwitchState(
                "resolve-error \(String(describing: error))",
                targetMacDeviceId: targetMacDeviceId,
                codex: codex
            )
            if allowsDeviceFallback, case .macOffline = error,
               let alternate = await resolvedAlternateTrustedReconnectURL(
                    codex: codex,
                    offlineTrustedMac: trustedMac
               ) {
                logMacSwitchState(
                    "resolve-use-alternate-live-record from=\(redactedMacSwitchIdentifier(targetMacDeviceId))",
                    targetMacDeviceId: alternate.macDeviceId,
                    codex: codex
                )
                return .use(alternate.url)
            }
            guard generation == autoReconnectGeneration, !Task.isCancelled else { return .stop }
            if allowsDeviceFallback, case .macOffline = error {
                let prunedCount = codex.pruneOfflineTrustedMacRecords(matching: trustedMac)
                logMacSwitchState(
                    "pruned-offline-selection count=\(prunedCount)",
                    targetMacDeviceId: targetMacDeviceId,
                    codex: codex
                )
                if prunedCount > 0 {
                    macSwitchNotice = String(localized: "Removed old saved entries for that device. Scan its QR code once if it is still missing.")
                }
            }
            return trustedReconnectResolution(
                for: error,
                codex: codex,
                targetMacDeviceId: targetMacDeviceId
            )
        } catch is CancellationError {
            logMacSwitchState("resolve-cancelled", targetMacDeviceId: targetMacDeviceId, codex: codex)
            return .stop
        } catch {
            guard generation == autoReconnectGeneration, !Task.isCancelled else { return .stop }
            if savedReconnectURL(codex: codex, targetMacDeviceId: targetMacDeviceId) == nil {
                codex.lastErrorMessage = codex.userFacingTurnErrorMessageForFooter(from: error)
            }
            let message = codex.userFacingTurnErrorMessageForFooter(from: error) ?? String(describing: error)
            logMacSwitchState(
                "resolve-unexpected-error \(message)",
                targetMacDeviceId: targetMacDeviceId,
                codex: codex
            )
            return .fallbackToSaved
        }
    }

    // Builds the live reconnect URL after the trusted-session lookup succeeds.
    private func resolvedTrustedReconnectURL(
        codex: CodexService,
        targetMacDeviceId: String
    ) async throws -> String? {
        let generation = autoReconnectGeneration
        let resolved = try await codex.resolveTrustedMacSession(deviceId: targetMacDeviceId, updateConnection: false)
        try Task.checkCancellation()
        guard generation == autoReconnectGeneration else { throw CancellationError() }
        guard let trustedMac = codex.trustedMacRecord(for: targetMacDeviceId),
              let relayURL = trustedMac.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relayURL.isEmpty else {
            return nil
        }
        try validateResolvedTrustedReconnectTarget(resolved, trustedMac: trustedMac)
        codex.applyResolvedTrustedSession(resolved, relayURL: relayURL)
        return "\(relayURL)/\(resolved.sessionId)"
    }

    // Recovers from stale duplicate records by trying only records with the same stable Mac key.
    private func resolvedAlternateTrustedReconnectURL(
        codex: CodexService,
        offlineTrustedMac: CodexTrustedMacRecord
    ) async -> (url: String, macDeviceId: String)? {
        let candidates = alternateTrustedMacCandidates(
            for: offlineTrustedMac,
            codex: codex
        )
        let generation = autoReconnectGeneration
        for candidate in candidates {
            guard generation == autoReconnectGeneration, !Task.isCancelled else { return nil }
            do {
                guard let url = try await resolvedTrustedReconnectURL(
                    codex: codex,
                    targetMacDeviceId: candidate.macDeviceId
                ) else {
                    continue
                }
                guard generation == autoReconnectGeneration, !Task.isCancelled else { return nil }
                codex.setCurrentTrustedMacDeviceId(candidate.macDeviceId)
                return (url, candidate.macDeviceId)
            } catch {
                logMacSwitchState(
                    "resolve-alternate-failed \(String(describing: error))",
                    targetMacDeviceId: candidate.macDeviceId,
                    codex: codex
                )
                continue
            }
        }
        return nil
    }

    private func alternateTrustedMacCandidates(
        for trustedMac: CodexTrustedMacRecord,
        codex: CodexService
    ) -> [CodexTrustedMacRecord] {
        let trustedPublicKey = trustedMac.macIdentityPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trustedPublicKey.isEmpty else {
            return []
        }

        return codex.trustedMacRegistry.records.values
            .filter { candidate in
                let candidatePublicKey = candidate.macIdentityPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
                return candidate.macDeviceId != trustedMac.macDeviceId
                    && candidatePublicKey == trustedPublicKey
                    && candidate.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            .sorted { lhs, rhs in
                trustedMacActivityDate(lhs) > trustedMacActivityDate(rhs)
            }
    }

    private func trustedMacActivityDate(_ trustedMac: CodexTrustedMacRecord) -> Date {
        trustedMac.lastResolvedAt ?? trustedMac.lastUsedAt ?? trustedMac.lastPairedAt
    }

    // Test overrides and relay responses must not silently retarget a manual Mac switch.
    private func validateResolvedTrustedReconnectTarget(
        _ resolved: CodexTrustedSessionResolveResponse,
        trustedMac: CodexTrustedMacRecord
    ) throws {
        guard resolved.macDeviceId == trustedMac.macDeviceId else {
            throw CodexTrustedSessionResolveError.invalidResponse(
                "The trusted device relay returned a session for a different device."
            )
        }

        let resolvedPublicKey = resolved.macIdentityPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trustedPublicKey = trustedMac.macIdentityPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedPublicKey.isEmpty, resolvedPublicKey == trustedPublicKey else {
            throw CodexTrustedSessionResolveError.invalidResponse(
                "The trusted device relay returned a different device identity key."
            )
        }
    }

    // Applies trusted-resolve error policy without mixing it into the happy path URL assembly.
    private func trustedReconnectResolution(
        for error: CodexTrustedSessionResolveError,
        codex: CodexService,
        targetMacDeviceId: String?
    ) -> ReconnectURLResolution {
        let hasSavedReconnectURL = savedReconnectURL(codex: codex, targetMacDeviceId: targetMacDeviceId) != nil
        switch error {
        case .unsupportedRelay:
            if !hasSavedReconnectURL {
                codex.secureConnectionState = .liveSessionUnresolved
                codex.connectionRecoveryState = .idle
                codex.shouldAutoReconnectOnForeground = false
                codex.lastErrorMessage = String(localized: "Trusted reconnect is unavailable from this relay endpoint. Update or check the relay/proxy, then reconnect. Scan a new QR code only if this device was reset.")
                return .stop
            }
            return .fallbackToSaved
        case .macOffline(let message):
            if hasSavedReconnectURL {
                codex.lastErrorMessage = nil
                return .fallbackToSaved
            }
            if isConnectedToDifferentCurrentDevice(codex: codex, targetMacDeviceId: targetMacDeviceId) {
                macSwitchNotice = String(localized: "That device is not reachable yet. Make sure its bridge is connected, or rescan its QR code.")
                return .retryLater
            }
            codex.lastErrorMessage = message
            return .retryLater
        case .rePairRequired(let message):
            if hasSavedReconnectURL {
                // Trusted-session lookup is only a shortcut; the target-matched saved socket handshake is the authority.
                codex.restoreTrustedPairPresentationState()
                codex.lastErrorMessage = nil
                return .fallbackToSaved
            }
            codex.secureConnectionState = .rePairRequired
            codex.connectionRecoveryState = .idle
            codex.shouldAutoReconnectOnForeground = false
            codex.lastErrorMessage = message
            return .stop
        case .noTrustedMac:
            return .fallbackToSaved
        case .invalidResponse(let message), .network(let message):
            if !hasSavedReconnectURL {
                codex.secureConnectionState = .liveSessionUnresolved
                codex.lastErrorMessage = message
                if case .network = error { return .networkUnavailable }
            }
            return .fallbackToSaved
        }
    }

    // A short-lived relay lookup failure should not end a manual reconnect.
    private func resolveReconnectURLRetryingNetworkFailure(
        codex: CodexService,
        deviceID: String?,
        continueWhile: @escaping () -> Bool
    ) async throws -> String? {
        for attempt in 0...autoReconnectBackoffNanoseconds.count {
            try Task.checkCancellation()
            guard continueWhile() else { throw CancellationError() }
            let resolution = await trustedReconnectResolution(codex: codex, targetMacDeviceId: deviceID)
            try Task.checkCancellation()
            guard continueWhile() else { throw CancellationError() }
            switch resolution {
            case .use(let url): return url
            case .fallbackToSaved: return savedReconnectURL(codex: codex, targetMacDeviceId: deviceID)
            case .retryLater, .stop: return nil
            case .networkUnavailable:
                guard attempt < autoReconnectBackoffNanoseconds.count else { return nil }
                await sleepForReconnectBackoff(autoReconnectBackoffNanoseconds[attempt], continueWhile: continueWhile)
            }
        }
        return nil
    }

    // Reuses the last QR-resolved session when trusted lookup is unavailable or not yet supported end-to-end.
    private func savedReconnectURL(codex: CodexService, targetMacDeviceId: String?) -> String? {
        guard let sessionId = codex.normalizedRelaySessionId,
              let relayURL = codex.normalizedRelayURL else {
            return nil
        }

        if let normalizedTargetMacDeviceId = normalizedMacDeviceId(targetMacDeviceId),
           codex.normalizedRelayMacDeviceId != normalizedTargetMacDeviceId {
            return nil
        }
        return "\(relayURL)/\(sessionId)"
    }

    private func isConnectedToDifferentCurrentDevice(codex: CodexService, targetMacDeviceId: String?) -> Bool {
        guard codex.isConnected,
              let currentDeviceId = codex.normalizedCurrentTrustedMacDeviceId,
              let targetDeviceId = normalizedMacDeviceId(targetMacDeviceId) else {
            return false
        }
        return currentDeviceId != targetDeviceId
    }

    func switchToTrustedMac(deviceId: String, codex: CodexService) async throws {
        try Task.checkCancellation()
        let target = try normalizedRequiredMacDeviceId(deviceId)
        guard let device = codex.trustedMacRecord(for: target) else { throw CodexTrustedSessionResolveError.noTrustedMac }
        requestMacSwitchCancellation(codex: codex)
        guard !codex.hasReadySession(for: target) else { return }

        let previousDevice = codex.normalizedCurrentTrustedMacDeviceId
        if previousDevice != target, !codex.isConnected, !codex.isConnecting {
            codex.saveLocalState(for: previousDevice)
        }
        cancelReconnectWork(codex: codex)
        codex.selectSavedRelayPairing(for: device)
        if previousDevice != target {
            prepareMacSwitchState(for: target, codex: codex, loadCachedMessages: true)
        }
        try await reconnectSelectedDevice(target, codex: codex)
    }

    private func reconnectSelectedDevice(_ target: String, codex: CodexService) async throws {
        try Task.checkCancellation()
        guard codex.normalizedCurrentTrustedMacDeviceId == target else { throw CancellationError() }
        let id = beginDeviceSwitch(to: target)
        defer { finishDeviceSwitch(id) }
        codex.connectionRecoveryState = .retrying(attempt: 0, message: "Reconnecting...")
        await reconnectAsOnLaunch(codex: codex, selectedDevice: target)
        try Task.checkCancellation()
        guard deviceSwitchID == id else { throw CancellationError() }
        guard codex.hasReadySession(for: target) else {
            let error = CodexServiceError.invalidInput(codex.lastErrorMessage ?? CodexServiceError.disconnected.localizedDescription)
            if !codex.shouldAutoReconnectOnForeground { macSwitchNotice = error.localizedDescription }
            throw error
        }
    }

    private func beginDeviceSwitch(to target: String) -> UUID {
        let id = UUID()
        deviceSwitchID = id
        switchingMacDeviceId = target
        macSwitchNotice = nil
        return id
    }

    private func finishDeviceSwitch(_ id: UUID) {
        guard deviceSwitchID == id else { return }
        deviceSwitchID = nil
        switchingMacDeviceId = nil
        restoreInterruptedQRPairing = nil
    }

    private func connectionDeadline(_ base: Duration, url: String, codex: CodexService) -> Duration {
        guard let endpoint = URL(string: url), codex.canRetryDirectWebSocket(for: endpoint) else { return base }
        // Allow the direct route its socket-opening interval when the system route times out.
        return base + .seconds(12)
    }

    private func withDeviceSwitchDeadline<Value: Sendable>(
        _ timeout: Duration,
        timeoutError: any Error = CodexSecureTransportError.timedOut(String(localized: "The device did not respond. You can choose another device.")),
        operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw timeoutError
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    func switchToScannedMac(pairingPayload: CodexPairingQRPayload, codex: CodexService) async throws {
        try Task.checkCancellation()
        requestMacSwitchCancellation(codex: codex)
        let id = beginDeviceSwitch(to: pairingPayload.macDeviceId)
        defer { finishDeviceSwitch(id) }

        let previousDevice = codex.normalizedCurrentTrustedMacDeviceId
        let previousMarker = codex.normalizedPreviousTrustedMacDeviceId
        let previousErrorMessage = codex.lastErrorMessage
        let previousRelaySessionSnapshot = captureRelaySessionSnapshot(from: codex)
        let shouldRestoreConnection = codex.isSessionReady || codex.shouldAutoReconnectOnForeground
        codex.lastErrorMessage = nil

        codex.saveLocalState(for: previousDevice)
        beginMacSwitchContext(pairingPayload.macDeviceId, codex: codex)
        cancelReconnectWork(codex: codex)
        restoreInterruptedQRPairing = { [self] in
            codex.setCurrentTrustedMacDeviceId(previousDevice)
            restoreRelaySessionSnapshot(previousRelaySessionSnapshot, to: codex)
            if let previousMarker { codex.setPreviousTrustedMacDeviceId(previousMarker) }
            else { codex.clearPreviousTrustedMacDeviceId() }
            codex.macScopedContextOverrideDeviceId = previousDevice
            prepareMacSwitchState(for: previousDevice, codex: codex, loadCachedMessages: true)
            endMacSwitchContext(codex: codex)
            codex.restoreTrustedPairPresentationState()
            codex.shouldAutoReconnectOnForeground = shouldRestoreConnection && codex.hasReconnectCandidate
            codex.lastErrorMessage = previousErrorMessage
        }

        do {
            try Task.checkCancellation()
            codex.rememberRelayPairing(pairingPayload)
            prepareMacSwitchState(for: pairingPayload.macDeviceId, codex: codex, loadCachedMessages: false)
            try await withDeviceSwitchDeadline(connectionDeadline(.seconds(20), url: pairingPayload.relay, codex: codex)) {
                try await self.connectWithAutoRecovery(
                    codex: codex, performAutoRetry: true,
                    continueWhile: { self.deviceSwitchID == id },
                    serverURLProvider: { "\(pairingPayload.relay)/\(pairingPayload.sessionId)" }
                )
            }
            try Task.checkCancellation()
            guard deviceSwitchID == id, codex.hasReadySession(for: pairingPayload.macDeviceId) else {
                throw CodexServiceError.disconnected
            }
            endMacSwitchContext(codex: codex, persistThreadSnapshot: true)
        } catch {
            guard deviceSwitchID == id else { throw CancellationError() }
            let cancelled = Task.isCancelled || isCancellationLikeError(error)
            let message = codex.lastErrorMessage ?? codex.userFacingConnectFailureMessage(error)
            codex.disconnectImmediately()
            restoreInterruptedQRPairing?()
            if cancelled { throw CancellationError() }
            codex.lastErrorMessage = message
            macSwitchNotice = message
            throw error
        }
    }

    func forgetDeviceAndConnectFallback(_ deviceId: String, codex: CodexService) async throws {
        try Task.checkCancellation()
        guard codex.normalizedCurrentTrustedMacDeviceId == deviceId else {
            codex.forgetTrustedMac(deviceId: deviceId)
            return
        }
        requestMacSwitchCancellation(codex: codex)
        cancelReconnectWork(codex: codex)
        codex.forgetTrustedMac(deviceId: deviceId)
        if let fallback = codex.normalizedCurrentTrustedMacDeviceId {
            try await reconnectSelectedDevice(fallback, codex: codex)
        }
    }

    func requestMacSwitchCancellation(codex: CodexService) {
        guard let id = deviceSwitchID else { return }
        cancelReconnectWork(codex: codex)
        restoreInterruptedQRPairing?()
        finishDeviceSwitch(id)
    }

    // Centralizes reconnect sleeps so manual retry can interrupt stale foreground backoff quickly.
    private func sleepForReconnectBackoff(
        _ nanoseconds: UInt64,
        continueWhile shouldContinue: (() -> Bool)? = nil
    ) async {
        if let reconnectSleepOverride {
            await reconnectSleepOverride(nanoseconds)
            return
        }

        guard let shouldContinue else {
            try? await Task.sleep(nanoseconds: nanoseconds)
            return
        }

        var remaining = nanoseconds
        let chunkSize = max(1 as UInt64, reconnectSleepChunkNanosecondsOverride ?? reconnectSleepChunkNanoseconds)
        while remaining > 0 {
            guard shouldContinue() else {
                return
            }

            let nextChunk = min(remaining, chunkSize)
            try? await Task.sleep(nanoseconds: nextChunk)
            remaining -= nextChunk
        }
    }

    // Treats cancelled resolve/connect work as intentional handoff, not as a user-visible failure.
    private func isCancellationLikeError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }

        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private var shouldContinueManualReconnect: Bool {
        !shouldCancelManualReconnect
    }

    private func normalizedMacDeviceId(_ deviceId: String?) -> String? {
        guard let trimmed = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func normalizedRequiredMacDeviceId(_ deviceId: String?) throws -> String {
        guard let normalizedMacDeviceId = normalizedMacDeviceId(deviceId) else {
            throw CodexServiceError.invalidInput("A valid device id is required.")
        }
        return normalizedMacDeviceId
    }

    private func beginMacSwitchContext(_ macDeviceId: String?, codex: CodexService) {
        codex.suspendAutomaticMacScopedPersistence = true
        codex.macScopedContextOverrideDeviceId = normalizedMacDeviceId(macDeviceId)
    }

    private func prepareMacSwitchState(
        for macDeviceId: String?,
        codex: CodexService,
        loadCachedMessages: Bool
    ) {
        codex.clearInMemoryMacScopedState()
        // Thread snapshot presentation depends on per-Mac rename/pin/archive
        // defaults, so load those before restoring cached sidebar metadata.
        codex.loadMacScopedDefaultsState(for: macDeviceId)
        if loadCachedMessages {
            codex.loadLocalState(for: macDeviceId)
        } else {
            codex.loadThreadListSnapshot(for: macDeviceId)
            codex.loadMacScopedAIChangeSets(for: macDeviceId)
        }
    }

    private func endMacSwitchContext(
        codex: CodexService,
        persistThreadSnapshot: Bool = false
    ) {
        codex.suspendAutomaticMacScopedPersistence = false
        if persistThreadSnapshot {
            // Connection setup mutates the server-backed thread list while
            // automatic writes are suspended. Flush that verified state before
            // releasing the target-Mac override so the next launch is warm.
            codex.persistCurrentMacThreadListSnapshot()
        }
        codex.macScopedContextOverrideDeviceId = nil
    }

    // Emits redacted switch traces so manual Mac switching can be debugged from device logs.
    private func logMacSwitchState(_ event: String, targetMacDeviceId: String?, codex: CodexService) {
        #if DEBUG
        guard event.contains("error") || AppEnvironment.verboseDiagnosticsEnabled else { return }
        let target = redactedMacSwitchIdentifier(targetMacDeviceId)
        let current = redactedMacSwitchIdentifier(codex.normalizedCurrentTrustedMacDeviceId)
        let previous = redactedMacSwitchIdentifier(codex.normalizedPreviousTrustedMacDeviceId)
        let relayMac = redactedMacSwitchIdentifier(codex.normalizedRelayMacDeviceId)
        let relaySession = redactedMacSwitchIdentifier(codex.normalizedRelaySessionId)
        print(
            "[CodexSwitch] \(event) target=\(target) current=\(current) previous=\(previous) "
            + "relayMac=\(relayMac) relaySession=\(relaySession) connected=\(codex.isConnected) "
            + "state=\(codex.secureConnectionState.statusLabel)"
        )
        #endif
    }

    private func redactedMacSwitchIdentifier(_ value: String?) -> String {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return "none"
        }
        return SHA256.hash(data: Data(normalized.utf8))
            .compactMap { String(format: "%02x", $0) }
            .joined()
            .prefix(8)
            .description
    }

    private func captureRelaySessionSnapshot(from codex: CodexService) -> RelaySessionSnapshot {
        RelaySessionSnapshot(
            relaySessionId: codex.relaySessionId,
            relayUrl: codex.relayUrl,
            relayMacDeviceId: codex.relayMacDeviceId,
            relayMacIdentityPublicKey: codex.relayMacIdentityPublicKey,
            relayProtocolVersion: codex.relayProtocolVersion,
            lastAppliedBridgeOutboundSeq: codex.lastAppliedBridgeOutboundSeq,
            lastAppliedBridgeReplayEpoch: codex.lastAppliedBridgeReplayEpoch,
            shouldForceQRBootstrapOnNextHandshake: codex.shouldForceQRBootstrapOnNextHandshake,
            trustedReconnectFailureCount: codex.trustedReconnectFailureCount,
            secureConnectionState: codex.secureConnectionState,
            secureMacFingerprint: codex.secureMacFingerprint
        )
    }

    private func restoreRelaySessionSnapshot(_ snapshot: RelaySessionSnapshot, to codex: CodexService) {
        codex.relaySessionId = snapshot.relaySessionId
        codex.relayUrl = snapshot.relayUrl
        codex.relayMacDeviceId = snapshot.relayMacDeviceId
        codex.relayMacIdentityPublicKey = snapshot.relayMacIdentityPublicKey
        codex.relayProtocolVersion = snapshot.relayProtocolVersion
        codex.lastAppliedBridgeOutboundSeq = snapshot.lastAppliedBridgeOutboundSeq
        codex.lastAppliedBridgeReplayEpoch = snapshot.lastAppliedBridgeReplayEpoch
        codex.shouldForceQRBootstrapOnNextHandshake = snapshot.shouldForceQRBootstrapOnNextHandshake
        codex.trustedReconnectFailureCount = snapshot.trustedReconnectFailureCount
        codex.secureConnectionState = snapshot.secureConnectionState
        codex.secureMacFingerprint = snapshot.secureMacFingerprint

        if let relaySessionId = snapshot.relaySessionId {
            SecureStore.writeString(relaySessionId, for: CodexSecureKeys.relaySessionId)
        } else {
            SecureStore.deleteValue(for: CodexSecureKeys.relaySessionId)
        }
        if let relayUrl = snapshot.relayUrl {
            SecureStore.writeString(relayUrl, for: CodexSecureKeys.relayUrl)
        } else {
            SecureStore.deleteValue(for: CodexSecureKeys.relayUrl)
        }
        if let relayMacDeviceId = snapshot.relayMacDeviceId {
            SecureStore.writeString(relayMacDeviceId, for: CodexSecureKeys.relayMacDeviceId)
        } else {
            SecureStore.deleteValue(for: CodexSecureKeys.relayMacDeviceId)
        }
        if let relayMacIdentityPublicKey = snapshot.relayMacIdentityPublicKey {
            SecureStore.writeString(relayMacIdentityPublicKey, for: CodexSecureKeys.relayMacIdentityPublicKey)
        } else {
            SecureStore.deleteValue(for: CodexSecureKeys.relayMacIdentityPublicKey)
        }
        SecureStore.writeString(String(snapshot.relayProtocolVersion), for: CodexSecureKeys.relayProtocolVersion)
        SecureStore.writeString(
            String(snapshot.lastAppliedBridgeOutboundSeq),
            for: CodexSecureKeys.relayLastAppliedBridgeOutboundSeq
        )
        if let replayEpoch = snapshot.lastAppliedBridgeReplayEpoch {
            SecureStore.writeString(replayEpoch, for: CodexSecureKeys.relayBridgeReplayEpoch)
        } else {
            SecureStore.deleteValue(for: CodexSecureKeys.relayBridgeReplayEpoch)
        }
    }
}
