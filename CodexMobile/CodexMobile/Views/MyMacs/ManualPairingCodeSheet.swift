// FILE: ManualPairingCodeSheet.swift
// Purpose: Dedicated sheet for entering or pasting a pairing code with inline validation and error feedback.
// Layer: View
// Exports: ManualPairingCodeSheet
// Depends on: SwiftUI, UIKit

import SwiftUI
import UIKit

struct ManualPairingCodeSheet: View {
    @Binding var code: String
    let errorMessage: String?
    let isSubmitting: Bool
    let onSubmit: () -> Void
    let onCancel: () -> Void

    @FocusState private var isCodeFieldFocused: Bool

    private var trimmedCode: String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Enter the pairing code shown on your computer. Codes expire after five minutes.")
                    .font(AppFont.subheadline())
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("AB23CD34EF / RMX1:...", text: $code)
                            .font(AppFont.mono(.body))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($isCodeFieldFocused)
                            .onSubmit {
                                if !trimmedCode.isEmpty && !isSubmitting {
                                    onSubmit()
                                }
                            }

                        if !code.isEmpty {
                            Button {
                                code = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear")
                        }

                        Button("Paste") {
                            if let pasted = UIPasteboard.general.string?
                                .trimmingCharacters(in: .whitespacesAndNewlines),
                               !pasted.isEmpty {
                                code = pasted
                            }
                        }
                        .font(AppFont.caption(weight: .semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(.secondarySystemBackground))
                    )

                    if let errorMessage, !errorMessage.isEmpty {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(AppFont.caption())
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Button {
                    onSubmit()
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isSubmitting ? "Connecting..." : "Connect")
                            .font(AppFont.headline())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedCode.isEmpty || isSubmitting)

                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("Enter Pairing Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .disabled(isSubmitting)
                }
            }
            .onAppear {
                isCodeFieldFocused = true
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
