# Contributing to Kanso Dictate

Development documentation extracted from the README so the README stays focused on features, configuration, and usage. Everything here is for working on the code itself.

## Build from Source

Prerequisites: macOS 14+ on Apple Silicon with Xcode Command Line Tools installed (`xcode-select --install`) and, for packaging the app, [Rust](https://rustup.rs) 1.85 or newer (it builds TinyASR).

```bash
# Clone the repository
git clone https://github.com/amaldevice/kanso-dictate.git
cd kanso-dictate

# Build optimized release binary and install to /Applications
./scripts/build-app.sh release

# Launch the app
open "/Applications/Kanso Dictate.app"
```

To package a distributable drag-to-Applications DMG instead of a bare `.app` (background, icon positions, and Applications symlink included):

```bash
./scripts/build-dmg.sh release   # → .build/bin/Kanso-Dictate-v<version>-macos-arm64.dmg
```

The DMG step drives Finder to lay out the window, so the terminal needs **Automation → Finder** permission once (System Settings → Privacy & Security → Automation); without it the DMG still builds with a default layout.

## Stable Signing (recommended)

macOS ties privacy grants (Accessibility, Input Monitoring, Microphone) to the app's **code-signing identity**. With ad-hoc signing (the default), every rebuild produces a new identity, so macOS silently revokes all three permissions after each reinstall — the System Settings toggle still shows ON while the app reports "Not Granted". Sign with a stable certificate so grants survive rebuilds:

1. **One-time**: open Keychain Access → Certificate Assistant → **Create Certificate…**
   - Name: e.g. `Kanso Dictate Dev Signing`
   - Identity Type: *Self-Signed Root*, Certificate Type: *Code Signing*
2. **Build with the identity**:
   ```bash
   KANSO_CODESIGN_IDENTITY="Kanso Dictate Dev Signing" ./scripts/build-app.sh release
   ```
   A Developer ID certificate works identically if you have one. Set `KANSO_CODESIGN_KEYCHAIN` to an explicit keychain path when the identity does not live in your login keychain (CI, temp keychains).
3. **Verify** the identity is stable (must show `certificate leaf`, not `cdhash`):
   ```bash
   codesign -d -r- "/Applications/Kanso Dictate.app"
   # designated => identifier "com.amaldevice.KansoDictate" and certificate leaf = H"…"
   ```


## App Icon

The Finder icon is built from two pieces of art in `docs/assets/`: `app-icon-1024.png` (3D render, used from 128 px up) and `app-icon-small.svg` (flat, used at 64 px and below, where the 3D shading turns to mush). Both already carry the standard macOS margin (an 824 px tile on a 1024 px canvas). To regenerate after updating the art:

```bash
swift scripts/make-icon.swift docs/assets/app-icon-1024.png docs/assets/app-icon-small.svg Sources/KansoDictate/Resources/AppIcon.icns
```

The 3D art is rendered from `docs/prototype-logo-gerbang/gate.pipe` with [Bob](https://github.com/Bndrwe/bob). The menu bar icon is drawn in code (`Sources/KansoDictate/App/MenuBarGlyph.swift`).

---

## Command-Line Verification & Diagnostic Suite

Kanso Dictate includes a built-in CLI diagnostic harness to test subsystems directly in your terminal:

```bash
# 1. Run the full deterministic test suite
swift run KansoCoreTests

# 2. Test microphone hardware capture and peak/RMS volume (3-second sample)
swift run KansoDictate --test-mic

# 3. Test remote STT transcription against Groq or OpenAI
swift run KansoDictate --test-remote <YOUR_GROQ_OR_OPENAI_API_KEY>

# 3b. Test any free-tier engine key (gemini|deepgram|cloudflare|assemblyai|speechmatics|revai|elevenlabs; cloudflare takes "<accountId>:<apiToken>")
swift run KansoDictate --test-engine gemini <YOUR_GEMINI_API_KEY>

# 4. Test synthetic text injection and clipboard restoration into active window
swift run KansoDictate --test-inject "Hello from Kanso Dictate!"

# 5. Render the Settings window offscreen to a PNG (GUI layout evidence, no Screen Recording permission needed)
swift build --product KansoDictate && .build/debug/KansoDictate --screenshot-settings /tmp/settings.png 720 760
```

---

## Git Hooks (optional, recommended)

The repo ships local guardrails in `.githooks/` (same pattern as Morrow). Enable them once per clone:

```bash
git config core.hooksPath .githooks
```

- **pre-commit** → `scripts/ci/verify-local.sh`: fast (<5s) checks on staged files — unresolved conflict markers, oversized files (>5MB), and forbidden artifacts (Whistle `.cact` weights are downloaded at runtime, never committed; `.dmg`/`.app` are build outputs).
- **pre-push** → mirrors CI: `swift build --build-tests`, then runs the full `KansoCoreTests` suite. Skips with a notice when `swift` is unavailable.

---

## Project Structure

```text
kanso-dictate/
├── Package.swift                               # Dual-target Swift 6 package definition
├── .githooks/
│   ├── pre-commit                              # Fast staged-file guard (delegates to scripts/ci)
│   └── pre-push                                # CI-mirroring build + test gate
├── scripts/
│   ├── ci/verify-local.sh                      # Pre-commit checks (single source of truth)
│   ├── build-app.sh                            # Automated .app packager with codesign
│   ├── build-dmg.sh                            # Drag-to-Applications DMG packager
│   ├── fetch-cactus.sh                         # Pinned Cactus engine fetch + SHA-256 verification
│   ├── fetch-sherpa-onnx.sh                    # Pinned sherpa-onnx runtime for Peel Listen (run by build-app.sh)
│   ├── fetch-tinyasr.sh                        # Builds the pinned TinyASR library, needs Rust (run by build-app.sh)
│   └── make-icon.swift                         # Art → masked .icns icon pipeline
├── Sources/
│   ├── KansoCore/                              # Core domain & infrastructure library
│   │   ├── Audio/
│   │   │   ├── AudioRecorder.swift             # AVAudioEngine downsampler (16kHz mono)
│   │   │   └── WAVWriter.swift                 # In-memory 44-byte RIFF/WAV encoder
│   │   ├── Coordinator/
│   │   │   └── DictationCoordinator.swift      # Pipeline state machine (@MainActor)
│   │   ├── Engines/
│   │   │   ├── OpenAICompatibleSTTEngine.swift # Remote REST multipart STT client
│   │   │   ├── WhisperKitEngine.swift          # Local Apple Neural Engine CoreML engine
│   │   │   ├── PeelListenEngine.swift          # Local English CPU model (+ live streaming)
│   │   │   ├── SherpaOnnxLibrary.swift         # sherpa-onnx loader and native runtime for Peel Listen
│   │   │   ├── TinyASREngine.swift             # Local Indonesian/English CPU model (+ live streaming)
│   │   │   ├── TinyASRLibrary.swift            # TinyASR loader and native runtime
│   │   │   └── WhistleEngine.swift             # Local 16.9MB CPU speech model (+ live streaming)
│   │   ├── Hotkey/
│   │   │   └── EventTapManager.swift           # CGEventTap Right Option PTT listener
│   │   ├── Injection/
│   │   │   └── TextInjector.swift              # Transient pasteboard & synthetic Cmd+V
│   │   ├── Models/
│   │   │   ├── STTProviderMode.swift           # Domain enum (.local vs .remote)
│   │   │   └── TranscriptionResult.swift       # Result model
│   │   ├── Protocols/
│   │   │   ├── AudioRecordingService.swift     # Audio recorder interface seam
│   │   │   └── SpeechToTextEngine.swift        # Polymorphic STT engine seam
│   │   └── Storage/
│   │       └── HistoryStore.swift              # Thread-safe JSON history persistence
│   └── KansoDictate/                           # Executable macOS Menu Bar application
│       ├── App/
│       │   └── KansoDictateApp.swift           # SwiftUI MenuBarExtra entry point
│       ├── Views/
│       │   ├── HistoryView.swift               # Reverse-chronological history window
│       │   └── SettingsView.swift              # Preferences & permission manager
│       ├── Resources/
│       │   ├── Info.plist                      # LSUIElement = true & mic descriptions
│       │   └── KansoDictate.entitlements       # Audio input & network entitlements
│       └── main.swift                          # CLI dispatcher & app runner
├── Tests/
│   └── KansoCoreTests/
│       └── main.swift                          # 23 end-to-end and unit test suites
└── docs/
    ├── clone-implementation-plan.md            # Architecture roadmap & planning
    ├── wispr-flow-analysis.md                  # Complete Wispr Flow reverse engineering dossier
    └── research/                               # Primary-source research reports
        ├── cgeventtap-ptt.md                   # CGEventTap & TCC permission findings
        └── whisperkit-integration.md           # WhisperKit ANE integration findings
```

---

## Development Workflow

- **Branches:** `feat/<topic>`, `fix/<topic>`, `docs/<topic>`, or `chore/<topic>`. Note that `.github/workflows/ci.yml` runs on pushes to `main` and `feat/**`, and on all PRs targeting `main`.
- **Landing PRs:** Open a PR using [the PR template](.github/PULL_REQUEST_TEMPLATE.md) (issue templates live under `.github/ISSUE_TEMPLATE/`) and merge via **merge commit** (`gh pr merge <n> --merge --delete-branch`), matching recent history.
- **Verification:** Before pushing, run `swift run KansoCoreTests` — or enable the git hooks above so `pre-push` enforces the CI gate locally. For Settings UI changes, attach `--screenshot-settings` evidence.
- **Domain & agent docs:** Domain vocabulary lives in `GLOSSARY.md` and architecture decisions in `docs/adr/`. Issue tracker, triage labels, and dev/ops/release checklists live under `docs/agents/`.

### Commit Naming Convention

Use Conventional Commits: `<type>(<scope>): <imperative summary>` (`<scope>` is optional when a change spans multiple areas).

| Type | When to use | Example |
| :--- | :--- | :--- |
| `feat` | New user-facing feature or workflow | `feat(whistle): stream live preview to HUD` |
| `fix` | Bug fix (logic, GUI, packaging, CI) | `fix(gui): stop Settings window content clipping` |
| `docs` | Documentation only (`README`, `CONTRIBUTING`, `docs/`) | `docs: document Whistle as EN-only default` |
| `refactor` | Code restructuring without behavior change | `refactor(stt): extract shared batch job poller` |
| `test` | Adding or stabilizing tests | `test(coordinator): verify duration cap warning` |
| `chore` | Release bumps, maintenance, dependencies | `chore(release): bump to v0.3.2` |

Common scopes: `gui`, `whistle`, `stt`, `hotkey`, `injector`, `history`, `coordinator`, `build`, `ops`, `release`, `tests`.

- Keep the summary lowercase, imperative, and concise (~50–72 chars), with no trailing period.
- Put root cause, behavior tradeoffs, or breaking notes in the commit body when non-obvious.
