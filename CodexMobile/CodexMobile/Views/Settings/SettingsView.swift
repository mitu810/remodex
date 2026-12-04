// FILE: SettingsView.swift
// Purpose: Settings category screens and their presentation state.
// Layer: View
// Exports: SettingsCategoryPage

import SwiftUI
import StoreKit
import UIKit

private struct SettingsComputerNamePresentation: Identifiable, Equatable {
    let deviceId: String?
    let currentName: String
    let systemName: String

    var id: String { deviceId ?? currentName }
}

private enum SettingsSheet: Identifiable, Equatable {
    case connections
    case computerName(SettingsComputerNamePresentation)
    case commandReference
    case macLoginInfo
    case paywall

    var id: String {
        switch self {
        case .connections:
            return "connections"
        case .computerName(let presentation):
            return "computerName-\(presentation.id)"
        case .commandReference:
            return "commandReference"
        case .macLoginInfo:
            return "macLoginInfo"
        case .paywall:
            return "paywall"
        }
    }
}

// One active presentation at a time so sheets and offer-code redemption
// never compete while Settings is already inside a full-screen cover.
private enum SettingsActivePresentation: Equatable {
    case none
    case sheet(SettingsSheet)
    case offerCodeRedemption
}

struct SettingsCategoryPage: View {
    let category: SettingsCategory
    let focus: SettingsSearchAnchor?
    let connectCredentialDevice: ((String) async throws -> Void)?
    let deviceManagement: SettingsDeviceManagement?
    @Binding var checkedLatestBridgeVersion: String?
    @Environment(CodexService.self) private var codex
    @Environment(SubscriptionService.self) private var subscriptions
    @AppStorage("codex.appFontStyle") private var appFontStyleRawValue = AppFont.defaultStoredStyleRawValue
    @Environment(\.scenePhase) private var scenePhase
    @State private var followUpSettings = FollowUpBehaviorSettings()
    private var followUpDeviceID: String? {
        guard category == .conversation, scenePhase == .active, codex.isSessionReady else { return nil }
        return codex.secureSession?.macDeviceId
    }
    @State private var activePresentation: SettingsActivePresentation = .none
    @State private var isShowingAboutRemodex = false
    @State private var pendingPairingAction: SettingsPairingAction?

    var body: some View {
        ScrollViewReader { scroll in
            List {
                categoryContent
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(10)
            .task(id: followUpDeviceID) {
                await followUpSettings.observe(deviceID: followUpDeviceID, codex: codex)
            }
            .task(id: focus) {
                guard let focus else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scroll.scrollTo(focus, anchor: .top)
            }
        }
        .font(AppFont.body())
        .tint(.primary)
        .navigationTitle(category.title)
        .navigationDestination(isPresented: $isShowingAboutRemodex) {
            AboutRemodexView()
        }
        .sheet(item: activeSheetBinding, onDismiss: openPendingPairing) { sheet in
            settingsSheetContent(for: sheet)
        }
        .offerCodeRedemption(isPresented: isPresentingOfferCodeRedemption) { result in
            handleOfferCodeRedemptionCompletion(result)
        }
    }

    @ViewBuilder
    private var categoryContent: some View {
        switch category {
        case .appearance:
            SettingsAppearanceCard(appFontStyle: appFontStyleBinding)
        case .notifications:
            SettingsNotificationsCard()
            SettingsGPTAccountCard {
                presentSettingsSheet(.macLoginInfo)
            }
        case .devices:
            if deviceManagement != nil {
                Section {
                    Button {
                        presentSettingsSheet(.connections)
                    } label: {
                        SettingsLinkRow(title: String(localized: "Connections")) {
                            RemodexIcon.image(systemName: "desktopcomputer")
                        }
                    }
                    .id(SettingsSearchAnchor.connections)
                }
            }
            SettingsConnectionCard(onForgetDevice: deviceManagement?.forgetDevice) {
                presentComputerNameSheet()
            }
            SettingsBridgeVersionCard(checkedLatestBridgeVersion: $checkedLatestBridgeVersion) {
                presentSettingsSheet(.commandReference)
            }
        case .accounts:
            Section {
                NavigationLink {
                    SettingsCodexCredentialsView(connectDevice: connectCredentialDevice)
                } label: {
                    SettingsLinkRow(
                        title: String(localized: "Codex Accounts"),
                        subtitle: MyDevicesPresentation.currentCredentialLabel(from: codex),
                        showsDisclosure: false
                    ) {
                        RemodexIcon.image(systemName: "person.crop.circle")
                    }
                }
            }
            .task(id: codex.isSessionReady ? codex.secureSession?.macDeviceId : nil) {
                if codex.isSessionReady { await codex.refreshGPTAccountState() }
            }
            SettingsUsageCard()
            if subscriptions.isBillingEnabled {
                SettingsSubscriptionCard(
                    onShowPaywall: { presentSettingsSheet(.paywall) },
                    onRedeemCode: presentOfferCodeRedemption
                )
            }
        case .conversation:
            SettingsRuntimeDefaultsCard()
            SettingsFollowUpBehaviorCard(settings: followUpSettings)
                .id(SettingsSearchAnchor.followUpBehavior)
            SettingsHistoryCard()
            SettingsArchivedChatsCard()
        case .about:
            SettingsAboutCard {
                isShowingAboutRemodex = true
            }
        }
    }

    private var activeSheetBinding: Binding<SettingsSheet?> {
        Binding(
            get: {
                if case .sheet(let sheet) = activePresentation {
                    return sheet
                }
                return nil
            },
            set: { newSheet in
                if let newSheet {
                    activePresentation = .sheet(newSheet)
                } else if case .sheet = activePresentation {
                    activePresentation = .none
                }
            }
        )
    }

    private var isPresentingOfferCodeRedemption: Binding<Bool> {
        Binding(
            get: {
                if case .offerCodeRedemption = activePresentation {
                    return true
                }
                return false
            },
            set: { isPresented in
                if isPresented {
                    activePresentation = .offerCodeRedemption
                } else if case .offerCodeRedemption = activePresentation {
                    activePresentation = .none
                }
            }
        )
    }

    @ViewBuilder
    private func settingsSheetContent(for sheet: SettingsSheet) -> some View {
        switch sheet {
        case .connections:
            if let deviceManagement {
                deviceManagement.makeSheet { pendingPairingAction = $0 }
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        case .computerName(let presentation):
            SettingsComputerNameSheet(
                nickname: sidebarComputerNicknameBinding(for: presentation.deviceId),
                currentName: presentation.currentName,
                systemName: presentation.systemName
            )
        case .commandReference:
            SettingsCommandReferenceSheet()
        case .macLoginInfo:
            GPTVoiceSetupSheet()
        case .paywall:
            RevenueCatPaywallView()
        }
    }

    private func openPendingPairing() {
        guard let action = pendingPairingAction else { return }
        pendingPairingAction = nil
        deviceManagement?.openPairing(action)
    }

    private func handleOfferCodeRedemptionCompletion(_ result: Result<Void, Error>) {
        Task {
            if case .failure = result {
                await subscriptions.refreshCustomerInfoSilently()
            } else {
                await subscriptions.syncPurchasesAfterOfferCodeRedemption()
            }
        }
    }

    private func presentSettingsSheet(_ sheet: SettingsSheet) {
        activePresentation = .sheet(sheet)
    }

    private func presentOfferCodeRedemption() {
        switch activePresentation {
        case .none:
            activePresentation = .offerCodeRedemption
        case .sheet:
            activePresentation = .none
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard activePresentation == .none else { return }
                activePresentation = .offerCodeRedemption
            }
        case .offerCodeRedemption:
            break
        }
    }

    private var appFontStyleBinding: Binding<AppFont.Style> {
        Binding(
            get: { AppFont.Style(rawValue: appFontStyleRawValue) ?? AppFont.defaultStyle },
            set: { appFontStyleRawValue = $0.rawValue }
        )
    }

    // Captures the visible device details before presenting so reconnect updates cannot dismiss the editor.
    private func presentComputerNameSheet() {
        guard let trustedPairPresentation = codex.trustedPairPresentation else {
            return
        }

        presentSettingsSheet(
            .computerName(
                SettingsComputerNamePresentation(
                    deviceId: trustedPairPresentation.deviceId,
                    currentName: trustedPairPresentation.name,
                    systemName: trustedPairPresentation.systemName ?? trustedPairPresentation.name
                )
            )
        )
    }

    // Writes nicknames against the tapped trusted computer so switching pairs does not reuse the wrong alias.
    private func sidebarComputerNicknameBinding(for deviceId: String?) -> Binding<String> {
        Binding(
            get: { SidebarComputerNicknameStore.nickname(for: deviceId) },
            set: { SidebarComputerNicknameStore.setNickname($0, for: deviceId) }
        )
    }
}

private struct SettingsHistoryCard: View {
    @AppStorage(ThreadHistoryPageSize.storageKey) private var pageSize = ThreadHistoryPageSize.defaultValue

    var body: some View {
        SettingsCard(
            title: String(localized: "Chat History"),
            footer: String(localized: "Pull down at the top of a chat to load earlier messages. Each load reveals cached messages first, or requests older turns from your paired device.")
        ) {
            Picker("Load Size", selection: $pageSize) {
                ForEach(ThreadHistoryPageSize.allCases, id: \.self) { size in
                    Text("\(size.messageCount) messages / \(size.turnCount) turns")
                        .tag(size)
                }
            }
            .pickerStyle(.menu)
            .id(SettingsSearchAnchor.history)
        }
    }
}

private struct SettingsUsageCard: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scenePhase

    @State private var isRefreshing = false

    var body: some View {
        SettingsCard(
            title: String(localized: "Usage"),
            footer: String(localized: "Account-wide rate limits from your paired device.")
        ) {
            UsageStatusSummaryContent(
                contextWindowUsage: nil,
                showsContextWindowSection: false,
                rateLimitBuckets: codex.rateLimitBuckets,
                isLoadingRateLimits: codex.isLoadingRateLimits,
                rateLimitsErrorMessage: codex.rateLimitsErrorMessage,
                showsRateLimitHeader: false
            )
            .id(SettingsSearchAnchor.usage)
            if let credits = codex.accountUsageCredits {
                SettingsValueRow(title: String(localized: "Credit balance"), value: credits.displayBalance)
            }
            SettingsButton(String(localized: "Refresh Usage"), isLoading: isRefreshing, action: refreshStatus)
                .disabled(!codex.isConnected || codex.isLoadingRateLimits)
        }
        .task {
            await refreshStatusIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                await refreshStatusIfNeeded()
            }
        }
    }

    private func refreshStatus() {
        guard !isRefreshing else { return }
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        isRefreshing = true

        Task {
            await refreshStatusData()
            await MainActor.run {
                isRefreshing = false
            }
        }
    }

    private func refreshStatusIfNeeded() async {
        guard !isRefreshing else { return }
        guard codex.shouldAutoRefreshUsageStatus(threadId: nil) else { return }

        await MainActor.run {
            isRefreshing = true
        }
        await refreshStatusData()
        await MainActor.run {
            isRefreshing = false
        }
    }

    // Settings only needs the account-wide usage windows.
    private func refreshStatusData() async {
        await codex.refreshUsageStatus(threadId: nil)
    }
}

private struct SettingsAppearanceCard: View {
    @Binding var appFontStyle: AppFont.Style
    @AppStorage(AppFont.Size.storageKey) private var appFontSize: AppFont.Size = .standard
    @AppStorage(ConversationLayout.storageKey) private var conversationLayout: ConversationLayout = .standard
    @AppStorage(GlassPreference.storageKey) private var useLiquidGlass = true
    @AppStorage(UserBubbleColor.storageKey) private var userBubbleColorRawValue = UserBubbleColor.defaultStoredRawValue
    private let settingsAccentColor = Color.primary

    var body: some View {
        SettingsCard(title: String(localized: "Appearance")) {
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                SettingsLinkRow(
                    title: String(localized: "Language"),
                    subtitle: String(localized: "Choose English or Simplified Chinese in iOS Settings."),
                    showsDisclosure: false
                ) {
                    RemodexIcon.image(systemName: "globe")
                }
            }
            .buttonStyle(.plain)
            .id(SettingsSearchAnchor.language)

            SettingsMenuPickerRow(
                title: String(localized: "Font"),
                value: appFontStyle.title,
                options: AppFont.Style.allCases.map { style in
                    SettingsMenuPickerOption(value: style, title: style.title)
                },
                selection: $appFontStyle
            )
            .id(SettingsSearchAnchor.font)

            SettingsMenuPickerRow(
                title: String(localized: "Font Size"),
                value: appFontSize.title,
                options: AppFont.Size.allCases.map { SettingsMenuPickerOption(value: $0, title: $0.title) },
                selection: $appFontSize
            )
            .id(SettingsSearchAnchor.fontSize)

            SettingsMenuPickerRow(
                title: String(localized: "Conversation Layout"),
                value: conversationLayout.title,
                options: ConversationLayout.allCases.map { SettingsMenuPickerOption(value: $0, title: $0.title) },
                selection: $conversationLayout
            )
            .id(SettingsSearchAnchor.layout)

            HStack {
                Text("Message Bubble")
                UIKitMenuButton {
                    HStack {
                        Spacer()
                        Circle()
                            .fill(selectedUserBubbleColor.swatchColor)
                            .frame(width: 14, height: 14)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
                    .contentShape(Rectangle())
                } menu: {
                    UIMenu(
                        options: [.singleSelection],
                        children: UserBubbleColor.allCases.map { color in
                            UIAction(
                                title: color.title,
                                image: color.menuSwatchImage,
                                state: color == selectedUserBubbleColor ? .on : .off
                            ) { _ in
                                userBubbleColorRawValue = color.rawValue
                            }
                        }
                    )
                }
                .accessibilityLabel("Message Bubble color")
                .accessibilityValue(selectedUserBubbleColor.title)
                .tint(settingsAccentColor)
            }
            .id(SettingsSearchAnchor.bubble)

            if GlassPreference.isSupported {
                Toggle("Liquid Glass", isOn: $useLiquidGlass)
                    .tint(settingsToggleTintColor)
                    .id(SettingsSearchAnchor.glass)
            }

            SettingsPetCompanionSection(settingsAccentColor: settingsAccentColor)
        }
    }

    private var selectedUserBubbleColor: UserBubbleColor {
        UserBubbleColor(rawValue: userBubbleColorRawValue) ?? .default
    }
}

private struct SettingsPetCompanionSection: View {
    @Environment(CodexService.self) private var codex
    @Environment(PetCompanionStore.self) private var petStore

    let settingsAccentColor: Color

    var body: some View {
        Group {
            Toggle(isOn: petEnabledBinding) {
                HStack(spacing: 8) {
                    Text("Companion Pet")
                    Text("BETA")
                        .font(AppFont.caption2(weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(settingsAccentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(settingsAccentColor.opacity(0.15))
                        )
                }
            }
            .tint(settingsToggleTintColor)
            .id(SettingsSearchAnchor.pet)

            if petStore.isEnabled {
                if petStore.availablePets.isEmpty {
                    SettingsInlineMessage(
                        text: petStore.isLoading
                            ? String(localized: "Loading pets from your device…")
                            : "No local pets found in ~/.codex/pets."
                    )
                } else {
                    SettingsMenuPickerRow(
                        title: String(localized: "Pet"),
                        value: petStore.selectedPet?.displayName ?? String(localized: "None"),
                        options: petStore.availablePets.map { pet in
                            SettingsMenuPickerOption(value: pet.id, title: pet.displayName)
                        },
                        selection: selectedPetBinding
                    )
                }

                if let errorMessage = petStore.errorMessage {
                    SettingsInlineMessage(text: errorMessage, tint: .red)
                }

                SettingsButton(String(localized: "Refresh Pets"), isLoading: petStore.isLoading) {
                    HapticFeedback.shared.triggerImpactFeedback(style: .light)
                    Task {
                        await petStore.refreshPets(codex: codex)
                    }
                }
            }
        }
        .task(id: codex.isConnected) {
            guard codex.isConnected, petStore.isEnabled else {
                return
            }
            await petStore.loadPetsIfNeeded(codex: codex)
            await petStore.loadSelectedPet(codex: codex)
        }
    }

    private var petEnabledBinding: Binding<Bool> {
        Binding(
            get: { petStore.isEnabled },
            set: { isEnabled in
                petStore.setEnabled(isEnabled)
                guard isEnabled else {
                    return
                }
                Task {
                    await petStore.loadPetsIfNeeded(codex: codex)
                    await petStore.loadSelectedPet(codex: codex)
                }
            }
        )
    }

    private var selectedPetBinding: Binding<String> {
        Binding(
            get: { petStore.selectedPet?.id ?? "" },
            set: { selectedID in
                petStore.selectPet(id: selectedID.isEmpty ? nil : selectedID)
                Task {
                    await petStore.loadSelectedPet(codex: codex)
                }
            }
        )
    }
}

private struct SettingsNotificationsCard: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SettingsCard(
            title: String(localized: "Notifications"),
            footer: String(localized: "Local alerts work while Remodex can run in the background. Reliable alerts after iOS suspends the app require a configured push service.")
        ) {
            SettingsValueRow(title: String(localized: "Permission"), value: statusLabel)
                .id(SettingsSearchAnchor.notifications)

            if codex.notificationAuthorizationStatus == .notDetermined {
                SettingsButton(String(localized: "Allow Notifications")) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    Task {
                        await codex.requestNotificationPermission()
                    }
                }
            }

            if codex.notificationAuthorizationStatus == .denied {
                SettingsButton(String(localized: "Open iOS Settings")) {
                    HapticFeedback.shared.triggerImpactFeedback()
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
        .task {
            await codex.refreshManagedNotificationRegistrationState()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else {
                return
            }
            Task {
                await codex.refreshManagedNotificationRegistrationState()
            }
        }
    }

    private var statusLabel: String {
        switch codex.notificationAuthorizationStatus {
        case .authorized: String(localized: "Authorized")
        case .denied: String(localized: "Denied")
        case .provisional: String(localized: "Provisional")
        case .ephemeral: String(localized: "Ephemeral")
        case .notDetermined: String(localized: "Not requested")
        @unknown default: String(localized: "Unknown")
        }
    }
}

private struct SettingsGPTAccountCard: View {
    let onShowInfo: () -> Void

    var body: some View {
        SettingsCard(title: String(localized: "Voice")) {
            Button {
                HapticFeedback.shared.triggerImpactFeedback(style: .light)
                onShowInfo()
            } label: {
                SettingsLinkRow(
                    title: String(localized: "ChatGPT Setup"),
                    subtitle: String(localized: "Auth and transcription on your paired computer")
                ) {
                    RemodexIcon.image(systemName: "waveform")
                }
            }
            .id(SettingsSearchAnchor.voice)
        }
    }
}

private struct SettingsBridgeVersionCard: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scenePhase
    @Binding var checkedLatestBridgeVersion: String?
    let onShowCommands: () -> Void
    @State private var updateRequestID: UUID?
    @State private var bridgeUpdateMessage: String?
    @State private var scheduledBridgeVersion: String?
    @State private var scheduledRelayVersion: String?
    @State private var updateConnectionGeneration: Int?
    @State private var updatingBridgeDeviceId: String?
    @State private var bridgeUpdateFailed = false
    @State private var isCheckingBridgeVersion = false
    @State private var bridgeVersionCheckFailed = false
    @State private var bridgeVersionCheckErrorMessage: String?
    private var isUpdatingBridge: Bool { updateRequestID != nil || codex.linuxRelayUpdateMigration != nil }

    var body: some View {
        SettingsCard(
            title: String(localized: "Bridge and Relay"),
            footer: guidanceText
        ) {
            Button {
                Task {
                    await checkBridgeVersion()
                }
            } label: {
                HStack(spacing: 8) {
                    SettingsValueRow(
                        title: String(localized: "Status"),
                        value: versionStatusLabel,
                        valueColor: versionStatusColor
                    )

                    if isCheckingBridgeVersion {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        RemodexIcon.image(systemName: "arrow.clockwise")
                            .font(AppFont.subheadline())
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isCheckingBridgeVersion || isUpdatingBridge)
            .accessibilityLabel(String(localized: "Check for Bridge and Relay Updates"))
            .accessibilityValue(versionStatusLabel)
            .id(SettingsSearchAnchor.bridgeVersion)

            SettingsValueRow(
                title: String(localized: "Bridge Installed Version"),
                value: installedVersionLabel,
                valueColor: bridgeUpdateAvailable ? .orange : .primary,
                usesMonospacedValue: true
            )

            SettingsValueRow(
                title: String(localized: "Bridge Latest Version"),
                value: latestVersionLabel,
                usesMonospacedValue: true
            )

            SettingsValueRow(
                title: String(localized: "Relay Running Version"),
                value: runningRelayVersion ?? String(localized: "Unknown"),
                valueColor: runningRelayUpdateAvailable ? .orange : .primary,
                usesMonospacedValue: true
            )

            if let managedRelayVersion, managedRelayVersion != runningRelayVersion {
                SettingsValueRow(
                    title: String(localized: "Local Relay Installed Version"),
                    value: managedRelayVersion,
                    valueColor: localRelayUpdateAvailable ? .orange : .primary,
                    usesMonospacedValue: true
                )
            }

            SettingsValueRow(
                title: String(localized: "Relay Latest Version"),
                value: latestVersionLabel,
                usesMonospacedValue: true
            )

            if codex.supportsBridgePackageUpdate {
                SettingsButton(bridgeUpdateButtonTitle, isLoading: isUpdatingBridge) {
                    Task {
                        await updateBridgeFromSettings()
                    }
                }
                .disabled(!codex.isSessionReady || isUpdatingBridge || isCheckingBridgeVersion)
            }

            Link(destination: RemodexBridgeRelease.url) {
                SettingsLinkRow(
                    title: String(localized: "Open GitHub Releases"),
                    subtitle: String(localized: "Download the bridge update package and script")
                ) {
                    RemodexIcon.image(systemName: "arrow.down.circle")
                }
            }

            Button {
                HapticFeedback.shared.triggerImpactFeedback(style: .light)
                onShowCommands()
            } label: {
                SettingsLinkRow(
                    title: String(localized: "Terminal Commands"),
                    subtitle: String(localized: "Start, repair, or inspect the bridge on your \(codex.hostComputerLabel)")
                ) {
                    RemodexIcon.image(systemName: "terminal")
                }
            }
            .id(SettingsSearchAnchor.terminalCommands)

            if codex.linuxRelayUpdateMigration != nil {
                SettingsInlineMessage(text: String(localized: "Updating the Linux bridge first. After it reconnects, Remodex will check its version and update the relay."))
            } else if let bridgeUpdateMessage {
                SettingsInlineMessage(
                    text: hasFreshVersionsAfterUpdate && !bridgeUpdateFailed
                        ? (verifiedVersionMessage ?? bridgeUpdateMessage) : bridgeUpdateMessage,
                    tint: bridgeUpdateFailed ? .orange : .secondary
                )
            }
        }
        .task {
            await checkBridgeVersion()
        }
        .onChange(of: updateConfirmed) { _, confirmed in
            guard confirmed else { return }
            bridgeUpdateMessage = verifiedVersionMessage
            scheduledBridgeVersion = nil
            scheduledRelayVersion = nil
            updateConnectionGeneration = nil
        }
        .onChange(of: codex.isSessionReady) { _, ready in
            if ready { Task { await codex.refreshBridgeVersionState() } }
        }
        .onChange(of: codex.normalizedCurrentTrustedMacDeviceId) { _, _ in
            scheduledBridgeVersion = nil
            scheduledRelayVersion = nil
            updateConnectionGeneration = nil
            updatingBridgeDeviceId = nil
            updateRequestID = nil
            bridgeUpdateMessage = nil
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                await codex.refreshBridgeVersionState()
            }
        }
    }

    private var installedVersionLabel: String {
        normalizedVersion(codex.bridgeInstalledVersion) ?? String(localized: "Unknown")
    }

    private var latestVersionLabel: String {
        latestVersion ?? String(localized: "Unknown")
    }

    private var guidanceText: String? {
        if bridgeVersionCheckFailed {
            return bridgeVersionCheckErrorMessage
                ?? String(localized: "Could not check GitHub for bridge updates. Tap Status to try again.")
        }

        guard installedVersion != nil else {
            return String(localized: "Connect to your paired device to read the installed bridge version.")
        }

        if runningRelayVersion == nil {
            return String(localized: "The connected Relay did not report its running version.")
        }

        if runningRelayUpdateAvailable && !codex.relayCanInstallRelease {
            return String(localized: "Update Relay on the device that hosts it.")
        }

        return nil
    }

    private var versionStatusColor: Color {
        if isCheckingBridgeVersion {
            return .secondary
        }
        if bridgeVersionCheckFailed {
            return .orange
        }

        return hasAvailableUpdate ? .orange : .secondary
    }

    private var versionStatusLabel: String {
        if isCheckingBridgeVersion {
            return String(localized: "Checking…")
        }
        if bridgeVersionCheckFailed {
            return String(localized: "Update check failed")
        }

        guard let installedVersion else {
            return String(localized: "Unknown")
        }

        guard let latestVersion else {
            return String(localized: "Installed")
        }

        if hasAvailableUpdate {
            return String(localized: "Update available")
        }

        guard let runningRelayVersion else {
            return String(localized: "Relay version unavailable")
        }

        if installedVersion == latestVersion && runningRelayVersion == latestVersion {
            return String(localized: "Up to date")
        }

        return String(localized: "Different build")
    }

    private var bridgeUpdateButtonTitle: String {
        if codex.relayCanInstallRelease {
            return bridgeUpdateAvailable || localRelayUpdateAvailable || runningRelayUpdateAvailable
                ? String(localized: "Update Local Bridge and Relay")
                : String(localized: "Reinstall Local Bridge and Relay")
        }
        if bridgeUpdateAvailable {
            return String(localized: "Update Bridge on Device")
        }

        return String(localized: "Reinstall Bridge on Device")
    }

    private var installedVersion: String? {
        normalizedVersion(codex.bridgeInstalledVersion)
    }

    private var runningRelayVersion: String? {
        normalizedVersion(codex.relayInstalledVersion)
    }

    private var managedRelayVersion: String? {
        normalizedVersion(codex.managedRelayInstalledVersion)
    }

    private var latestVersion: String? {
        checkedLatestBridgeVersion ?? normalizedVersion(codex.latestBridgePackageVersion)
    }

    private var bridgeUpdateAvailable: Bool { hasNewVersion(after: installedVersion) }
    private var runningRelayUpdateAvailable: Bool { hasNewVersion(after: runningRelayVersion) }
    private var localRelayUpdateAvailable: Bool { hasNewVersion(after: managedRelayVersion) }

    private var hasAvailableUpdate: Bool {
        bridgeUpdateAvailable || runningRelayUpdateAvailable || localRelayUpdateAvailable
    }

    private var hasFreshVersionsAfterUpdate: Bool {
        guard let updateConnectionGeneration, let updatingBridgeDeviceId else { return false }
        return codex.isSessionReady && codex.secureSession?.macDeviceId == updatingBridgeDeviceId
            && codex.streamRecoveryConnectionGeneration != updateConnectionGeneration
            && codex.bridgeVersionConnectionGeneration == codex.streamRecoveryConnectionGeneration
    }

    private var verifiedVersionMessage: String? {
        guard let installedVersion else { return nil }
        if let relay = managedRelayVersion {
            return String(localized: "Verified installed versions: bridge \(installedVersion), relay \(relay).")
        }
        return String(localized: "Verified installed bridge: \(installedVersion).")
    }

    private var updateConfirmed: Bool {
        guard hasFreshVersionsAfterUpdate, let scheduledBridgeVersion,
              version(installedVersion, meets: scheduledBridgeVersion) else { return false }
        guard let scheduledRelayVersion else { return true }
        return version(managedRelayVersion, meets: scheduledRelayVersion)
    }

    private func hasNewVersion(after installed: String?) -> Bool {
        guard let installed, let latestVersion else { return false }
        return !version(installed, meets: latestVersion)
    }

    private func version(_ installed: String?, meets target: String) -> Bool {
        guard let installed else { return false }
        return installed.compare(target, options: .numeric) != .orderedAscending
    }

    private func checkBridgeVersion() async {
        guard !isCheckingBridgeVersion, !isUpdatingBridge else { return }
        isCheckingBridgeVersion = true
        bridgeVersionCheckFailed = false
        bridgeVersionCheckErrorMessage = nil
        defer { isCheckingBridgeVersion = false }

        async let refreshInstalledVersions: Void = codex.refreshBridgeVersionState()
        do {
            checkedLatestBridgeVersion = try await RemodexBridgeRelease.fetchLatestVersion()
        } catch {
            bridgeVersionCheckFailed = true
            bridgeVersionCheckErrorMessage = RemodexBridgeRelease.failureGuidanceMessage(for: error)
        }
        await refreshInstalledVersions
    }

    private func updateBridgeFromSettings() async {
        guard codex.isSessionReady, let deviceId = codex.secureSession?.macDeviceId else {
            bridgeUpdateFailed = true
            bridgeUpdateMessage = String(localized: "Connect to your paired device first.")
            return
        }

        guard !isUpdatingBridge, !isCheckingBridgeVersion else {
            return
        }

        let requestID = UUID()
        updateRequestID = requestID
        defer { if updateRequestID == requestID { updateRequestID = nil } }
        scheduledBridgeVersion = nil
        scheduledRelayVersion = nil
        updateConnectionGeneration = nil
        bridgeUpdateMessage = nil
        bridgeUpdateFailed = false
        updatingBridgeDeviceId = deviceId
        let includeRelay = codex.relayCanInstallRelease
        let targetVersion = latestVersion

        do {
            let receipt = try await codex.updateBridgePackageAndRestart(includeRelay: includeRelay, targetVersion: targetVersion)
            guard updateRequestID == requestID else { return }
            switch receipt {
            case .scheduled(let bridge, let relay, let generation):
                updateConnectionGeneration = generation
                scheduledBridgeVersion = normalizedVersion(bridge)
                scheduledRelayVersion = normalizedVersion(relay)
                bridgeUpdateMessage = scheduledRelayVersion == nil
                    ? String(localized: "Bridge update scheduled. Reconnecting after restart...")
                    : String(localized: "Bridge and Relay update scheduled. Reconnecting after restart...")
            case .unconfirmed(let generation):
                updateConnectionGeneration = generation
                bridgeUpdateMessage = String(localized: "The device did not confirm the update. Check its installed version after reconnecting.")
            case .verified(let bridge, let relay):
                bridgeUpdateMessage = String(localized: "Verified installed versions: bridge \(bridge), relay \(relay).")
            }
        } catch {
            guard updateRequestID == requestID else { return }
            bridgeUpdateFailed = true
            bridgeUpdateMessage = error.localizedDescription
        }
    }

    private func normalizedVersion(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        return trimmed
    }
}

private struct SettingsArchivedChatsCard: View {
    @Environment(CodexService.self) private var codex

    private var archivedCount: Int {
        codex.threads.filter { $0.syncState == .archivedLocal }.count
    }

    var body: some View {
        SettingsCard(title: String(localized: "Archived")) {
            NavigationLink {
                ArchivedChatsView()
            } label: {
                SettingsLinkRow(
                    title: String(localized: "Archived Chats"),
                    subtitle: archivedCount > 0 ? String(localized: "\(archivedCount) saved locally") : nil,
                    showsDisclosure: false
                ) {
                    RemodexIcon.image(systemName: "archivebox")
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        SettingsView()
            .environment(CodexService())
            .environment(SubscriptionService())
            .environment(PetCompanionStore())
    }
}
