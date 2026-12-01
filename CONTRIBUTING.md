# Contributing to Remodex

I am not actively accepting contributions right now.

This project is very early. Things change fast, priorities shift, and I'm still figuring out the right direction. If you open a PR or issue, there's a good chance I close it, defer it, or never get to it. That's not personal — I just need to stay focused.

## If you still want to contribute

Read this whole file first.

### What I'm most likely to accept

- Small, focused bug fixes
- Small reliability or performance improvements
- Typo and documentation fixes

### What I'm least likely to accept

- Large PRs
- Drive-by feature work
- Opinionated rewrites or refactors
- Scope expansion I didn't ask for

### Before opening a PR

- **Open an issue first** for anything non-trivial. Describe the problem, not your solution.
- Keep changes minimal. One fix per PR.
- Explain exactly what changed and exactly why.
- If it touches UI, include a screenshot or video.

Opening a PR does not create an obligation on my side. I may close it. I may ignore it. I may take the idea and implement it differently. That's how early-stage projects work.

---

## Local Development Setup

### Prerequisites

- **Node.js** v20.8+
- **[Codex CLI](https://github.com/openai/codex)** installed and working
- **[Codex desktop app](https://openai.com/index/codex/)** (optional — for viewing threads on Mac)
- **macOS, Windows or Linux** for bridge development; macOS for the iOS build and AppleScript refresh
- **Xcode 26 or newer with the iOS SDK** (for building the iOS app)
- **iPhone** with the Remodex app (or built from source)

### Bridge setup

```sh
# Clone the repo
git clone https://github.com/mitu810/remodex.git
cd remodex

# Start a local relay + bridge together
./run-local-remodex.sh
```

The launcher is a macOS convenience path. Native Windows/Linux setup is documented in [Docs/self-hosting.md](Docs/self-hosting.md); Windows does not use WSL.

This launcher:
1. Spawns a Codex `app-server` process
2. Starts a local relay on `/relay/{sessionId}`
3. Points the bridge at that relay
4. Prints a QR code in your terminal for the initial trust bootstrap

If you only want the bridge process:

```sh
cd phodex-bridge
npm install
REMODEX_RELAY="ws://localhost:9000/relay" npm start
```

That runs `remodex up`, which:
1. Spawns a Codex `app-server` process
2. Connects to the configured relay
3. Starts the native background bridge service (launchd, a Windows user task, or systemd --user)
4. Prints a QR code in your terminal when first-time pairing or recovery is needed

Scan the QR code with the Remodex iOS app to trust that computer.

### iOS app setup

```sh
cd CodexMobile
open CodexMobile.xcodeproj
```

1. Select the `CodexMobile` scheme. In **Signing & Capabilities**, select your team for the app and the widget. Use bundle identifiers your team can provision, with the widget identifier prefixed by the app identifier. Reuse the same identifiers and signing team for subsequent installs of the same local app.
2. Select your iPhone and run the app with **Cmd+R**. For an interface-only check, select a simulator.
3. Keep any device-signed IPA in your local delivery folder. Check the main app's `CFBundleVersion`, provisioning profile validity, and code signature before sharing it with the owner of the provisioned device.

The app uses SwiftUI and the current project target is iOS 18.6.

For a locally signed IPA transferred to an installation tool, the ZIP should contain `Payload/<App>.app` at its root. Use `ditto -c -k --norsrc --noextattr --noqtn --keepParent Payload <name>.ipa` from the staging directory to exclude AppleDouble files such as `._CodexMobile.app`. Validate the archive and the app signature after extraction. The GitHub Actions unsigned IPA is a build artifact and needs device signing before installation.

The Xcode project uses Swift Package Manager for its dependencies, including RevenueCat, Citadel, RemodexTextKit, Runestone, and TreeSitterLanguages. Let Xcode resolve these packages before building. The checked-in [Package.resolved](CodexMobile/CodexMobile.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) records the resolved package revisions. Keep private relay overrides in the ignored `CodexMobile/BuildSupport/PrivateOverrides.xcconfig` file.

### Testing a full local session

1. Start the local launcher: `./run-local-remodex.sh`
2. Open the iOS app and scan the QR code
3. Create a new thread from the app
4. Send a message — you should see Codex respond in real-time
5. Try git operations from the phone (commit, push, branch switching)
6. Reopen the app and verify that the trusted reconnect path is used instead of forcing a fresh QR immediately

### Environment variables

For OSS/local development, prefer the launcher above. If you want to point the bridge process at your own relay manually without the launcher, export `REMODEX_RELAY` in your shell:

```sh
# Connect to an existing Codex instance instead of spawning one
REMODEX_CODEX_ENDPOINT=ws://localhost:8080 npm start

# Use your own self-hosted relay endpoint (`ws://` is unencrypted)
REMODEX_RELAY="ws://localhost:9000/relay" npm start

# Enable auto-refresh of Codex.app on Mac
REMODEX_REFRESH_ENABLED=true npm start
```

### Project structure

```
remodex/
├── phodex-bridge/          # Node.js CLI bridge (npm package)
│   ├── bin/remodex.js      # CLI entrypoint
│   └── src/
│       ├── bridge.js               # Core relay + message forwarding
│       ├── codex-transport.js      # Spawn vs WebSocket abstraction
│       ├── codex-desktop-refresher.js  # Debounced Codex.app refresh
│       ├── git-handler.js          # Git command execution from phone
│       ├── workspace-handler.js    # Workspace/cwd management
│       ├── session-state.js        # Thread persistence (~/.remodex/)
│       ├── rollout-watch.js        # Thread event log tailing
│       └── qr.js                   # QR code generation
│
├── CodexMobile/            # Xcode project root
│   ├── CodexMobile/        # App source target
│   │   ├── Services/       # Core services
│   │   │   ├── CodexService.swift              # Main service coordinator
│   │   │   ├── CodexService+Connection.swift   # WebSocket connection
│   │   │   ├── CodexService+Incoming.swift     # Message handling
│   │   │   ├── CodexService+Messages.swift     # Message composition
│   │   │   ├── CodexService+History.swift      # Thread history
│   │   │   ├── CodexService+ThreadsTurns.swift # Thread/turn management
│   │   │   ├── GitActionsService.swift         # Git operations
│   │   │   └── AppEnvironment.swift            # Runtime config
│   │   ├── Views/          # SwiftUI views
│   │   │   ├── Turn/       # Message timeline + composer
│   │   │   ├── Sidebar/    # Project/thread navigation
│   │   │   └── Home/       # Home + onboarding
│   │   └── Models/         # Data models
│   ├── CodexMobileTests/   # Unit tests
│   ├── CodexMobileUITests/ # UI tests
│   └── BuildSupport/       # Build support files
```

### Native bridge checks

`npm test` in `phodex-bridge` runs the Node suite. Use `node --test --test-concurrency=1 ./test/*.test.js` if parallel Swift harness compilation overloads your Mac. These Foundation harnesses do not run Xcode tests. Run `npm test` in `relay` for the transport suite.

CI runs the full bridge suite on Linux and targeted native runtime/service suites on Windows and macOS. Linux also validates the generated unit with `systemd-analyze verify`. These checks do not replace actual Windows/Linux phone pairing, service startup, reboot and reconnect validation.

### Code style

- **Bridge**: CommonJS, no transpilation, no TypeScript. Keep it simple.
- **iOS**: SwiftUI, async/await, MainActor isolation. Follow existing patterns.
- No linter or formatter is enforced — just match what's already there.

### Trust model

- The first QR pairing is possession-based: it contains the relay URL and a live session ID.
- After that first handshake, the iPhone stores a trusted Mac record and can ask the relay for the Mac's current live session again.
- Set `REMODEX_RELAY` to a relay you control when you are not using the local launcher, or pass the relay URL to the launcher with `--relay-url`. Use `wss://` when you want TLS in transit.
- Remodex uses an authenticated end-to-end encrypted transport after pairing completes. The relay code is public for inspection, but deployed relay details should stay in private config.
- Background registration is platform-specific: preserve launchd behavior, use a current-user Windows task, and use systemd --user on Linux. Keep coordination in the shared service layer. Test adapters without registering real services; reserve live registration and phone pairing for explicit host validation.
