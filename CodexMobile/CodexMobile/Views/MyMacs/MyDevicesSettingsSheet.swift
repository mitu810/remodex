// FILE: MyDevicesSettingsSheet.swift
// Purpose: Connections sheet — three blocks:
//          1) Active device switcher (UIKit menu, switch only)
//          2) All paired devices with visibility toggles
//          3) Add connection
// Layer: View
// Exports: MyDevicesSettingsSheet
// Depends on: SwiftUI, UIKit, CodexService, MyDevicesPresentation, RemodexIcon, UIKitMenuButton

import SwiftUI
import UIKit

struct MyDevicesSettingsSheet: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.dismiss) private var dismiss

    let viewModel: ContentViewModel
    let onSelectDevice: (String) -> Void
    let onReconnect: () -> Void
    let onForgetDevice: (String) -> Void
    let onAddConnection: () -> Void
    let onPairWithCode: () -> Void
    let onCancelSwitch: () -> Void

    @State private var pendingForgetDeviceId: String?
    @State private var visibilityPreferenceRevision = 0

    private var isSwitchingMac: Bool { viewModel.isSwitchingMac }

    private var devices: [MyDeviceRowModel] {
        _ = visibilityPreferenceRevision
        return MyDevicesPresentation.rowModels(from: codex, switchingDeviceId: viewModel.switchingMacDeviceId)
    }

    private var pickerDevices: [MyDeviceRowModel] {
        devices.filter { $0.isVisibleInMenu || $0.isCurrent || $0.isSwitching }
    }

    private var currentDevice: MyDeviceRowModel? {
        devices.first(where: \.isCurrent)
    }

    private var showsSwitcher: Bool {
        pickerDevices.count > 1
    }

    var body: some View {
        NavigationStack {
            List {
                if isSwitchingMac {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Switching device…")
                        Spacer()
                        Button("Cancel", action: onCancelSwitch)
                            .buttonStyle(.borderless)
                    }
                }
                if let switchNotice = viewModel.macSwitchNotice, !switchNotice.isEmpty {
                    Section {
                        Text(switchNotice)
                            .font(AppFont.caption())
                            .foregroundStyle(.secondary)
                    }
                }

                if showsSwitcher, let currentDevice {
                    Section {
                        activeDeviceRow(currentDevice)
                    } header: {
                        sectionHeader("Active device")
                    }
                }

                if !codex.isSessionReady, codex.hasReconnectCandidate, codex.secureConnectionState != .rePairRequired {
                    Section {
                        Button("Reconnect", systemImage: "arrow.clockwise", action: onReconnect)
                            .disabled(isSwitchingMac && viewModel.switchingMacDeviceId != codex.normalizedCurrentTrustedMacDeviceId)
                    }
                }

                Section {
                    if devices.isEmpty {
                        Text("No paired devices yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(devices) { device in
                            deviceToggleRow(device)
                        }
                    }
                } header: {
                    sectionHeader("Devices")
                }

                Section {
                    addConnectionRow
                    Button("Pair with Code", systemImage: "keyboard", action: handlePairWithCode)
                        .disabled(isSwitchingMac)
                }
            }
            .listStyle(.insetGrouped)
            .font(AppFont.body())
            .navigationTitle("Connections")
            .navigationBarTitleDisplayMode(.inline)
            .tint(.primary)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .tint(.secondary)
                }
            }
        }
        .task {
            if codex.isSessionReady { await codex.refreshGPTAccountState() }
        }
        .alert(
            "Forget this device?",
            isPresented: pendingForgetAlertBinding,
            actions: {
                Button("Forget", role: .destructive, action: confirmPendingForget)
                Button("Cancel", role: .cancel, action: cancelPendingForget)
            },
            message: {
                Text("The paired device will be removed from this iPhone. Scan its QR code again to reconnect.")
            }
        )
    }

    // MARK: - Active device (switch only)

    @ViewBuilder
    private func activeDeviceRow(_ device: MyDeviceRowModel) -> some View {
        UIKitMenuButton(
            label: {
                HStack(spacing: 12) {
                    deviceAvatar(for: device, diameter: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.compactDisplayName)
                            .font(AppFont.body(weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        statusLine(for: device)
                        credentialLine(for: device)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            },
            menu: { buildActiveDeviceSwitchMenu() }
        )
        .accessibilityLabel("Active device, \(device.compactDisplayName)")
        .accessibilityHint("Opens device switcher")
    }

    private func buildActiveDeviceSwitchMenu() -> UIMenu {
        let switchActions: [UIMenuElement] = pickerDevices
            .map { candidate in
                UIAction(
                    title: candidate.compactDisplayName,
                    subtitle: candidate.menuSubtitle.isEmpty ? nil : candidate.menuSubtitle,
                    image: RemodexIcon.menuUIImage(systemName: MyDevicesPresentation.macIconSystemName),
                    attributes: canChooseDevice(candidate) ? [] : [.disabled],
                    state: candidate.isCurrent ? .on : .off
                ) { _ in
                    handleChooseDevice(candidate)
                }
            }

        return UIMenu(
            title: "",
            children: [
                UIMenu(title: String(localized: "Switch to"), options: [.displayInline], children: switchActions),
            ]
        )
    }

    // MARK: - Device toggles (all paired devices)

    @ViewBuilder
    private func deviceToggleRow(_ device: MyDeviceRowModel) -> some View {
        // Swipe must sit on the row container, not on Toggle — attaching it to
        // Toggle causes the blank white destructive tile in inset-grouped lists.
        HStack(spacing: 12) {
            Button {
                handleChooseDevice(device)
            } label: {
                HStack(spacing: 12) {
                    deviceAvatar(for: device, diameter: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(device.compactDisplayName)
                                .font(AppFont.body())
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if device.isCurrent {
                                Text("Active")
                                    .font(AppFont.caption2(weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(device.menuSubtitle)
                            .font(AppFont.caption())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        credentialLine(for: device)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canChooseDevice(device))

            if !device.isCurrent {
                Toggle("", isOn: visibilityBinding(for: device))
                    .labelsHidden()
                    .tint(.green)
                    .disabled(isSwitchingMac)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                handleScanQRCode()
            } label: {
                Label("Scan QR", systemImage: "qrcode.viewfinder")
                    .labelStyle(.iconOnly)
            }
            .tint(.blue)

            Button {
                handlePairWithCode()
            } label: {
                Label("Pair with Code", systemImage: "keyboard")
                    .labelStyle(.iconOnly)
            }
            .tint(.gray)

            Button(role: .destructive) {
                pendingForgetDeviceId = device.deviceId
            } label: {
                Label("Forget", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .tint(.red)
        }
    }

    // MARK: - Add connection

    private var addConnectionRow: some View {
        Button(action: handleAddConnection) {
            HStack(spacing: 14) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22, alignment: .center)

                Text("Add connection")
                    .foregroundStyle(Color.accentColor)

                Spacer()
            }
            .contentShape(Rectangle())
        }
        .disabled(isSwitchingMac)
    }

    // MARK: - Shared UI

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(AppFont.caption())
            .foregroundStyle(.secondary)
            .textCase(nil)
    }

    @ViewBuilder
    private func deviceAvatar(for device: MyDeviceRowModel, diameter: CGFloat) -> some View {
        ZStack(alignment: .bottomTrailing) {
            RemodexIcon.image(
                systemName: MyDevicesPresentation.macIconSystemName,
                size: diameter * 0.42,
                weight: .medium
            )
            .foregroundStyle(.secondary)
            .frame(width: diameter, height: diameter)
            .background(
                Circle().fill(Color.primary.opacity(0.07))
            )

            if device.isConnected {
                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .strokeBorder(Color(.secondarySystemGroupedBackground), lineWidth: 2)
                    )
                    .offset(x: 2, y: 2)
            }
        }
    }

    @ViewBuilder
    private func credentialLine(for device: MyDeviceRowModel) -> some View {
        if let label = device.credentialLabel {
            Text(label)
                .font(AppFont.caption())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func statusLine(for device: MyDeviceRowModel) -> some View {
        HStack(spacing: 6) {
            if device.isConnected {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                Text("Connected")
                    .foregroundStyle(.green)
            } else if device.isSwitching {
                Text("Switching…")
                    .foregroundStyle(.secondary)
            } else {
                Text(device.status)
                    .foregroundStyle(.secondary)
            }

            if let detail = device.detail, !detail.isEmpty, !device.isSwitching {
                Text("· \(detail)")
                    .foregroundStyle(.secondary)
            }
        }
        .font(AppFont.caption())
        .lineLimit(1)
    }

    private func visibilityBinding(for device: MyDeviceRowModel) -> Binding<Bool> {
        Binding(
            get: {
                if device.isCurrent { return true }
                return MyDeviceMenuVisibilityStore.isVisible(device.deviceId)
            },
            set: { isOn in
                guard !device.isCurrent else { return }
                updateMenuVisibility(isOn, for: device)
            }
        )
    }

    // MARK: - Bindings & actions

    private var pendingForgetAlertBinding: Binding<Bool> {
        Binding(
            get: { pendingForgetDeviceId != nil },
            set: { isPresented in
                if !isPresented { pendingForgetDeviceId = nil }
            }
        )
    }

    private func handleAddConnection() {
        guard !isSwitchingMac else { return }
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        dismiss()
        onAddConnection()
    }

    private func handleScanQRCode() {
        guard !isSwitchingMac else { return }
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        dismiss()
        onAddConnection()
    }

    private func handlePairWithCode() {
        guard !isSwitchingMac else { return }
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        dismiss()
        onPairWithCode()
    }

    private func updateMenuVisibility(_ isVisible: Bool, for device: MyDeviceRowModel) {
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        MyDeviceMenuVisibilityStore.setVisible(isVisible, for: device.deviceId)
        visibilityPreferenceRevision += 1
    }

    private func handleChooseDevice(_ device: MyDeviceRowModel) {
        guard canChooseDevice(device) else { return }
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        onSelectDevice(device.deviceId)
    }

    private func canChooseDevice(_ device: MyDeviceRowModel) -> Bool {
        !device.isSwitching && (!device.isCurrent || !device.isConnected || isSwitchingMac)
    }

    private func confirmPendingForget() {
        if let pendingForgetDeviceId {
            MyDeviceMenuVisibilityStore.removePreference(for: pendingForgetDeviceId)
            onForgetDevice(pendingForgetDeviceId)
        }
        pendingForgetDeviceId = nil
    }

    private func cancelPendingForget() {
        pendingForgetDeviceId = nil
    }
}
