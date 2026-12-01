// Coordinates device-scoped bridge and relay updates across a service restart.
import Foundation

enum BridgePackageUpdateReceipt: Sendable {
    case scheduled(bridge: String?, relay: String?, generation: Int)
    case unconfirmed(generation: Int)
    case verified(bridge: String, relay: String)
}

struct LinuxRelayUpdateMigration {
    let id: UUID
    let deviceID: String
    let task: Task<BridgePackageUpdateReceipt, Error>
}

extension CodexService {
    func updateBridgePackageAndRestart(includeRelay: Bool, targetVersion: String?) async throws -> BridgePackageUpdateReceipt {
        guard let deviceID = secureSession?.macDeviceId, isSessionReady else { throw DesktopHandoffError.disconnected }
        guard linuxRelayUpdateMigration == nil else {
            throw CodexServiceError.invalidInput(String(localized: "A bridge update is already in progress."))
        }
        let minimum = "4.0.18"
        let hasFixedInstaller = bridgeVersionConnectionGeneration == streamRecoveryConnectionGeneration
            && (bridgeInstalledVersion.map { $0.compare(minimum, options: .numeric) != .orderedAscending } ?? false)
        guard includeRelay, bridgeHostPlatform == .linux, !hasFixedInstaller else {
            return try await sendBridgeUpdateRetryingDownload(includeRelay: includeRelay, to: deviceID)
        }
        if let targetVersion, targetVersion.compare(minimum, options: .numeric) == .orderedAscending {
            throw CodexServiceError.invalidInput(String(localized: "Updating the Linux bridge and relay together requires bridge 4.0.18 or later."))
        }

        // Upgrade the installer with the relay online, then let the replacement worker
        // handle the combined update with its corrected Linux service restart behavior.
        let migrationID = UUID()
        let generation = streamRecoveryConnectionGeneration
        let task = Task { @MainActor in
            defer { if linuxRelayUpdateMigration?.id == migrationID { linuxRelayUpdateMigration = nil } }
            let first = try await sendBridgeUpdateRetryingDownload(includeRelay: false, to: deviceID)
            let target: String
            if case .scheduled(let version?, _, _) = first { target = version }
            else { target = targetVersion ?? minimum }
            guard target.compare(minimum, options: .numeric) != .orderedAscending else {
                throw CodexServiceError.invalidInput(String(localized: "Updating the Linux bridge and relay together requires bridge 4.0.18 or later."))
            }
            return try await updateRelayAfterBridgeRestart(deviceID: deviceID, previousGeneration: generation, target: target)
        }
        linuxRelayUpdateMigration = LinuxRelayUpdateMigration(id: migrationID, deviceID: deviceID, task: task)
        return try await task.value
    }

    func cancelLinuxRelayUpdateIfSwitching(to deviceID: String?) {
        guard let migration = linuxRelayUpdateMigration, migration.deviceID != deviceID else { return }
        migration.task.cancel()
        linuxRelayUpdateMigration = nil
    }

    private func updateRelayAfterBridgeRestart(deviceID: String, previousGeneration: Int, target: String) async throws -> BridgePackageUpdateReceipt {
        let deadline = ContinuousClock.now + .seconds(240)
        while .now < deadline {
            try await Task.sleep(for: .seconds(2))
            guard isSessionReady, secureSession?.macDeviceId == deviceID,
                  streamRecoveryConnectionGeneration != previousGeneration else { continue }
            let generation = streamRecoveryConnectionGeneration
            let response = try? await sendRequest(
                method: "desktop/bridge/versions", params: nil, timeoutNanoseconds: 10_000_000_000,
                expectedSecureDeviceID: deviceID
            )
            try Task.checkCancellation()
            guard generation == streamRecoveryConnectionGeneration, secureSession?.macDeviceId == deviceID,
                  let status = response?.result?.objectValue,
                  status["hostPlatform"]?.stringValue == "linux",
                  status["bridgeReleaseRepository"]?.stringValue == RemodexBridgeRelease.repository,
                  let installed = status["bridgeVersion"]?.stringValue,
                  installed.compare(target, options: .numeric) != .orderedAscending,
                  status["relayCanInstallRelease"]?.boolValue == true else { continue }

            if let relay = status["managedRelayVersion"]?.stringValue,
               relay.compare(installed, options: .numeric) != .orderedAscending {
                return .verified(bridge: installed, relay: relay)
            }
            do {
                return try await sendBridgeUpdateRetryingDownload(includeRelay: true, to: deviceID)
            } catch DesktopHandoffError.bridgeError(let code, let message)
                        where code == "bridge_update_in_progress" || (code == "bridge_update_failed"
                              && message == "A bridge update or shutdown is already in progress.") {
                // The new bridge is serving calls while its supervisor finishes the first install.
                continue
            }
        }
        throw CodexServiceError.invalidInput(String(localized: "Could not verify the updated Linux bridge. The relay update was not started."))
    }

    private func sendBridgeUpdateRetryingDownload(includeRelay: Bool, to deviceID: String) async throws -> BridgePackageUpdateReceipt {
        let generation = streamRecoveryConnectionGeneration
        do {
            return try await sendBridgeUpdate(includeRelay: includeRelay, to: deviceID)
        } catch DesktopHandoffError.bridgeError(let code, let message)
                    where code == "bridge_update_failed" && ["fetch failed", "The operation was aborted due to timeout"].contains(message ?? "") {
            // A resident legacy supervisor can serve even a new worker. These errors precede any service stop.
            try await Task.sleep(for: .seconds(2))
            guard generation == streamRecoveryConnectionGeneration else { throw DesktopHandoffError.disconnected }
            return try await sendBridgeUpdate(includeRelay: includeRelay, to: deviceID)
        }
    }

    private func sendBridgeUpdate(includeRelay: Bool, to deviceID: String) async throws -> BridgePackageUpdateReceipt {
        try Task.checkCancellation()
        guard isSessionReady, secureSession?.macDeviceId == deviceID else { throw DesktopHandoffError.disconnected }
        let generation = streamRecoveryConnectionGeneration
        var didDispatch = false
        let response: RPCMessage
        do {
            response = try await sendRequest(
                method: "desktop/bridge/updateAndRestart",
                params: .object(["includeRelay": .bool(includeRelay)]),
                timeoutNanoseconds: 60_000_000_000,
                timeoutMessage: String(localized: "The device did not confirm the update. Check its installed version after reconnecting."),
                expectedSecureDeviceID: deviceID,
                onDispatch: { [self] in
                    // The updater can take the bridge offline before its reply reaches this socket.
                    didDispatch = true
                    beginBridgeUpdateRecovery(includesRelay: includeRelay)
                }
            )
        } catch CodexServiceError.rpcError(let error) {
            let code = error.data?.objectValue?["errorCode"]?.stringValue
            throw DesktopHandoffError.bridgeError(code: code, message: error.message)
        } catch {
            try Task.checkCancellation()
            guard didDispatch else { throw error }
            return .unconfirmed(generation: generation)
        }
        guard let result = response.result?.objectValue, result["success"]?.boolValue == true else {
            throw DesktopHandoffError.invalidResponse
        }
        return .scheduled(bridge: result["version"]?.stringValue, relay: result["relayVersion"]?.stringValue, generation: generation)
    }
}
