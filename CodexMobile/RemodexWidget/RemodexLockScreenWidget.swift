// FILE: RemodexLockScreenWidget.swift
// Purpose: Lock Screen / Always-On accessory widget that surfaces the Remodex
//          filled logo. Tapping the widget launches Remodex on the host
//          device. Three accessory families are supported so the user can pick
//          the layout that fits their Lock Screen.
// Layer: Widget Extension

import SwiftUI
import WidgetKit
import ActivityKit

struct RemodexLockScreenEntry: TimelineEntry {
    let date: Date
}

struct RemodexLockScreenProvider: TimelineProvider {
    func placeholder(in context: Context) -> RemodexLockScreenEntry {
        RemodexLockScreenEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (RemodexLockScreenEntry) -> Void) {
        completion(RemodexLockScreenEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RemodexLockScreenEntry>) -> Void) {
        // Static branding widget — no time-based refresh required.
        let timeline = Timeline(entries: [RemodexLockScreenEntry(date: Date())], policy: .never)
        completion(timeline)
    }
}

struct RemodexLockScreenWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: RemodexLockScreenEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                circularBody
            case .accessoryRectangular:
                rectangularBody
            case .accessoryInline:
                inlineBody
            default:
                EmptyView()
            }
        }
        .containerBackground(.clear, for: .widget)
    }

    private var circularBody: some View {
        // Keep the circular accessory as a bare glyph; the Lock Screen slot
        // already supplies the surrounding widget chrome.
        Image("remodex_symbol_medium")
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .widgetAccentable()
    }

    private var rectangularBody: some View {
        HStack(spacing: 8) {
            Image("remodex_symbol_medium")
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: 28, height: 28)
                .widgetAccentable()

            VStack(alignment: .leading, spacing: 0) {
                Text("Remodex")
                    .font(.headline)
                    .lineLimit(1)
                Text("Open Codex chat")
                    .font(.caption)
                    .opacity(0.8)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var inlineBody: some View {
        // Inline accessories collapse to a single line next to the clock; the
        // image is auto-tinted by the system.
        Label("Remodex", image: "remodex_symbol_medium")
    }
}

struct RemodexLockScreenWidget: Widget {
    static let kind = "com.emanueledipietro.Remodex.RemodexWidget.LockScreen"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: RemodexLockScreenProvider()) { entry in
            RemodexLockScreenWidgetView(entry: entry)
        }
        .configurationDisplayName("Remodex")
        .description("Quick access to Remodex from your Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct RemodexDisplayIslandLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RemodexDisplayIslandAttributes.self) { context in
            RemodexDisplayIslandLockScreenView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(RemodexActivityPalette.background)
                .activitySystemActionForegroundColor(RemodexActivityPalette.primary)
                .widgetURL(context.state.primaryThreadURL)
        } dynamicIsland: { context in
            let state = context.state
            let conversations = state.prioritizedConversations
            let primary = conversations.first
            let status = primary?.activityStatus(isStale: context.isStale) ?? .paused

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RemodexDisplayIslandMark()
                        .frame(width: 21, height: 21)
                        .padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RemodexActivityContextLabel(state: state, primary: primary, isStale: context.isStale)
                        .padding(.trailing, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        if let primary {
                            RemodexActivityConversationLink(conversation: primary) {
                                RemodexActivityPrimaryRow(conversation: primary, status: status)
                            }
                        }
                        ForEach(conversations.dropFirst().prefix(1)) { conversation in
                            RemodexActivityConversationLink(conversation: conversation) {
                                HStack(spacing: 8) {
                                    let status = conversation.activityStatus(isStale: context.isStale)
                                    Image(systemName: status.activityIcon)
                                        .foregroundStyle(status.activityTint)
                                        .accessibilityHidden(true)
                                    Text(conversation.title)
                                        .foregroundStyle(RemodexActivityPalette.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    RemodexActivityStatusText(
                                        conversation: conversation,
                                        status: status,
                                        compact: true
                                    )
                                    .foregroundStyle(RemodexActivityPalette.secondary)
                                }
                                .font(.caption)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)
                }
            } compactLeading: {
                RemodexDisplayIslandMark()
                    .padding(.vertical, 2)
            } compactTrailing: {
                Image(systemName: status.activityIcon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(status.activityTint)
                    .accessibilityLabel(Text(status.activityLabel))
            } minimal: {
                RemodexDisplayIslandMark()
                    .accessibilityLabel(Text(status.activityLabel))
                    .padding(.vertical, 2)
            }
            .keylineTint(status.activityTint)
            .widgetURL(state.primaryThreadURL)
        }
        .supplementalActivityFamilies([.small])
    }
}

private enum RemodexActivityPalette {
    // The lock-screen card uses an opaque dark surface in both appearances.
    // Pair it with fixed foreground colors since the widget host may use light mode.
    static let background = Color(red: 0.10, green: 0.105, blue: 0.115)
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.76)
}

private struct RemodexDisplayIslandLockScreenView: View {
    @Environment(\.activityFamily) private var activityFamily
    let state: RemodexDisplayIslandAttributes.ContentState
    let isStale: Bool

    var body: some View {
        let primary = state.prioritizedConversations.first
        if activityFamily == .small {
            RemodexWatchActivityView(state: state, primary: primary, isStale: isStale)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    RemodexDisplayIslandMark()
                        .frame(width: 17, height: 17)
                        .accessibilityHidden(true)
                    Text("Remodex")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(RemodexActivityPalette.primary)
                    Spacer(minLength: 6)
                    RemodexActivityContextLabel(state: state, primary: primary, isStale: isStale)
                }
                if let primary {
                    RemodexActivityPrimaryRow(
                        conversation: primary,
                        status: primary.activityStatus(isStale: isStale)
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }
}

private struct RemodexWatchActivityView: View {
    let state: RemodexDisplayIslandAttributes.ContentState
    let primary: RemodexDisplayIslandConversation?
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                RemodexDisplayIslandMark()
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)
                Text("Remodex")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(RemodexActivityPalette.primary)
                Spacer(minLength: 4)
                RemodexActivityContextLabel(state: state, primary: primary, isStale: isStale)
            }

            if let primary {
                let status = primary.activityStatus(isStale: isStale)
                HStack(spacing: 8) {
                    Image(systemName: status.activityIcon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(status.activityTint)
                        .frame(width: 24, height: 24)
                        .background(status.activityTint.opacity(0.16), in: Circle())
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        RemodexActivityStatusText(conversation: primary, status: status, compact: true)
                            .foregroundStyle(RemodexActivityPalette.primary)
                        Text(primary.title)
                            .font(.caption2)
                            .foregroundStyle(RemodexActivityPalette.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(RemodexDisplayIslandConversationState.paused.activityShortLabel)
                    .font(.caption)
                    .foregroundStyle(RemodexActivityPalette.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private struct RemodexActivityPrimaryRow: View {
    let conversation: RemodexDisplayIslandConversation
    let status: RemodexDisplayIslandConversationState

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: status.activityIcon)
                .font(.headline)
                .foregroundStyle(status.activityTint)
                .frame(width: 34, height: 34)
                .background(status.activityTint.opacity(0.15), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                RemodexActivityStatusText(conversation: conversation, status: status)
                    .foregroundStyle(RemodexActivityPalette.primary)
                Text(conversation.title)
                    .font(.subheadline)
                    .foregroundStyle(RemodexActivityPalette.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(RemodexActivityPalette.secondary)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RemodexActivityStatusText: View {
    @Environment(\.redactionReasons) private var redactionReasons
    let conversation: RemodexDisplayIslandConversation
    let status: RemodexDisplayIslandConversationState
    var compact = false

    var body: some View {
        if status.isRunningLike,
           !redactionReasons.contains(.privacy),
           let preview = conversation.preview {
            Group {
                switch preview.source {
                case .reasoning: Text(verbatim: preview.text)
                case .response: Text("AI response · \(preview.text)")
                }
            }
            .font(compact ? .caption : .subheadline.weight(.semibold))
            .lineLimit(compact ? 1 : 2)
            .privacySensitive()
        } else {
            Text(compact ? status.activityShortLabel : status.activityLabel)
                .font(compact ? .caption : .headline)
                .lineLimit(1)
        }
    }
}

private struct RemodexActivityContextLabel: View {
    let state: RemodexDisplayIslandAttributes.ContentState
    let primary: RemodexDisplayIslandConversation?
    let isStale: Bool

    var body: some View {
        Group {
            if isStale {
                Text("Updated \(state.updatedAt, style: .relative) ago")
            } else if primary?.resolvedState?.isRunningLike == true {
                if let startedAt = primary?.runningStartedAt {
                    Text(startedAt, style: .timer)
                        .monospacedDigit()
                }
            } else if state.visibleRunningCount > 0 {
                Text("Other runs · \(state.visibleRunningCount)")
            }
        }
        .font(.caption)
        .foregroundStyle(RemodexActivityPalette.secondary)
        .lineLimit(1)
    }
}

private struct RemodexActivityConversationLink<Content: View>: View {
    let conversation: RemodexDisplayIslandConversation
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let url = conversation.threadURL {
            Link(destination: url, label: content)
        } else {
            content()
        }
    }
}

private extension RemodexDisplayIslandConversation {
    func activityStatus(isStale: Bool) -> RemodexDisplayIslandConversationState {
        guard let state = resolvedState else { return .paused }
        return isStale && state.isRunningLike ? .paused : state
    }
}

private extension RemodexDisplayIslandConversationState {
    var activityLabel: LocalizedStringKey {
        switch self {
        case .failed: "Job failed"
        case .ready: "Ready to view"
        case .finishing: "Writing final response"
        case .running: "Processing"
        case .paused: "Waiting for an update"
        }
    }

    var activityShortLabel: LocalizedStringKey {
        switch self {
        case .failed: "Failed"
        case .ready: "Completed"
        default: activityLabel
        }
    }

    var activityIcon: String {
        switch self {
        case .failed: "exclamationmark.circle.fill"
        case .ready: "checkmark.circle.fill"
        case .finishing: "text.bubble"
        case .running: "circle.dotted"
        case .paused: "clock"
        }
    }

    var activityTint: Color {
        switch self {
        case .failed: Color(red: 1, green: 0.54, blue: 0.51)
        case .ready: Color(red: 0.43, green: 0.73, blue: 1)
        case .running, .finishing: RemodexActivityPalette.primary
        case .paused: RemodexActivityPalette.secondary
        }
    }
}

private struct RemodexDisplayIslandMark: View {
    var body: some View {
        // Use the same filled Remodex symbol as the in-app logo and the Lock
        // Screen widget (remodex_symbol_medium) instead of the outline glyph so
        // the Live Activity stays visually consistent with the rest of the app.
        Image("remodex_symbol_medium")
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .foregroundStyle(.white)
    }
}

#if DEBUG
#Preview("Circular", as: .accessoryCircular) {
    RemodexLockScreenWidget()
} timeline: {
    RemodexLockScreenEntry(date: Date())
}

#Preview("Rectangular", as: .accessoryRectangular) {
    RemodexLockScreenWidget()
} timeline: {
    RemodexLockScreenEntry(date: Date())
}

#Preview("Inline", as: .accessoryInline) {
    RemodexLockScreenWidget()
} timeline: {
    RemodexLockScreenEntry(date: Date())
}
#endif
