const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const test = require("node:test");
const { sliceSwiftBetween } = require("./helpers/swift-slice");

test("iOS routes threads and labels projects using paths from the paired host", {
  skip: process.platform !== "darwin" ? "requires the macOS Swift compiler" : false,
  timeout: 180000,
}, (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-host-paths-"));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const mobile = path.resolve(__dirname, "../../CodexMobile/CodexMobile");
  const turns = fs.readFileSync(path.join(mobile, "Services/CodexService+ThreadsTurns.swift"), "utf8");
  const file = path.join(directory, "ProjectBinding.swift");
  const bindingSlice = sliceSwiftBetween(turns, "enum CodexThreadStartProjectBinding {", "struct ThreadCatalogSnapshot", "CodexThreadStartProjectBinding");
  const preview = fs.readFileSync(path.join(mobile, "Views/Turn/Messages/WorkspaceImagePreview.swift"), "utf8");
  const linksSlice = sliceSwiftBetween(preview, "enum WorkspaceFileLinkResolver {", "private struct WorkspacePreviewChromeButton:", "WorkspaceFileLinkResolver");
  const downloads = fs.readFileSync(path.join(mobile, "Services/CodexService+WorkspaceDownloads.swift"), "utf8");
  const downloadSlice = sliceSwiftBetween(downloads, "nonisolated struct WorkspaceFileDownload", "private struct WorkspaceFileChunk", "WorkspaceFileDownload");
  const routing = fs.readFileSync(path.join(mobile, "Services/CodexService+ThreadProjectRouting.swift"), "utf8");
  const routingSlice = sliceSwiftBetween(routing, "    func applyingAuthoritativeProjectPath(", "    // Lets tool-call telemetry", "applyingAuthoritativeProjectPath");
  const terminal = fs.readFileSync(path.join(mobile, "Services/Terminal/CodexService+Terminal.swift"), "utf8");
  const shellSlice = sliceSwiftBetween(terminal, "    private func shellChangeDirectoryCommand(", "    private func terminalErrorText(", "shellChangeDirectoryCommand");
  fs.writeFileSync(file, [
    "import Foundation", bindingSlice, linksSlice, downloadSlice,
    "extension RoutingState {", routingSlice, shellSlice,
    "func directoryCommand(_ path: String) -> String? { shellChangeDirectoryCommand(for: path) }", "}",
  ].join("\n"));
  const binary = path.join(directory, "remote-paths");
  execFileSync("xcrun", ["swiftc", "-parse-as-library",
    ...["CodexThread", "CodexRuntimeSettings", "RemoteHostPath", "String+PathDisplayName", "JSONValue", "RPCMessage"]
      .map(name => path.join(mobile, "Models", name + ".swift")),
    file, path.join(mobile, "Views/Turn/Git/TurnWorktreeRouting.swift"),
    path.join(__dirname, "fixtures/remote-paths-harness.swift"), "-o", binary], { timeout: 150000 });
  const result = execFileSync(binary, { encoding: "utf8", timeout: 10000 });
  assert.equal(result.trim(), "remote path checks passed");
});
