// FILE: RemodexLaunchIntent.swift
// Purpose: OpenIntent used by the Control Center quick-launch button to bring
//          Remodex to the foreground. This file is compiled into both the app
//          and widget targets because Control Widgets require that membership
//          before an intent can open the parent app.
// Layer: Widget Extension

import ActivityKit
import AppIntents
import Foundation

enum RemodexLaunchTarget: String, AppEnum {
    case home

    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Remodex")
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .home: "Remodex"
    ]
}

struct RemodexLaunchIntent: OpenIntent {
    static var title: LocalizedStringResource = "Open Remodex"
    static var description = IntentDescription("Brings Remodex to the foreground.")

    @Parameter(title: "Target")
    var target: RemodexLaunchTarget

    init() {
        self.target = .home
    }

    init(target: RemodexLaunchTarget) {
        self.target = target
    }
}

// Single vocabulary for Live Activity conversation states; the wire format stays
// String (Codable content state), so coordinator and widget construct/compare
// through this enum instead of raw literals.
enum RemodexDisplayIslandConversationState: String, Sendable {
    case running = "Running"
    case finishing = "Finishing"
    case ready = "Ready"
    case failed = "Failed"
    case paused = "Paused"

    var isRunningLike: Bool {
        self == .running || self == .finishing
    }
}

struct RemodexDisplayIslandConversation: Codable, Hashable, Identifiable, Sendable {
    struct Preview: Codable, Hashable, Sendable {
        enum Source: String, Codable, Sendable {
            case reasoning, response
        }

        let source: Source
        let text: String
    }

    let id: String
    let title: String
    let detail: String
    let state: String
    var runningStartedAt: Date?
    var preview: Preview?

    var resolvedState: RemodexDisplayIslandConversationState? {
        RemodexDisplayIslandConversationState(rawValue: state)
    }

    var threadURL: URL? {
        var components = URLComponents()
        components.scheme = "phodex"
        components.host = "thread"
        components.percentEncodedPath = "/" + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)
        return components.url
    }
}

struct RemodexDisplayIslandAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var runningConversations: [RemodexDisplayIslandConversation]
        var completedConversations: [RemodexDisplayIslandConversation]
        var failedConversations: [RemodexDisplayIslandConversation]
        var updatedAt: Date
        var runningConversationCount: Int? = nil

        var prioritizedConversations: [RemodexDisplayIslandConversation] {
            failedConversations + completedConversations
                + runningConversations.filter { $0.resolvedState == .finishing }
                + runningConversations.filter { $0.resolvedState != .finishing }
        }

        var visibleRunningCount: Int {
            runningConversationCount ?? runningConversations.count
        }

        var primaryThreadURL: URL? {
            prioritizedConversations.first?.threadURL
        }
    }

    let title: String
}
