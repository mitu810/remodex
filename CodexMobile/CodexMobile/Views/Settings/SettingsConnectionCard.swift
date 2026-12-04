// FILE: SettingsConnectionCard.swift
// Purpose: Presents paired-computer connection state and connection actions.
// Layer: Settings UI component
// Exports: SettingsConnectionCard
// Depends on: SwiftUI, CodexService connection state, SettingsSupportCards

import SwiftUI
import UIKit

struct SettingsConnectionCard: View {
    @Environment(CodexService.self) private var codex
    @State private var isShowingDisconnectConfirmation = false
    @State private var didCopyDiagnostics = false
    let onForgetDevice: ((String) -> Void)?
    let onEditComputerName: () -> Void

    var body: some View {
        SettingsCard(
            title: String(localized: "Device"),
            footer: keepAwakeFooter
        ) {
            if let trustedPairPresentation = codex.trustedPairPresentation {
                SettingsTrustedComputerCard(
                    presentation: trustedPairPresentation,
                    connectionStatusLabel: codex.connectionPhaseDisplayLabel,
                    isConnected: codex.connectionPhase == .connected,
                    onEditName: onEditComputerName
                )
                .id(SettingsSearchAnchor.deviceName)
            } else {
                SettingsInlineMessage(text: String(localized: "No paired device yet. Scan the QR code from your computer to connect."))
            }

            if connectionPhaseShowsProgress {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(connectionProgressLabel)
                        .font(AppFont.subheadline())
                        .foregroundStyle(.secondary)
                }
            }

            if !codex.isSessionReady, case .retrying(_, let message) = codex.connectionRecoveryState,
               !message.isEmpty {
                SettingsInlineMessage(text: message)
            }

            if let error = codex.lastErrorMessage, !error.isEmpty {
                SettingsInlineMessage(text: error, tint: .red)
            }

            if codex.supportsKeepAwakeWhileBridgeRuns {
                Toggle("Keep device reachable", isOn: keepMacAwakeWhileBridgeRunsBinding)
                    .tint(settingsToggleTintColor)
                    .id(SettingsSearchAnchor.keepAwake)
            }

            if codex.isSessionReady {
                SettingsButton(String(localized: "Disconnect"), role: .destructive) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    isShowingDisconnectConfirmation = true
                }
            } else if codex.hasTrustedMacReconnectCandidate, let onForgetDevice {
                SettingsButton(String(localized: "Forget Pair"), role: .destructive) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    guard let deviceId = codex.normalizedCurrentTrustedMacDeviceId else { return }
                    onForgetDevice(deviceId)
                }
            }

            if !codex.isSessionReady || codex.lastErrorMessage != nil {
                SettingsButton(
                    didCopyDiagnostics
                        ? String(localized: "Copied Connection Logs")
                        : String(localized: "Copy Connection Logs")
                ) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    UIPasteboard.general.string = CodexDiagnosticsLog.formattedDump(
                        connectionPhase: codex.connectionPhaseDisplayLabel,
                        lastError: codex.lastErrorMessage,
                        relayURL: codex.normalizedRelayURL
                    )
                    didCopyDiagnostics = true
                }
            }
        }
        .confirmationDialog("Disconnect from this \(codex.hostComputerLabel)?", isPresented: $isShowingDisconnectConfirmation) {
            Button("Disconnect", role: .destructive) {
                disconnectRelay()
            }
        } message: {
            Text("Your pairing stays saved so you can reconnect later.")
        }
    }

    private var keepAwakeFooter: String? {
        guard codex.supportsKeepAwakeWhileBridgeRuns else { return nil }

        if codex.keepMacAwakeWhileBridgeRuns {
            return String(localized: "Keeps your \(codex.hostComputerLabel) reachable while the bridge is running. Best while charging.")
        }

        if !codex.isConnected {
            return String(localized: "Preference is saved on this iPhone and syncs when the bridge reconnects.")
        }

        return nil
    }

    private var keepMacAwakeWhileBridgeRunsBinding: Binding<Bool> {
        Binding(
            get: { codex.keepMacAwakeWhileBridgeRuns },
            set: { nextValue in
                codex.setKeepMacAwakeWhileBridgeRunsPreference(nextValue)
                Task { @MainActor in
                    await codex.syncBridgeKeepMacAwakePreferenceIfNeeded(showFailureInUI: true)
                }
            }
        )
    }

    private var connectionPhaseShowsProgress: Bool {
        switch codex.connectionPhase {
        case .connecting, .loadingChats, .syncing:
            return true
        case .offline, .connected:
            return false
        }
    }

    private var connectionProgressLabel: String {
        switch codex.connectionPhase {
        case .connecting:
            return String(localized: "Connecting to relay…")
        case .loadingChats:
            return String(localized: "Loading chats…")
        case .syncing:
            return String(localized: "Syncing workspace…")
        case .offline, .connected:
            return ""
        }
    }

    private func disconnectRelay() {
        Task { @MainActor in
            await codex.disconnect()
            codex.clearSavedRelaySession()
        }
    }
}
