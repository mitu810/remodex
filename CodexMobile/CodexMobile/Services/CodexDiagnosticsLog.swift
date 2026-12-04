// FILE: CodexDiagnosticsLog.swift
// Purpose: Captures redacted connection, pairing, and secure-transport diagnostics in OSLog and an in-app ring buffer.
// Layer: Service helper
// Exports: CodexDiagnosticsLog
// Depends on: Foundation, OSLog

import Foundation
import OSLog

enum CodexDiagnosticsLogLevel: String, Sendable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

enum CodexDiagnosticsLog {
    private static let maxEntries = 250
    private static let lock = NSLock()
    private static var entries: [String] = []
    private static let osLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.remodex.CodexMobile",
        category: "connection"
    )
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated static func record(
        category: String,
        level: CodexDiagnosticsLogLevel = .info,
        _ message: String
    ) {
        let timestamp = timestampFormatter.string(from: Date())
        let line = "\(timestamp) [\(level.rawValue)][\(category)] \(message)"

        lock.lock()
        entries.append(line)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        lock.unlock()

        switch level {
        case .info:
            osLogger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warning:
            osLogger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error:
            osLogger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }
    }

    nonisolated static func snapshotLines() -> [String] {
        lock.lock()
        let copy = entries
        lock.unlock()
        return copy
    }

    nonisolated static func formattedDump(
        connectionPhase: String? = nil,
        lastError: String? = nil,
        relayURL: String? = nil
    ) -> String {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        var header: [String] = [
            "Remodex iOS Diagnostics (v\(appVersion) build \(buildNumber))",
        ]
        if let connectionPhase {
            header.append("Phase: \(connectionPhase)")
        }
        if let relayURL {
            header.append("Relay: \(redactRelayURL(relayURL))")
        }
        if let lastError, !lastError.isEmpty {
            header.append("LastError: \(lastError)")
        }
        header.append("---")
        let lines = snapshotLines()
        if lines.isEmpty {
            header.append("(no connection events recorded yet)")
        } else {
            header.append(contentsOf: lines)
        }
        return header.joined(separator: "\n")
    }

    // Hides bearer-like relay session ids from diagnostic exports while keeping host and route shape visible.
    nonisolated static func redactRelayURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "[empty]" }
        guard var components = URLComponents(string: trimmed) else {
            return "[invalid-url]"
        }
        var segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segments.count >= 2 && segments[0] == "relay" {
            segments[1] = "[session]"
            components.path = "/" + segments.joined(separator: "/")
        } else if !segments.isEmpty {
            segments[segments.count - 1] = "[session]"
            components.path = "/" + segments.joined(separator: "/")
        }
        return components.string ?? "[invalid-url]"
    }
}
