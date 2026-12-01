// Desktop and mobile use the paired host's global Codex setting for busy chats.
import Foundation

enum CodexFollowUpBehavior: String, CaseIterable {
    case queue, steer

    var title: String {
        switch self {
        case .queue: String(localized: "Queue")
        case .steer: String(localized: "Steer", comment: "Send a follow-up to the current run")
        }
    }
}

extension CodexService {
    func readFollowUpBehavior() async throws -> CodexFollowUpBehavior {
        let generation = streamRecoveryConnectionGeneration
        let response = try await sendRequest(
            method: "config/read", params: .object(["includeLayers": .bool(false)]),
            timeoutNanoseconds: 8_000_000_000
        )
        guard generation == streamRecoveryConnectionGeneration else { throw CodexServiceError.disconnected }
        guard let config = response.result?.objectValue?["config"]?.objectValue else {
            throw CodexServiceError.invalidResponse(String(localized: "Could not read follow-up behavior."))
        }
        switch config["desktop"]?.objectValue?["followUpQueueMode"] {
        case .string("queue"): return .queue
        case nil, .null, .string("steer"), .string("interrupt"): return .steer
        default: throw CodexServiceError.invalidResponse(String(localized: "Could not read follow-up behavior."))
        }
    }

    // Register before the initial UI read to cover desktop edits during page entry.
    func watchFollowUpConfig(deviceID: String, didChange: @MainActor () async -> Void) async throws {
        let generation = streamRecoveryConnectionGeneration
        let snapshot = try await sendRequest(
            method: "config/read", params: .object(["includeLayers": .bool(true)]),
            timeoutNanoseconds: 8_000_000_000, expectedSecureDeviceID: deviceID
        )
        let layers = snapshot.result?.objectValue?["layers"]?.arrayValue ?? []
        guard let file = layers.compactMap({ $0.objectValue?["name"]?.objectValue })
            .first(where: { $0["type"]?.stringValue == "user" })?["file"]?.stringValue else {
            throw CodexServiceError.invalidResponse(String(localized: "Could not read follow-up behavior."))
        }
        try Task.checkCancellation()
        guard generation == streamRecoveryConnectionGeneration else { throw CodexServiceError.disconnected }
        let id = UUID().uuidString
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        followUpConfigWatches[id] = signal
        defer {
            signal.finish()
            followUpConfigWatches.removeValue(forKey: id)
            Task {
                guard generation == streamRecoveryConnectionGeneration else { return }
                _ = try? await sendRequest(method: "fs/unwatch", params: .object(["watchId": .string(id)]),
                                           timeoutNanoseconds: 5_000_000_000, expectedSecureDeviceID: deviceID)
            }
        }
        _ = try await sendRequest(method: "fs/watch", params: .object(["watchId": .string(id), "path": .string(file)]),
                                  timeoutNanoseconds: 8_000_000_000, expectedSecureDeviceID: deviceID)
        signal.yield(())
        for await _ in changes {
            try Task.checkCancellation()
            guard generation == streamRecoveryConnectionGeneration else { throw CodexServiceError.disconnected }
            await didChange()
        }
    }

    func writeFollowUpBehavior(_ mode: CodexFollowUpBehavior, deviceID: String) async throws {
        let response = try await sendRequest(
            method: "config/value/write",
            params: .object(["keyPath": .string("desktop.followUpQueueMode"),
                             "value": .string(mode.rawValue), "mergeStrategy": .string("replace")]),
            timeoutNanoseconds: 8_000_000_000, expectedSecureDeviceID: deviceID
        )
        guard response.result?.objectValue?["status"]?.stringValue == "ok" else {
            throw CodexServiceError.invalidResponse(String(localized: "Could not apply follow-up behavior."))
        }
    }
}
