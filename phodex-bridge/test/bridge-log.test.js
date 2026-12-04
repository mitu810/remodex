// FILE: bridge-log.test.js
// Purpose: Verifies bridge log formatting, relay session redaction, and `remodex logs` CLI output.

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { formatBridgeLogLine, redactRelayUrl } = require("../src/bridge-log");
const { main: runRemodexMain } = require("../bin/remodex");

test("formatBridgeLogLine prepends an ISO timestamp and [remodex] prefix", () => {
  const fixedNow = () => new Date("2026-12-04T06:00:00.123Z");
  assert.equal(
    formatBridgeLogLine("connected", { now: fixedNow }),
    "2026-12-04T06:00:00.123Z [remodex] connected"
  );
});

test("redactRelayUrl hides session ids while preserving host and route shape", () => {
  assert.equal(
    redactRelayUrl("wss://linux.example.com/relay/secret-session-123"),
    "wss://linux.example.com/relay/[session]"
  );
  assert.equal(
    redactRelayUrl("ws://127.0.0.1:9000/secret-session-123"),
    "ws://127.0.0.1:9000/[session]"
  );
  assert.equal(redactRelayUrl(""), "[unconfigured-relay]");
});

test("remodex logs reads tail lines from bridge logs and hints journalctl on missing Linux logs", async () => {
  const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-logs-test-"));
  const previousStateDir = process.env.REMODEX_DEVICE_STATE_DIR;
  process.env.REMODEX_DEVICE_STATE_DIR = stateDir;

  try {
    const missingLogs = [];
    await runRemodexMain({
      argv: ["node", "remodex", "logs"],
      platform: "linux",
      consoleImpl: {
        log: (line) => missingLogs.push(line),
        error: () => {},
      },
      exitImpl: () => {},
    });
    assert.ok(missingLogs.some((line) => line.includes("No stdout log file found")));
    assert.ok(missingLogs.some((line) => line.includes("journalctl --user -u remodex-bridge.service")));

    const logsDir = path.join(stateDir, "logs");
    fs.mkdirSync(logsDir, { recursive: true });
    fs.writeFileSync(
      path.join(logsDir, "bridge.stdout.log"),
      "line-1\nline-2\nline-3\nline-4\n",
      "utf8"
    );
    fs.writeFileSync(
      path.join(logsDir, "bridge.stderr.log"),
      "err-1\nerr-2\n",
      "utf8"
    );

    const stdoutLines = [];
    await runRemodexMain({
      argv: ["node", "remodex", "logs", "--lines", "2"],
      platform: "linux",
      consoleImpl: {
        log: (line) => stdoutLines.push(line),
        error: () => {},
      },
      exitImpl: () => {},
    });
    assert.deepEqual(stdoutLines.slice(-2), ["line-3", "line-4"]);

    const stderrLines = [];
    await runRemodexMain({
      argv: ["node", "remodex", "logs", "--stderr", "--lines=1"],
      platform: "linux",
      consoleImpl: {
        log: (line) => stderrLines.push(line),
        error: () => {},
      },
      exitImpl: () => {},
    });
    assert.deepEqual(stderrLines.slice(-1), ["err-2"]);
  } finally {
    if (previousStateDir === undefined) {
      delete process.env.REMODEX_DEVICE_STATE_DIR;
    } else {
      process.env.REMODEX_DEVICE_STATE_DIR = previousStateDir;
    }
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});
