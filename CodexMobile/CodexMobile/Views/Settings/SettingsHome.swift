// Purpose: Presents the settings categories, current device and usage summaries, and search.

import SwiftUI

enum SettingsPairingAction {
    case scan, code
}

struct SettingsDeviceManagement {
    let forgetDevice: (String) -> Void
    let makeSheet: (@escaping (SettingsPairingAction) -> Void) -> MyDevicesSettingsSheet
    let openPairing: (SettingsPairingAction) -> Void
}

struct SettingsView: View {
    var connectCredentialDevice: ((String) async throws -> Void)? = nil
    var deviceManagement: SettingsDeviceManagement? = nil
    var onDone: (() -> Void)? = nil

    @Environment(CodexService.self) private var codex
    @Environment(SubscriptionService.self) private var subscriptions
    @Environment(\.scenePhase) private var scenePhase
    @State private var searchText = ""
    @State private var checkedLatestBridgeVersion: String?

    var body: some View {
        settingsList
            .font(AppFont.body())
            .tint(.primary)
            .navigationTitle("Settings")
            .toolbar {
                if let onDone {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done", action: onDone)
                    }
                }
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings")
            // Keep the navigation header in place while the system dismisses search.
            .searchPresentationToolbarBehavior(.avoidHidingContent)
            .task(id: codex.isConnected) {
                await refreshSummaries()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await refreshSummaries() }
            }
    }

    private var settingsList: some View {
        List {
            if searchWords.isEmpty {
                Section {
                    categoryLink(.appearance, subtitle: String(localized: "Font size, chat layout, and bubble color"))
                    categoryLink(.notifications, subtitle: String(localized: "Notification permissions and transcription"))
                }
                Section {
                    categoryLink(.devices, subtitle: connectionSummary)
                    categoryLink(.accounts, subtitle: usageSummary)
                }
                Section {
                    categoryLink(.conversation, subtitle: String(localized: "Default model, chat history, and archives"))
                    categoryLink(.about, subtitle: AppEnvironment.appVersionSummary())
                }
            } else {
                searchResults
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(10)
    }

    private var searchWords: [Substring] {
        searchText.split(whereSeparator: \.isWhitespace)
    }

    @ViewBuilder
    private var searchResults: some View {
        let words = searchWords
        let categories = SettingsCategory.allCases.filter { category in
            words.allSatisfy { category.title.localizedStandardContains(String($0)) }
        }
        let entries = SettingsSearchEntry.all.filter { $0.matches(words) && isAvailable($0.destination) }
        if categories.isEmpty && entries.isEmpty {
            ContentUnavailableView("No Matching Settings", systemImage: "magnifyingglass")
                .listRowBackground(Color.clear)
        } else {
            Section {
                ForEach(entries) { entry in
                    destinationLink(entry.destination, title: entry.title, subtitle: entry.category.title,
                                    icon: entry.category.icon)
                }
                ForEach(categories, id: \.self) { category in
                    categoryLink(category)
                }
            }
        }
    }

    private func isAvailable(_ destination: SettingsDestination) -> Bool {
        switch destination {
        case .category(_, focus: .connections): deviceManagement != nil
        case .category(_, focus: .deviceName): codex.trustedPairPresentation != nil
        case .category(_, focus: .keepAwake): codex.supportsKeepAwakeWhileBridgeRuns
        case .category(_, focus: .glass): GlassPreference.isSupported
        case .category(_, focus: .speed): codex.selectedModelOption()?.serviceTiers.isEmpty == false
        case .category(_, focus: .subscription): subscriptions.isBillingEnabled
        default: true
        }
    }

    private func categoryLink(_ category: SettingsCategory, subtitle: String? = nil) -> some View {
        destinationLink(.category(category), title: category.title, subtitle: subtitle, icon: category.icon)
    }

    private func destinationLink(
        _ destination: SettingsDestination, title: String, subtitle: String?, icon: String
    ) -> some View {
        NavigationLink {
            switch destination {
            case .category(let category, let focus):
                SettingsCategoryPage(category: category, focus: focus,
                                     connectCredentialDevice: connectCredentialDevice,
                                     deviceManagement: deviceManagement,
                                     checkedLatestBridgeVersion: $checkedLatestBridgeVersion)
            case .credentials:
                SettingsCodexCredentialsView(connectDevice: connectCredentialDevice)
            case .archivedChats:
                ArchivedChatsView()
            }
        } label: {
            SettingsLinkRow(title: title, subtitle: subtitle, showsDisclosure: false) {
                RemodexIcon.image(systemName: icon)
            }
        }
    }

    private var connectionSummary: String {
        guard let name = codex.trustedPairPresentation?.name else {
            return String(localized: "No paired devices yet.")
        }
        let status = codex.connectionPhaseDisplayLabel
        if codex.isConnected, let installed = codex.bridgeInstalledVersion,
           let latest = checkedLatestBridgeVersion ?? codex.latestBridgePackageVersion,
           installed.compare(latest, options: .numeric) == .orderedAscending {
            return "\(name) · \(status) · \(String(localized: "Bridge update available"))"
        }
        return "\(name) · \(status)"
    }

    private var usageSummary: String {
        guard codex.isConnected else { return String(localized: "Connect to a device to see remaining usage.") }
        let rows = CodexRateLimitBucket.visibleDisplayRows(from: codex.rateLimitBuckets)
        if rows.isEmpty {
            return codex.isLoadingRateLimits
                ? String(localized: "Loading current limits...")
                : String(localized: "Usage is unavailable right now.")
        }
        let amounts = rows.prefix(2).map { "\($0.label) \($0.window.remainingPercent)%" }.joined(separator: " · ")
        return String(localized: "Remaining usage \(amounts)")
    }

    private func refreshSummaries() async {
        guard codex.isConnected else { return }
        async let bridge: Void = codex.refreshBridgeVersionState()
        if codex.shouldAutoRefreshUsageStatus(threadId: nil) {
            await codex.refreshUsageStatus(threadId: nil)
        }
        await bridge
    }
}
