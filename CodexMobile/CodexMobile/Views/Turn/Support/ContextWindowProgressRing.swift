// FILE: ContextWindowProgressRing.swift
// Purpose: Compact progress indicator for context window token usage in composer/meta rows.
// Layer: View Component
// Exports: ContextWindowProgressRing
// Depends on: SwiftUI, HapticFeedback, UsageStatusSummaryContent

import SwiftUI

struct ContextWindowProgressRing: View {
    let usage: ContextWindowUsage?
    var showsGlassBackground: Bool = true
    var progressColorOverride: Color?
    // Callers sitting in tight rows (composer bottom bar) can shrink the tap
    // target so the ring's built-in air doesn't inflate visual gaps.
    var tapTargetSize: CGFloat = 34
    @Environment(\.openComposerUsage) private var openComposerUsage

    private let ringSize: CGFloat = 16
    private let lineWidth: CGFloat = 2.75

    var body: some View {
        let displayUsage = usage ?? .zero

        Button {
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            openComposerUsage()
        } label: {
            ZStack {
                Circle()
                    .stroke(Color(.systemGray5), lineWidth: lineWidth)

                Circle()
                    .trim(from: 0, to: displayUsage.fractionUsed)
                    .stroke(ringColor(for: displayUsage), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: ringSize, height: ringSize)
            .frame(width: tapTargetSize, height: tapTargetSize)
            .modifier(ContextWindowProgressRingChrome(showsGlassBackground: showsGlassBackground))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Context window")
        .accessibilityValue(usageAccessibilityValue)
        .anchorPreference(key: ComposerUsageAnchor.self, value: .bounds) { $0 }
    }

    private var usageAccessibilityValue: String {
        "\(usage?.percentUsed ?? 0) percent used"
    }

    private func ringColor(for usage: ContextWindowUsage) -> Color {
        if let progressColorOverride {
            return progressColorOverride
        }

        return .primary
    }

    private struct ContextWindowProgressRingChrome: ViewModifier {
        let showsGlassBackground: Bool

        func body(content: Content) -> some View {
            if showsGlassBackground {
                content.adaptiveGlass(.regular, in: Circle())
            } else {
                content
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var keepsComposerKeyboardForUsage = false
    @Entry var openComposerUsage: () -> Void = {}
}

struct ComposerUsageAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

// Resolve the anchor during layout in the chat's own coordinate space. The ring
// disappears when an empty composer collapses, so the composer supplies a fallback.
struct ComposerUsagePopoverHost: ViewModifier {
    let threadID: String
    @Binding var isInputFocused: Bool
    @State private var isPresented = false
    @State private var openedWhileEditing = false

    func body(content: Content) -> some View {
        content
            .environment(\.keepsComposerKeyboardForUsage, isPresented && openedWhileEditing)
            .environment(\.openComposerUsage, {
                openedWhileEditing = isInputFocused
                isPresented = true
            })
            .overlayPreferenceValue(ComposerUsageAnchor.self) { anchor in
                if isPresented, let anchor {
                    GeometryReader { geometry in
                        let rect = geometry[anchor]
                        let width = min(350, max(1, geometry.size.width - 24))
                        let x = max(12, min(rect.midX - width / 2, geometry.size.width - width - 12))
                        let height = max(1, min(rect.minY, geometry.size.height) - 6)

                        ZStack(alignment: .topLeading) {
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture { isPresented = false }
                                .accessibilityHidden(true)
                            ComposerUsageCard(threadID: threadID, arrowX: rect.midX - x)
                                .frame(width: width)
                                .frame(height: height, alignment: .bottom)
                                .offset(x: x)
                        }
                        .accessibilityAction(.escape) { isPresented = false }
                    }
                }
            }
            .onChange(of: threadID) { _, _ in isPresented = false }
            .onDisappear { isPresented = false }
    }

}

private struct ComposerUsageCard: View {
    let threadID: String
    let arrowX: CGFloat
    @Environment(CodexService.self) private var codex
    @State private var isRefreshing = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            summary.fixedSize(horizontal: false, vertical: true)
            ScrollView { summary }.scrollBounceBehavior(.basedOnSize)
        }
        .padding(16)
        .padding(.bottom, 8)
        .adaptiveGlass(.regular, in: UsageBubble(arrowX: arrowX))
        .accessibilityAddTraits(.isModal)
        .task {
            if codex.shouldAutoRefreshUsageStatus(threadId: threadID) { await refresh() }
        }
    }

    private var summary: some View {
        UsageStatusSummaryContent(
            contextWindowUsage: codex.contextWindowUsageByThread[threadID] ?? .zero,
            rateLimitBuckets: codex.rateLimitBuckets,
            isLoadingRateLimits: codex.isLoadingRateLimits,
            rateLimitsErrorMessage: codex.rateLimitsErrorMessage,
            creditBalance: codex.accountUsageCredits?.displayBalance ?? String(localized: "Unavailable"),
            contextPlacement: .bottom,
            refreshControl: UsageStatusRefreshControl(
                title: String(localized: "Refresh"), isRefreshing: isRefreshing,
                action: { Task { await refresh() } }
            )
        )
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await codex.refreshUsageStatus(threadId: threadID)
    }

    private struct UsageBubble: Shape {
        let arrowX: CGFloat

        func path(in rect: CGRect) -> Path {
            let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, rect.height - 8))
            let tip = min(max(arrowX, 24), rect.width - 24)
            var path = Path(roundedRect: body, cornerRadius: 20)
            path.move(to: CGPoint(x: tip - 8, y: body.maxY))
            path.addLine(to: CGPoint(x: tip + 8, y: body.maxY))
            path.addLine(to: CGPoint(x: tip, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}
