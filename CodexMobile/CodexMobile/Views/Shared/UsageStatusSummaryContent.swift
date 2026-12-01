// FILE: UsageStatusSummaryContent.swift
// Purpose: Shared usage + rate-limit summary used by status, settings, and context popovers.
// Layer: View Component
// Exports: UsageStatusSummaryContent, UsageStatusRefreshControl
// Depends on: SwiftUI, ContextWindowUsage, CodexRateLimitStatus

import SwiftUI

struct UsageStatusRefreshControl {
    let title: String
    let isRefreshing: Bool
    let action: () -> Void
}

struct UsageStatusSummaryContent: View {
    enum ContextPlacement {
        case top
        case bottom
    }

    let contextWindowUsage: ContextWindowUsage?
    let showsContextWindowSection: Bool
    let rateLimitBuckets: [CodexRateLimitBucket]
    let isLoadingRateLimits: Bool
    let rateLimitsErrorMessage: String?
    let creditBalance: String?
    let contextPlacement: ContextPlacement
    let showsRateLimitHeader: Bool
    let refreshControl: UsageStatusRefreshControl?

    init(
        contextWindowUsage: ContextWindowUsage?,
        showsContextWindowSection: Bool = true,
        rateLimitBuckets: [CodexRateLimitBucket],
        isLoadingRateLimits: Bool,
        rateLimitsErrorMessage: String?,
        creditBalance: String? = nil,
        contextPlacement: ContextPlacement = .top,
        showsRateLimitHeader: Bool = true,
        refreshControl: UsageStatusRefreshControl? = nil
    ) {
        self.contextWindowUsage = contextWindowUsage
        self.showsContextWindowSection = showsContextWindowSection
        self.rateLimitBuckets = rateLimitBuckets
        self.isLoadingRateLimits = isLoadingRateLimits
        self.rateLimitsErrorMessage = rateLimitsErrorMessage
        self.creditBalance = creditBalance
        self.contextPlacement = contextPlacement
        self.showsRateLimitHeader = showsRateLimitHeader
        self.refreshControl = refreshControl
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsContextWindowSection && contextPlacement == .top {
                contextSection
            }

            if showsDividerBeforeRateLimits {
                Divider()
            }

            rateLimitsSection

            if let creditBalance {
                LabeledContent("Credit balance") {
                    Text(verbatim: creditBalance).monospacedDigit()
                }
                .font(AppFont.callout())
            }

            if showsContextWindowSection && contextPlacement == .bottom {
                Divider()
                contextSection
            }
        }
    }

    // ─── Shared Sections ────────────────────────────────────────

    private var showsDividerBeforeRateLimits: Bool {
        guard showsContextWindowSection, contextPlacement == .top else { return false }
        return !rateLimitRows.isEmpty || isLoadingRateLimits || !(rateLimitsErrorMessage?.isEmpty ?? true)
    }

    private var rateLimitsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsRateLimitHeader {
                HStack {
                    Text("Rate limits")
                        .font(AppFont.subheadline(weight: .semibold))

                    Spacer(minLength: 12)

                    if isLoadingRateLimits && refreshControl?.isRefreshing != true {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if let refreshControl {
                        refreshButton(refreshControl)
                    }
                }
            }

            if !rateLimitRows.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(rateLimitRows) { row in
                        rateLimitRow(row)
                    }
                }
            } else if let rateLimitsErrorMessage, !rateLimitsErrorMessage.isEmpty {
                Text(rateLimitsErrorMessage)
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            } else if isLoadingRateLimits {
                Text("Loading current limits...")
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            } else {
                Text("Rate limits are unavailable for this account.")
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var contextSection: some View {
        let displayUsage = contextWindowUsage ?? .zero

        return VStack(alignment: .leading, spacing: 12) {
            Text("Context window")
                .font(AppFont.subheadline(weight: .semibold))

            contextMetrics(displayUsage)

            progressBar(progress: displayUsage.fractionUsed)
        }
    }

    @ViewBuilder
    private func contextMetrics(_ usage: ContextWindowUsage) -> some View {
        if usage.tokenLimit > 0 {
            let remaining = Text("\(usage.percentRemaining)% left")
                .font(AppFont.mono(.callout))
            let used = compactTokenCount(usage.tokensUsed)
            let limit = compactTokenCount(usage.tokenLimit)
            let counts = Text("Used \(used) / \(limit) tokens")
                .font(AppFont.mono(.caption))
                .foregroundStyle(.secondary)

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    remaining
                    counts
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .leading, spacing: 4) {
                    remaining
                    counts
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text("0 used")
                .font(AppFont.mono(.callout))
        }
    }

    // ─── Row Rendering ──────────────────────────────────────────

    private var rateLimitRows: [CodexRateLimitDisplayRow] {
        CodexRateLimitBucket.visibleDisplayRows(from: rateLimitBuckets)
    }

    private func refreshButton(_ refreshControl: UsageStatusRefreshControl) -> some View {
        Button(action: refreshControl.action) {
            HStack(spacing: 4) {
                if refreshControl.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    RemodexIcon.image(systemName: "arrow.clockwise")
                        .font(AppFont.system(size: 11, weight: .medium))
                }

                Text(refreshControl.isRefreshing ? "Refreshing..." : refreshControl.title)
                    .font(AppFont.subheadline())
            }
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .disabled(refreshControl.isRefreshing)
    }

    private func rateLimitRow(_ row: CodexRateLimitDisplayRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(row.label)
                    .font(AppFont.mono(.callout))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 12)

                Text("\(row.window.remainingPercent)% left")
                    .font(AppFont.mono(.callout))
                    .foregroundStyle(.primary)

            }

            progressBar(progress: Double(row.window.clampedUsedPercent) / 100)
            if let resetText = resetLabel(for: row.window) {
                Text(resetText)
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func progressBar(progress: Double) -> some View {
        let clampedProgress = min(max(progress, 0), 1)

        return GeometryReader { geometry in
            let totalWidth = max(geometry.size.width, 1)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.1))

                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary)
                    .frame(width: totalWidth * CGFloat(clampedProgress))
            }
        }
        .frame(height: 14)
    }

    // ─── Formatting Helpers ─────────────────────────────────────

    private func compactTokenCount(_ count: Int) -> String {
        switch count {
        case 1_000_000...:
            let value = Double(count) / 1_000_000
            return value.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(value))M"
                : String(format: "%.1fM", value)
        case 1_000...:
            let value = Double(count) / 1_000
            return value.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(value))K"
                : String(format: "%.1fK", value)
        default:
            return groupedTokenCount(count)
        }
    }

    private func groupedTokenCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    private func resetLabel(for window: CodexRateLimitWindow) -> String? {
        guard let resetsAt = window.resetsAt else { return nil }

        let date = resetsAt.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Resets at \(date)")
    }
}
