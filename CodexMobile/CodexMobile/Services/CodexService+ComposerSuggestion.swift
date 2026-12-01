// On-device presentation uses a read-only sample of the paired host's finished turn.
import Foundation

struct ComposerSuggestionSource: Equatable {
    let deviceID: String
    let threadID: String
    let turnID: String
}

struct ComposerSuggestion {
    let source: ComposerSuggestionSource
    var text: String?

    static func decode(_ response: JSONValue?, expectedTurnID: String) -> String? {
        struct Prediction: Decodable { let suggestion: String? }
        guard let result = response?.objectValue,
              result["sourceTurnId"]?.stringValue == expectedTurnID,
              let json = result["text"]?.stringValue,
              let prediction = try? JSONDecoder().decode(Prediction.self, from: Data(json.utf8)),
              let text = prediction.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

extension TurnTimelineRenderSnapshot {
    var composerSuggestionTurnID: String? {
        guard !isThreadRunning, activeTurnID == nil,
              latestTurnTerminalState != .failed, latestTurnTerminalState != .stopped,
              let last = messages.last(where: { $0.role != .system || $0.turnId != nil }),
              let turnID = last.turnId, !turnID.isEmpty,
              let reply = messages.last(where: { $0.role == .assistant || $0.role == .user }),
              reply.role == .assistant, reply.turnId == turnID, !reply.isStreaming,
              completedTurnIDs.contains(turnID) || reply.assistantPhase == "final_answer" else { return nil }
        return turnID
    }
}

extension CodexService {
    func requestComposerSuggestion(_ source: ComposerSuggestionSource) {
        guard isSessionReady, secureSession?.macDeviceId == source.deviceID,
              composerSuggestions[source.threadID]?.source != source else { return }
        composerSuggestions[source.threadID] = ComposerSuggestion(source: source)
        let generation = streamRecoveryConnectionGeneration
        Task {
            let params: JSONValue = .object([
                "threadId": .string(source.threadID), "expectedTurnId": .string(source.turnID),
                "threadSource": .string("composer_predictions"), "turnTrigger": .string("composer_predictions"),
                "disableMcp": .bool(true), "effort": .string("low"),
                "prompt": .string("""
                Predict one short, specific message the user would naturally type next in this chat. \
                Match the user's language and style. Use the conversation only as context. \
                Return only a JSON object with a string field "suggestion", or {"suggestion":null} \
                when there is no clear next step. Do not use tools.
                """)
            ])
            let response = try? await sendRequest(
                method: "thread/sample", params: params, timeoutNanoseconds: 35_000_000_000,
                expectedSecureDeviceID: source.deviceID
            )
            guard generation == streamRecoveryConnectionGeneration,
                  composerSuggestions[source.threadID]?.source == source,
                  let text = ComposerSuggestion.decode(response?.result, expectedTurnID: source.turnID) else { return }
            composerSuggestions[source.threadID]?.text = text
        }
    }

    func takeComposerSuggestion(_ source: ComposerSuggestionSource) -> String? {
        guard let entry = composerSuggestions[source.threadID], entry.source == source,
              let text = entry.text else { return nil }
        composerSuggestions[source.threadID]?.text = nil
        return text
    }
}
