// Presents Codex visualization fragments as an offline, read-only preview.
import Foundation
import SwiftUI
import WebKit

nonisolated enum AssistantVisualizationLink {
    static let scheme = "remodex-visualization"
    private static let directive = try? NSRegularExpression(pattern: #"\x{E200}visualize\x{E202}([^\x{E201}]+)\x{E201}"#)

    static func replacingDirectives(in line: String, label: String) -> String {
        guard line.contains("\u{e200}visualize\u{e202}"), let directive else { return line }
        let source = line as NSString
        let result = NSMutableString(string: line)
        let protectedRanges = TurnMessageRegexCache.inlineCodeRanges(in: line)
        for match in directive.matches(in: line, range: NSRange(location: 0, length: source.length)).reversed() {
            guard !TurnMessageRegexCache.rangeOverlaps(match.range, protectedRanges: protectedRanges),
                  let json = source.substring(with: match.range(at: 1)).data(using: .utf8),
                  let payload = try? JSONDecoder().decode(Directive.self, from: json),
                  isHTMLPath(payload.path),
                  let escaped = payload.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))
            else { continue }
            result.replaceCharacters(in: match.range, with: "[\(label)](\(scheme)://preview?path=\(escaped))")
        }
        return result as String
    }

    static func path(from url: URL) -> String? {
        guard url.scheme == scheme, url.host == "preview",
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
              isHTMLPath(path) else { return nil }
        return path
    }

    private static func isHTMLPath(_ path: String) -> Bool {
        path.utf8.count <= 4096 && path.lowercased().hasSuffix(".html")
            && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private struct Directive: Decodable { let path: String }
}

struct AssistantVisualizationPreviewRequest: Identifiable {
    let path: String
    let threadID: String

    var id: String { "\(threadID)|\(path)" }
}

struct AssistantVisualizationPreviewScreen: View {
    @Environment(CodexService.self) private var codex
    @Environment(\.dismiss) private var dismiss
    @State private var html: String?
    @State private var errorMessage: String?

    let request: AssistantVisualizationPreviewRequest

    var body: some View {
        NavigationStack {
            Group {
                if let html {
                    AssistantVisualizationWebView(fragment: html)
                } else if let errorMessage {
                    ContentUnavailableView {
                        Label("Visualization unavailable", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") { Task { await load() } }
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Static visualization preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .task(id: request.id) { await load() }
    }

    private func load() async {
        errorMessage = nil
        do {
            let response = try await codex.sendRequest(method: "workspace/readVisualization", params: .object([
                "path": .string(request.path),
                "threadId": .string(request.threadID)
            ]))
            guard let fragment = response.result?.objectValue?["content"]?.stringValue, !fragment.isEmpty else {
                errorMessage = String(localized: "This visualization is unavailable. Open the conversation in Codex on the paired host.")
                return
            }
            html = fragment
        } catch CodexServiceError.rpcError(let rpc) {
            guard !Task.isCancelled else { return }
            let code = rpc.data?.objectValue?["errorCode"]?.stringValue
            if ["visualization_path_not_allowed", "visualization_unavailable", "unknown_method"].contains(code ?? "")
                || rpc.code == -32601 {
                do {
                    let file = try await codex.readWorkspaceTextFile(path: request.path, cwd: nil, threadID: request.threadID)
                    if let content = file.content, !content.isEmpty {
                        html = content
                        return
                    }
                } catch CodexServiceError.rpcError(let failure) {
                    errorMessage = WorkspaceFileError.displayMessage(for: failure)
                    return
                } catch {
                    if !Task.isCancelled { errorMessage = error.localizedDescription }
                    return
                }
            }
            switch code {
            case "unknown_method":
                errorMessage = String(localized: "Update the Remodex bridge on the paired host to preview visualizations.")
            case "visualization_too_large":
                errorMessage = String(localized: "This visualization is too large to preview on the phone. Open it in Codex on the paired host.")
            default:
                errorMessage = String(localized: "This visualization is unavailable. Open the conversation in Codex on the paired host.")
            }
        } catch {
            if !Task.isCancelled {
                errorMessage = String(localized: "This visualization is unavailable. Open the conversation in Codex on the paired host.")
            }
        }
    }
}

private struct AssistantVisualizationWebView: UIViewRepresentable {
    let fragment: String

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(Self.document(containing: fragment), baseURL: nil)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    func makeCoordinator() -> NavigationPolicy { NavigationPolicy() }

    // Reveal desktop carousel variants without running the document's scripts or loading remote assets.
    private static func document(containing fragment: String) -> String {
        """
        <!doctype html><html><head><meta charset="UTF-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
          :root { color-scheme: light dark; }
          body { margin: 14px; font: 16px system-ui; color: CanvasText; background: Canvas; }
          .viz-carousel > [data-variant][hidden] { display: block !important; }
          .viz-carousel > [data-variant]::before { content: attr(data-variant); display: block; font-weight: 650; }
          .viz-carousel > [data-variant] + [data-variant] { margin-top: 12px; }
          img, svg, canvas { max-width: 100%; }
        </style></head><body>\(fragment)</body></html>
        """
    }

    final class NavigationPolicy: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            navigationAction.navigationType == .other && navigationAction.request.url?.absoluteString == "about:blank"
                ? .allow : .cancel
        }
    }
}
