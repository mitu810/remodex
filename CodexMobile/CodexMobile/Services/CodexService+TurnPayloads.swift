// FILE: CodexService+TurnPayloads.swift
// Purpose: Builds turn/start input payloads, collaboration modes, and plan session state transitions.
// Layer: Service
// Exports: CodexService turn payload helpers
// Depends on: Foundation, RPCMessage

import Foundation

extension CodexService {
    func makeTurnInputPayload(
        userInput: String,
        attachments: [CodexImageAttachment],
        imageURLKey: String,
        skillMentions: [CodexTurnSkillMention] = [],
        mentionMentions: [CodexTurnMention] = [],
        includeStructuredSkillItems: Bool = true,
        includeStructuredMentionItems: Bool = true
    ) -> [JSONValue] {
        var inputItems: [JSONValue] = []

        for attachment in attachments {
            guard let payloadDataURL = attachment.payloadDataURL,
                  !payloadDataURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            inputItems.append(
                .object([
                    "type": .string("image"),
                    imageURLKey: .string(payloadDataURL),
                ])
            )
        }

        let trimmedText = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            let fallbackText = legacyTextForStructuredMentions(
                skillMentions: skillMentions,
                mentionMentions: mentionMentions
            )
            inputItems.append(
                .object([
                    "type": .string("text"),
                    "text": .string(appendingMissingLegacyMentionTokens(fallbackText, to: trimmedText)),
                    "text_elements": .array([]),
                ])
            )
        } else {
            let fallbackText = legacyTextForStructuredMentions(
                skillMentions: skillMentions,
                mentionMentions: mentionMentions
            )
            if !fallbackText.isEmpty {
                inputItems.append(
                    .object([
                        "type": .string("text"),
                        "text": .string(fallbackText),
                        "text_elements": .array([]),
                    ])
                )
            }
        }

        if includeStructuredSkillItems {
            for mention in skillMentions {
                let normalizedSkillID = mention.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedSkillID.isEmpty else {
                    continue
                }

                var payload: RPCObject = [
                    "type": .string("skill"),
                    "id": .string(normalizedSkillID),
                ]

                if let name = mention.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    payload["name"] = .string(name)
                }

                if let path = mention.path?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty {
                    payload["path"] = .string(path)
                }

                inputItems.append(.object(payload))
            }
        }

        if includeStructuredMentionItems {
            for mention in mentionMentions {
                let normalizedName = mention.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedPath = mention.path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedName.isEmpty, !normalizedPath.isEmpty else {
                    continue
                }

                inputItems.append(
                    .object([
                        "type": .string("mention"),
                        "name": .string(normalizedName),
                        "path": .string(normalizedPath),
                    ])
                )
            }
        }

        return inputItems
    }

    // Keeps canonical skill tokens in the local bubble for inline rendering; the
    // turn/start payload still carries the same legacy text and structured mentions.
    func displayTextForOutgoingTurn(
        userInput: String,
        skillMentions _: [CodexTurnSkillMention],
        mentionMentions: [CodexTurnMention]
    ) -> String {
        var trimmedInput = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var humanTextProbe = trimmedInput

        for mention in mentionMentions {
            let normalizedName = mention.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedName.isEmpty else { continue }
            humanTextProbe = Self.removeBoundedMentionToken("@\(normalizedName)", from: humanTextProbe)
            trimmedInput = Self.removeBoundedMentionToken("@\(normalizedName)", from: trimmedInput)
        }

        guard !humanTextProbe.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

        trimmedInput = trimmedInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedInput
    }

    nonisolated static func displayNameForMentionToken(_ rawName: String) -> String {
        let parts = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: true) { $0 == "-" || $0 == "_" }
            .map { part -> String in
                let token = String(part)
                return token.prefix(1).uppercased() + token.dropFirst().lowercased()
            }
        return parts.isEmpty ? rawName : parts.joined(separator: " ")
    }

    nonisolated static func replacingBoundedMentionToken(_ token: String, with replacement: String, in text: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: token)
        guard let regex = try? NSRegularExpression(
            pattern: "(?<!\\S)" + escaped + "(?=[\\s,.;:!?)\\]}>]|$)",
            options: [.caseInsensitive]
        ) else {
            return text
        }

        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement)
        )
    }

    nonisolated static func removeBoundedMentionToken(_ token: String, from text: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: token)
        guard let regex = try? NSRegularExpression(
            pattern: "(?<!\\S)" + escaped + "(?:[\\s,.;:!?)\\]}>]|$)",
            options: [.caseInsensitive]
        ) else {
            return text
        }

        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else {
            return text
        }

        var result = text
        let matchRange = Range(match.range, in: text)!
        result.replaceSubrange(matchRange, with: "")
        return result
    }

    private func appendingMissingLegacyMentionTokens(_ legacyText: String, to text: String) -> String {
        let trimmedLegacyText = legacyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLegacyText.isEmpty else {
            return text
        }

        let missingTokens = trimmedLegacyText
            .split(separator: " ")
            .map(String.init)
            .filter { token in
                !textContainsLegacyMentionToken(text, token: token)
            }
        guard !missingTokens.isEmpty else {
            return text
        }

        return "\(text)\n\n\(missingTokens.joined(separator: " "))"
    }

    private func textContainsLegacyMentionToken(_ text: String, token: String) -> Bool {
        if text.localizedCaseInsensitiveContains(token) {
            return true
        }

        if token.hasPrefix("$") {
            let slashToken = "/" + token.dropFirst()
            return text.localizedCaseInsensitiveContains(slashToken)
        }

        return false
    }

    private func legacyTextForStructuredMentions(
        skillMentions: [CodexTurnSkillMention],
        mentionMentions: [CodexTurnMention]
    ) -> String {
        var tokens: [String] = []

        for mention in skillMentions {
            let rawName = mention.name ?? mention.id
            let normalizedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalizedName.isEmpty {
                tokens.append("$\(normalizedName)")
            }
        }

        for mention in mentionMentions {
            let normalizedName = mention.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalizedName.isEmpty {
                tokens.append("@\(normalizedName)")
            }
        }

        return tokens.joined(separator: " ")
    }

    func hasRenderableStructuredMentions(
        skillMentions: [CodexTurnSkillMention],
        mentionMentions: [CodexTurnMention]
    ) -> Bool {
        !legacyTextForStructuredMentions(
            skillMentions: skillMentions,
            mentionMentions: mentionMentions
        ).isEmpty
    }

    // Builds turn/start params so retries can switch only the input-item encoding.
    func buildTurnStartRequestParams(
        threadId: String,
        userInput: String,
        attachments: [CodexImageAttachment],
        skillMentions: [CodexTurnSkillMention],
        mentionMentions: [CodexTurnMention],
        imageURLKey: String,
        includeStructuredSkillItems: Bool,
        includeStructuredMentionItems: Bool,
        collaborationMode: CodexCollaborationModeKind?,
        includeServiceTier: Bool
    ) throws -> RPCObject {
        var params: RPCObject = [
            "threadId": .string(threadId),
            "input": .array(
                makeTurnInputPayload(
                    userInput: userInput,
                    attachments: attachments,
                    imageURLKey: imageURLKey,
                    skillMentions: skillMentions,
                    mentionMentions: mentionMentions,
                    includeStructuredSkillItems: includeStructuredSkillItems,
                    includeStructuredMentionItems: includeStructuredMentionItems
                )
            ),
        ]
        let isOpenCodeThread = thread(for: threadId)?.runtimeProvider == .opencode
        if supportsRuntimeSettingsSync && !isOpenCodeThread {
            params["remodexRuntimeSettingsVersion"] = .integer(2)
        }
        // Keep the legacy top-level fields populated so plan-mode turns still honor
        // the user's selected model on runtimes that do not read collaboration settings.
        if let modelIdentifier = isOpenCodeThread
            ? thread(for: threadId)?.model
            : runtimeModelIdentifierForTurn(threadId: threadId) {
            params["model"] = .string(modelIdentifier)
        }
        if isOpenCodeThread {
            if let variant = selectedOpenCodeVariant(for: threadId) {
                guard openCodeModel(id: thread(for: threadId)?.model)?.supportsVariant(variant) == true else {
                    throw CodexServiceError.invalidInput("The selected OpenCode variant is unavailable for this model.")
                }
                params["effort"] = .string(variant)
            } else if threadRuntimeOverride(for: threadId)?.overridesReasoning == true {
                params["effort"] = .null
            }
        } else if let effort = selectedReasoningEffortForSelectedModel(threadId: threadId) {
            params["effort"] = .string(effort)
        }
        if !isOpenCodeThread, includeServiceTier,
           let serviceTier = runtimeServiceTierForTurn(threadId: threadId) {
            params["serviceTier"] = .string(serviceTier)
        }
        if let collaborationModePayload = try buildCollaborationModePayload(
            for: collaborationMode,
            threadId: threadId
        ) {
            params["collaborationMode"] = collaborationModePayload
        }
        return params
    }

    // Encodes collaborationMode while allowing the selected mode to supply built-in instructions.
    func buildCollaborationModePayload(
        for mode: CodexCollaborationModeKind?,
        threadId: String?
    ) throws -> JSONValue? {
        guard let mode else {
            return nil
        }

        let resolvedModel = runtimeModelIdentifierForTurn(threadId: threadId)
            ?? selectedModelOption(threadId: threadId)?.model
            ?? availableModels.first?.model
            ?? selectedModelId
        guard let resolvedModel,
              !resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodexServiceError.invalidResponse(
                "Plan mode requires an available model before starting a plan turn."
            )
        }
        let developerInstructionsValue: JSONValue = {
            guard mode == .plan,
                  let threadId,
                  currentPlanSessionSource(for: threadId) == .compatibilityFallback,
                  let instructions = developerInstructions(for: mode)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !instructions.isEmpty else {
                return .null
            }
            return .string(instructions)
        }()

        return .object([
            "mode": .string(mode.rawValue),
            "settings": .object([
                "model": .string(resolvedModel),
                "reasoning_effort": selectedReasoningEffortForSelectedModel(
                    threadId: threadId
                ).map(JSONValue.string) ?? .null,
                // Stay native-first by default, but allow a compatibility override after fallback.
                "developer_instructions": developerInstructionsValue,
            ]),
        ])
    }

    func implementProposedPlan(
        threadId: String,
        proposedPlan: CodexProposedPlan
    ) async throws {
        let normalizedThreadID = normalizedInterruptIdentifier(threadId) ?? threadId
        let planBody = proposedPlan.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !planBody.isEmpty else {
            throw CodexServiceError.invalidInput("Proposed plan cannot be empty")
        }

        // The approved plan is already part of the thread history, so keep the
        // handoff prompt minimal instead of replaying the full plan body.
        let userInput = "Implement plan."

        var expectedTurnID = activeTurnID(for: normalizedThreadID)
        if expectedTurnID == nil {
            do {
                expectedTurnID = try await resolveInFlightTurnID(threadId: normalizedThreadID)
            } catch {
                if let serviceError = error as? CodexServiceError,
                   case .invalidInput(_) = serviceError {
                    expectedTurnID = nil
                } else {
                    throw error
                }
            }
        }

        if let expectedTurnID {
            try await steerTurn(
                userInput: userInput,
                threadId: normalizedThreadID,
                expectedTurnId: expectedTurnID,
                shouldAppendUserMessage: true,
                // Exiting plan mode needs to be explicit for runtimes that keep the
                // current collaboration mode when turn/steer omits the field.
                collaborationMode: .default
            )
            return
        }

        try await startTurn(
            userInput: userInput,
            threadId: normalizedThreadID,
            shouldAppendUserMessage: true,
            collaborationMode: .default
        )
    }

    func currentPlanSessionSource(for threadId: String) -> CodexPlanSessionSource? {
        planSessionSourceByThread[threadId]
    }

    func allowsInferredPlanQuestionnaireFallback(for threadId: String) -> Bool {
        currentPlanSessionSource(for: threadId) == .compatibilityFallback
    }

    // Plain-text questionnaire recovery belongs only to explicit compatibility mode.
    func allowsAssistantPlanFallbackRecovery(for threadId: String) -> Bool {
        currentPlanSessionSource(for: threadId) == .compatibilityFallback
    }

    // Native/requested plan threads should rely on official requestUserInput events,
    // not on heuristics over assistant prose.
    func allowsAssistantPlanFallbackRecovery(for threadId: String, turnId: String?) -> Bool {
        let _ = turnId
        return currentPlanSessionSource(for: threadId) == .compatibilityFallback
    }

    func markRequestedPlanSession(for threadId: String) {
        planSessionSourceByThread[threadId] = .requested
    }

    func markNativePlanSession(for threadId: String) {
        planSessionSourceByThread[threadId] = preferredNativePlanSessionSource()
    }

    func markCompatibilityPlanFallback(for threadId: String) {
        planSessionSourceByThread[threadId] = .compatibilityFallback
    }

    func resetPlanSessionState(for threadId: String) {
        planSessionSourceByThread.removeValue(forKey: threadId)
    }

    func reconcileNativePlanSessionSources(
        previousTransportMode: CodexRuntimeTransportMode,
        nextTransportMode: CodexRuntimeTransportMode
    ) {
        guard previousTransportMode != nextTransportMode else {
            return
        }

        let preferredSource = preferredNativePlanSessionSource()
        for (threadId, source) in planSessionSourceByThread where source.isNative {
            planSessionSourceByThread[threadId] = preferredSource
        }
    }

    private func preferredNativePlanSessionSource() -> CodexPlanSessionSource {
        switch codexTransportMode {
        case .websocket:
            return .nativeDesktopEndpoint
        case .spawn, .unknown:
            return .nativeAppServer
        }
    }

    func shouldCommitInferredPlanQuestionnaireFallback(for threadId: String) -> Bool {
        currentPlanSessionSource(for: threadId) == .compatibilityFallback
    }

    // App-server keeps collaboration mode sticky when the field is omitted, so
    // a normal send from an active plan thread must explicitly restore default.
    func collaborationModeForOutgoingTurn(
        threadId: String,
        requestedMode: CodexCollaborationModeKind?,
        preserveExisting: Bool = false
    ) -> CodexCollaborationModeKind? {
        if let requestedMode {
            return requestedMode
        }

        guard !preserveExisting,
              supportsTurnCollaborationMode,
              currentPlanSessionSource(for: threadId) != nil else {
            return nil
        }

        return .default
    }

    func developerInstructions(for mode: CodexCollaborationModeKind) -> String? {
        switch mode {
        case .plan:
            Self.compatibilityPlanModeDeveloperInstructions
        case .default:
            nil
        }
    }

    private static let compatibilityPlanModeDeveloperInstructions = """
    You are in plan mode.

    Strongly prefer the native structured question flow when you need clarification:
    - use request_user_input instead of writing a numbered questionnaire in plain text
    - keep the conversation in a one-question-at-a-time flow when possible
    - ask one material question at a time when possible
    - keep each tool prompt short and decision-oriented
    - Never write multiple-choice questions as plain assistant text.

    When you reach a final implementation proposal, wrap it in exactly one <proposed_plan> block with Markdown inside.
    """

    func preparePlanSessionForStart(
        threadId: String,
        collaborationMode: CodexCollaborationModeKind?,
        preserveExisting: Bool
    ) {
        guard !preserveExisting else {
            return
        }

        if collaborationMode == .plan,
           currentPlanSessionSource(for: threadId) != nil {
            return
        }

        if shouldTrackRequestedPlanSession(for: collaborationMode) {
            resetPlanSessionState(for: threadId)
            markRequestedPlanSession(for: threadId)
        } else {
            resetPlanSessionState(for: threadId)
        }
    }

    func preparePlanSessionForSteer(
        threadId: String,
        collaborationMode: CodexCollaborationModeKind?
    ) {
        if shouldTrackRequestedPlanSession(for: collaborationMode) {
            if currentPlanSessionSource(for: threadId) == nil {
                markRequestedPlanSession(for: threadId)
            }
        } else {
            resetPlanSessionState(for: threadId)
        }
    }

    func clearPlanSessionIfRuntimeDowngraded(
        threadId: String,
        collaborationMode: CodexCollaborationModeKind?
    ) {
        guard collaborationMode == .plan else {
            return
        }

        resetPlanSessionState(for: threadId)
    }

    private func shouldTrackRequestedPlanSession(
        for collaborationMode: CodexCollaborationModeKind?
    ) -> Bool {
        collaborationMode == .plan && supportsTurnCollaborationMode
    }

    // Applies common failure bookkeeping for turn/start primary and fallback attempts.
}
