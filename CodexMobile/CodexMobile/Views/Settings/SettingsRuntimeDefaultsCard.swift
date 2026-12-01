// FILE: SettingsRuntimeDefaultsCard.swift
// Purpose: Presents default model, reasoning, speed, access, and git-writer settings.
// Layer: Settings UI component
// Exports: SettingsRuntimeDefaultsCard
// Depends on: SwiftUI, CodexService runtime configuration, TurnComposerMetaMapper

import SwiftUI

struct SettingsRuntimeDefaultsCard: View {
    @Environment(CodexService.self) private var codex

    private let runtimeAutoValue = "__AUTO__"
    private let runtimeNormalValue = "__NORMAL__"

    var body: some View {
        SettingsCard(
            title: String(localized: "Composer Defaults"),
            footer: String(localized: "Used for new chats. Git writer model applies to commit messages and PR drafts.")
        ) {
            SettingsMenuPickerRow(
                title: String(localized: "Model"),
                value: runtimeModelTitle,
                options: runtimeModelPickerOptions,
                selection: runtimeModelSelection
            )
            .id(SettingsSearchAnchor.model)

            SettingsMenuPickerRow(
                title: String(localized: "Reasoning"),
                value: runtimeReasoningTitle,
                options: runtimeReasoningPickerOptions,
                selection: runtimeReasoningSelection,
                isDisabled: runtimeReasoningOptions.isEmpty
            )
            .id(SettingsSearchAnchor.reasoning)

            if codex.selectedModelOption()?.serviceTiers.isEmpty == false {
                SettingsMenuPickerRow(
                    title: String(localized: "Speed"),
                    value: runtimeServiceTierTitle,
                    options: runtimeServiceTierPickerOptions,
                    selection: runtimeServiceTierSelection
                )
                .id(SettingsSearchAnchor.speed)
            }

            SettingsMenuPickerRow(
                title: String(localized: "Access"),
                value: runtimeAccessTitle,
                options: runtimeAccessPickerOptions,
                selection: runtimeAccessSelection
            )
            .id(SettingsSearchAnchor.access)

            SettingsMenuPickerRow(
                title: String(localized: "Git Writer"),
                value: gitWriterModelTitle,
                options: gitWriterModelPickerOptions,
                selection: gitWriterModelSelection,
                isDisabled: gitWriterModelOptions.isEmpty
            )
            .id(SettingsSearchAnchor.gitWriter)
        }
    }

    private var runtimeModelOptions: [CodexModelOption] {
        TurnComposerMetaMapper.orderedModels(from: codex.availableModels)
    }

    private var runtimeReasoningOptions: [TurnComposerReasoningDisplayOption] {
        TurnComposerMetaMapper.reasoningDisplayOptions(
            from: codex.supportedReasoningEffortsForSelectedModel().map(\.reasoningEffort)
        )
    }

    private var runtimeModelPickerOptions: [SettingsMenuPickerOption<String>] {
        [SettingsMenuPickerOption(value: runtimeAutoValue, title: String(localized: "Auto"))]
            + runtimeModelOptions.map {
                SettingsMenuPickerOption(value: $0.id, title: TurnComposerMetaMapper.modelTitle(for: $0))
            }
    }

    private var runtimeReasoningPickerOptions: [SettingsMenuPickerOption<String>] {
        [SettingsMenuPickerOption(value: runtimeAutoValue, title: String(localized: "Auto"))]
            + runtimeReasoningOptions.map {
                SettingsMenuPickerOption(value: $0.effort, title: $0.title)
            }
    }

    private var runtimeServiceTierPickerOptions: [SettingsMenuPickerOption<String>] {
        [SettingsMenuPickerOption(value: runtimeNormalValue, title: String(localized: "Normal"))]
            + (codex.selectedModelOption()?.serviceTiers ?? []).map {
                SettingsMenuPickerOption(value: $0.rawValue, title: $0.displayName)
            }
    }

    private var runtimeAccessPickerOptions: [SettingsMenuPickerOption<CodexAccessMode>] {
        CodexAccessMode.allCases.map {
            SettingsMenuPickerOption(value: $0, title: $0.displayName)
        }
    }

    private var gitWriterModelPickerOptions: [SettingsMenuPickerOption<String>] {
        gitWriterModelOptions.map {
            SettingsMenuPickerOption(value: $0.id, title: TurnComposerMetaMapper.modelTitle(for: $0))
        }
    }

    private var runtimeModelTitle: String {
        guard let selectedModelId = codex.selectedModelOption()?.id,
              let model = runtimeModelOptions.first(where: { $0.id == selectedModelId }) else {
            return String(localized: "Auto")
        }
        return TurnComposerMetaMapper.modelTitle(for: model)
    }

    private var runtimeReasoningTitle: String {
        guard let selectedReasoning = codex.selectedReasoningEffort,
              let option = runtimeReasoningOptions.first(where: { $0.effort == selectedReasoning }) else {
            return String(localized: "Auto")
        }
        return option.title
    }

    private var runtimeServiceTierTitle: String {
        guard let selectedServiceTier = codex.selectedServiceTier else {
            return String(localized: "Normal")
        }
        return selectedServiceTier.displayName
    }

    private var runtimeAccessTitle: String {
        codex.selectedAccessMode.displayName
    }

    private var gitWriterModelTitle: String {
        guard let selectedModel = codex.selectedGitWriterModelOption()
            ?? gitWriterModelOptions.first else {
            return String(localized: "Unavailable")
        }
        return TurnComposerMetaMapper.modelTitle(for: selectedModel)
    }

    private var runtimeModelSelection: Binding<String> {
        Binding(
            get: { codex.selectedModelOption()?.id ?? runtimeAutoValue },
            set: { selection in
                codex.setSelectedModelId(selection == runtimeAutoValue ? nil : selection)
            }
        )
    }

    private var runtimeReasoningSelection: Binding<String> {
        Binding(
            get: { codex.selectedReasoningEffort ?? runtimeAutoValue },
            set: { selection in
                codex.setSelectedReasoningEffort(selection == runtimeAutoValue ? nil : selection)
            }
        )
    }

    private var runtimeAccessSelection: Binding<CodexAccessMode> {
        Binding(
            get: { codex.selectedAccessMode },
            set: { codex.setSelectedAccessMode($0) }
        )
    }

    private var runtimeServiceTierSelection: Binding<String> {
        Binding(
            get: { codex.selectedServiceTier?.rawValue ?? runtimeNormalValue },
            set: { selection in
                codex.setSelectedServiceTier(
                    selection == runtimeNormalValue ? nil : CodexServiceTier(rawValue: selection)
                )
            }
        )
    }

    private var gitWriterModelOptions: [CodexModelOption] {
        TurnComposerMetaMapper.orderedModels(from: codex.availableModels)
    }

    private var gitWriterModelSelection: Binding<String> {
        Binding(
            get: { codex.selectedGitWriterModelOption()?.id ?? gitWriterModelOptions.first?.id ?? "" },
            set: { codex.setSelectedGitWriterModelId($0.isEmpty ? nil : $0) }
        )
    }
}
