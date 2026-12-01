import SwiftUI

struct SettingsFollowUpBehaviorCard: View {
    @Environment(CodexService.self) private var codex
    let settings: FollowUpBehaviorSettings

    var body: some View {
        SettingsCard(
            title: String(localized: "Follow-up behavior"),
            footer: String(localized: "While Codex is running, queue a message for the next turn or steer the current run. Changes here apply to mobile sends immediately. An open Codex desktop app may need to restart to use them.")
        ) {
            if !codex.isSessionReady {
                SettingsInlineMessage(text: String(localized: "Connect to a computer to change this setting."))
            } else if let behavior = settings.behavior {
                FollowUpBehaviorControl(selection: behavior) { settings.save($0, codex: codex) }
                    .disabled(settings.isSaving)
            } else if settings.errorMessage == nil {
                ProgressView()
            }
            if let errorMessage = settings.errorMessage {
                SettingsInlineMessage(text: errorMessage, tint: .red)
            }
        }
    }
}

private struct FollowUpBehaviorControl: UIViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selection: CodexFollowUpBehavior
    let onSelect: (CodexFollowUpBehavior) -> Void

    private var selectedIndex: Int {
        CodexFollowUpBehavior.allCases.firstIndex(of: selection) ?? UISegmentedControl.noSegment
    }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: CodexFollowUpBehavior.allCases.map(\.title))
        control.accessibilityLabel = String(localized: "Follow-up behavior")
        control.selectedSegmentIndex = selectedIndex
        control.addTarget(context.coordinator, action: #selector(Coordinator.selectSegment), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        let coordinator = context.coordinator
        let index = selectedIndex
        coordinator.onSelect = onSelect
        coordinator.requestedIndex = index
        control.isEnabled = context.environment.isEnabled
        guard control.selectedSegmentIndex != index else { return }
        if reduceMotion || control.window == nil {
            UIView.performWithoutAnimation {
                control.selectedSegmentIndex = index
                control.layoutIfNeeded()
            }
            return
        }
        // List suppresses UIKit animations during a row update. Start the native slide afterwards.
        DispatchQueue.main.async { [weak control] in
            guard let control, coordinator.requestedIndex == index, control.selectedSegmentIndex != index else { return }
            control.layoutIfNeeded()
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                control.selectedSegmentIndex = index
                control.layoutIfNeeded()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    @MainActor final class Coordinator: NSObject {
        var requestedIndex = UISegmentedControl.noSegment
        var onSelect: (CodexFollowUpBehavior) -> Void

        init(onSelect: @escaping (CodexFollowUpBehavior) -> Void) { self.onSelect = onSelect }

        @objc func selectSegment(_ control: UISegmentedControl) {
            let index = control.selectedSegmentIndex
            guard CodexFollowUpBehavior.allCases.indices.contains(index) else { return }
            requestedIndex = index
            onSelect(CodexFollowUpBehavior.allCases[index])
        }
    }
}

@MainActor @Observable
final class FollowUpBehaviorSettings {
    private(set) var behavior: CodexFollowUpBehavior?
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    private var revision = 0
    private var deviceID: String?

    func observe(deviceID: String?, codex: CodexService) async {
        self.deviceID = deviceID
        revision += 1
        behavior = nil
        errorMessage = nil
        isSaving = false
        guard let deviceID else { return }
        do {
            try await codex.watchFollowUpConfig(deviceID: deviceID) {
                await self.refresh(codex)
            }
        } catch {
            // Older app servers may not support fs/watch. Keep an open page current there too.
            while !Task.isCancelled, self.deviceID == deviceID {
                await refresh(codex)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func refresh(_ codex: CodexService) async {
        guard !isSaving, !Task.isCancelled else { return }
        let snapshot = revision
        do {
            let current = try await codex.readFollowUpBehavior()
            guard snapshot == revision, !Task.isCancelled else { return }
            behavior = current
            errorMessage = nil
        } catch {
            guard snapshot == revision, !Task.isCancelled else { return }
            errorMessage = String(localized: "Could not read follow-up behavior.")
        }
    }

    func save(_ mode: CodexFollowUpBehavior, codex: CodexService) {
        guard mode != behavior, !isSaving, let deviceID,
              deviceID == codex.secureSession?.macDeviceId else { return }
        let previous = behavior
        behavior = mode
        isSaving = true
        revision += 1
        let snapshot = revision
        Task {
            do {
                try await codex.writeFollowUpBehavior(mode, deviceID: deviceID)
                guard snapshot == revision else { return }
                isSaving = false
                await refresh(codex)
            } catch {
                guard snapshot == revision else { return }
                behavior = previous
                isSaving = false
                errorMessage = String(localized: "Could not apply follow-up behavior.")
            }
        }
    }
}
