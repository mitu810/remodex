// FILE: MyDevicesPresentation.swift
// Purpose: Shared device naming, status copy, and sort order for the
//          Connections sheet's active-device picker and per-device rows.
// Layer: View helper
// Exports: MyDevicesPresentation, MyDeviceRowModel, MyDeviceMenuVisibilityStore
// Depends on: CodexService, SidebarComputerNicknameStore

import Foundation

struct MyDeviceRowModel: Identifiable {
    let deviceId: String
    let primaryName: String
    let secondaryName: String?
    let status: String
    let detail: String?
    let credentialLabel: String?
    let isCurrent: Bool
    let isConnected: Bool
    let isSwitching: Bool
    let isVisibleInMenu: Bool

    var id: String { deviceId }

    var menuSubtitle: String {
        [status, detail].compactMap { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
        .joined(separator: " · ")
    }

    /// Short label for connection UI where full hostnames feel noisy.
    var compactDisplayName: String {
        MyDevicesPresentation.compactDisplayName(primaryName)
    }
}

enum MyDevicesPresentation {
    static let macIconSystemName = "desktopcomputer"

    static func compactDisplayName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Device") }

        if trimmed.lowercased().hasSuffix(".local") {
            return String(trimmed.dropLast(6))
        }
        return trimmed
    }

    static func sortedRecords(from codex: CodexService) -> [CodexTrustedMacRecord] {
        codex.presentationTrustedMacRecords().sorted { lhs, rhs in
            shouldSortBefore(lhs, rhs, codex: codex)
        }
    }

    private static func savedCredentials(from codex: CodexService) -> [SavedCodexCredential]? {
        _ = codex.savedCredentialVaultRevision
        return try? CodexCredentialVault.load()
    }

    static func currentCredentialLabel(from codex: CodexService) -> String? {
        guard codex.isConnected, let deviceID = codex.secureSession?.macDeviceId else { return nil }
        return credentialLabel(for: deviceID, codex: codex, profiles: savedCredentials(from: codex), nameOnly: true)
    }

    static func rowModels(from codex: CodexService, switchingDeviceId: String?) -> [MyDeviceRowModel] {
        let profiles = savedCredentials(from: codex)
        return sortedRecords(from: codex).map { record in
            rowModel(for: record, codex: codex, switchingDeviceId: switchingDeviceId, profiles: profiles)
        }
    }

    static func rowModel(
        for trustedMac: CodexTrustedMacRecord,
        codex: CodexService,
        switchingDeviceId: String?,
        profiles: [SavedCodexCredential]? = nil
    ) -> MyDeviceRowModel {
        let identity = displayIdentity(for: trustedMac)
        let isConnected = codex.hasReadySession(for: trustedMac.macDeviceId)
        return MyDeviceRowModel(
            deviceId: trustedMac.macDeviceId,
            primaryName: identity.primaryName,
            secondaryName: identity.secondaryName,
            status: statusLabel(for: trustedMac, codex: codex, switchingDeviceId: switchingDeviceId, isConnected: isConnected),
            detail: detailLabel(for: trustedMac, switchingDeviceId: switchingDeviceId),
            credentialLabel: credentialLabel(for: trustedMac.macDeviceId, codex: codex, profiles: profiles),
            isCurrent: trustedMac.macDeviceId == codex.normalizedCurrentTrustedMacDeviceId,
            isConnected: isConnected,
            isSwitching: trustedMac.macDeviceId == switchingDeviceId,
            isVisibleInMenu: MyDeviceMenuVisibilityStore.isVisible(trustedMac.macDeviceId)
        )
    }

    private static func credentialLabel(
        for deviceID: String, codex: CodexService, profiles: [SavedCodexCredential]?, nameOnly: Bool = false
    ) -> String {
        if codex.managedCredentialRestartingDeviceIDs.contains(deviceID) {
            return String(localized: "Switching Codex account…")
        }
        let fingerprint = codex.managedCredentialStatusByDeviceID[deviceID]
        if codex.isConnected, codex.secureSession?.macDeviceId == deviceID {
            let verified = codex.liveManagedCredentialDeviceID == deviceID
            if verified, let fingerprint {
                if fingerprint.isEmpty { return String(localized: "Codex is signed out") }
                if let profile = profiles?.first(where: { $0.fingerprint == fingerprint }) {
                    return nameOnly ? profile.shortDisplayName : String(localized: "Codex account: \(profile.title)")
                }
            }
            if let account = codex.liveManagedCredentialEmail, account.deviceID == deviceID {
                if nameOnly {
                    let matches = profiles?.filter { $0.email?.caseInsensitiveCompare(account.email) == .orderedSame } ?? []
                    if !verified, matches.count == 1 { return matches[0].shortDisplayName }
                    return SavedCodexCredential.emailUsername(account.email)
                }
                return String(localized: "Codex account: \(account.email)")
            }
            if verified, profiles != nil { return String(localized: "No matching saved account") }
        } else if let fingerprint, let profile = profiles?.first(where: { $0.fingerprint == fingerprint }) {
            return String(localized: "Last confirmed account: \(profile.title)")
        }
        return String(localized: "Codex account unverified")
    }

    private static func displayIdentity(for trustedMac: CodexTrustedMacRecord) -> (primaryName: String, secondaryName: String?) {
        let nickname = SidebarComputerNicknameStore.nickname(for: trustedMac.macDeviceId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let systemName = trustedMac.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)

        if !nickname.isEmpty, let systemName, !systemName.isEmpty {
            return (nickname, systemName)
        }

        if !nickname.isEmpty {
            return (nickname, nil)
        }

        if let systemName, !systemName.isEmpty {
            return (systemName, nil)
        }

        return ("Device", nil)
    }

    private static func statusLabel(
        for trustedMac: CodexTrustedMacRecord,
        codex: CodexService,
        switchingDeviceId: String?,
        isConnected: Bool
    ) -> String {
        if isConnected { return codex.connectionPhaseDisplayLabel }
        if trustedMac.macDeviceId == codex.normalizedCurrentTrustedMacDeviceId {
            return codex.isSessionReady ? String(localized: "Offline") : codex.connectionPhaseDisplayLabel
        }
        if trustedMac.macDeviceId == switchingDeviceId {
            return String(localized: "Switching")
        }
        if trustedMac.macDeviceId == codex.normalizedPreviousTrustedMacDeviceId {
            return String(localized: "Previous")
        }
        return String(localized: "Saved")
    }

    private static func detailLabel(
        for trustedMac: CodexTrustedMacRecord,
        switchingDeviceId: String?
    ) -> String? {
        if trustedMac.macDeviceId == switchingDeviceId {
            return nil
        }

        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let referenceDate = trustedMac.lastUsedAt ?? trustedMac.lastPairedAt
        return formatter.localizedString(for: referenceDate, relativeTo: Date())
    }

    private static func shouldSortBefore(
        _ lhs: CodexTrustedMacRecord,
        _ rhs: CodexTrustedMacRecord,
        codex: CodexService
    ) -> Bool {
        let lhsIsCurrent = lhs.macDeviceId == codex.normalizedCurrentTrustedMacDeviceId
        let rhsIsCurrent = rhs.macDeviceId == codex.normalizedCurrentTrustedMacDeviceId
        if lhsIsCurrent != rhsIsCurrent {
            return lhsIsCurrent
        }

        let lhsIsRelay = lhs.macDeviceId == codex.normalizedRelayMacDeviceId
        let rhsIsRelay = rhs.macDeviceId == codex.normalizedRelayMacDeviceId
        if lhsIsRelay != rhsIsRelay {
            return lhsIsRelay
        }

        let lhsIsPrevious = lhs.macDeviceId == codex.normalizedPreviousTrustedMacDeviceId
        let rhsIsPrevious = rhs.macDeviceId == codex.normalizedPreviousTrustedMacDeviceId
        if lhsIsPrevious != rhsIsPrevious {
            return lhsIsPrevious
        }

        let lhsHasResolvedSession = hasResolvedTrustedSession(lhs)
        let rhsHasResolvedSession = hasResolvedTrustedSession(rhs)
        if lhsHasResolvedSession != rhsHasResolvedSession {
            return lhsHasResolvedSession
        }

        return trustedMacActivityDate(lhs) > trustedMacActivityDate(rhs)
    }

    private static func hasResolvedTrustedSession(_ trustedMac: CodexTrustedMacRecord) -> Bool {
        if trustedMac.lastResolvedAt != nil {
            return true
        }
        return trustedMac.lastResolvedSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
    }

    private static func trustedMacActivityDate(_ trustedMac: CodexTrustedMacRecord) -> Date {
        trustedMac.lastResolvedAt ?? trustedMac.lastUsedAt ?? trustedMac.lastPairedAt
    }
}

enum MyDeviceMenuVisibilityStore {
    private static let keyPrefix = "codex.myDevices.visibleInMenu."

    static func isVisible(_ deviceId: String?) -> Bool {
        guard let storageKey = storageKey(for: deviceId) else {
            return true
        }
        guard UserDefaults.standard.object(forKey: storageKey) != nil else {
            return true
        }
        return UserDefaults.standard.bool(forKey: storageKey)
    }

    static func setVisible(_ isVisible: Bool, for deviceId: String?) {
        guard let storageKey = storageKey(for: deviceId) else {
            return
        }
        UserDefaults.standard.set(isVisible, forKey: storageKey)
    }

    static func removePreference(for deviceId: String?) {
        guard let storageKey = storageKey(for: deviceId) else {
            return
        }
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    private static func storageKey(for deviceId: String?) -> String? {
        guard let deviceId = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !deviceId.isEmpty else {
            return nil
        }
        return keyPrefix + deviceId
    }
}
