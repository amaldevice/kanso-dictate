# kanso-dictate (簡素)

<p align="center"><img src="docs/assets/app-icon-1024.png" width="180" alt="Kanso Dictate app icon"></p>

> **Kanso (簡素)**: Japanese aesthetic of simplicity, eliminating clutter to reveal the core essence.

A minimalist, local-first macOS dictation assistant written in pure Swift 6 for Apple Silicon (macOS 14+). No Electron wrapper: a native menu bar app with on-device speech recognition, optional cloud providers, and clipboard-safe text injection.

---

## Features

- **Push to talk**: hold `Right Option` to speak, release to transcribe and type at the cursor. Accidental taps under 300 ms are discarded. Optional tap-to-toggle mode in Settings for hands-free dictation.
- **Local engines**: everything runs on-device and offline after the one-time model download. **Whistle** (CPU) is the default: 16.9 MB for English and six other European languages (`en`, `de`, `fr`, `es`, `it`, `nl`, `pl`), or the 29.35 MB ARBO `whistle-id` variant for Indonesian/English (lowercase, no punctuation; not benchmarked on real speech). **TinyASR** (CPU, 33–34 MB) adds punctuated offline Indonesian/Malay and English/Spanish/Italian/Portuguese. **Peel Listen 1** (English only, CPU, 48 or 73 MB) is a larger alternative, and **WhisperKit** runs on the Neural Engine with a model selectable in Settings. All support live preview in the HUD; Whistle, Peel Listen and TinyASR also support live insertion (WhisperKit is batch-only).
- **Secure secrets**: provider API keys and tokens are stored in the login Keychain (service `com.amaldevice.KansoDictate.secrets`), never in UserDefaults.
- **Cloud providers**: any OpenAI-compatible endpoint (Groq, OpenAI, Fireworks, Together, Ollama, self-hosted) plus first-class engines for Deepgram, Cloudflare Workers AI, AssemblyAI, Speechmatics, Mistral Voxtral, Gemini, ElevenLabs, and Rev.ai. Several stream live preview and opt-in live insertion over WebSocket. Per-provider models, billing, and live conditions differ — see [docs/providers.md](docs/providers.md).
- **Provider switching**: switch engines in Settings without restarting the app. Batch transcription always remains the release-time paste and fallback; in preview mode the pasted text comes from the batch transcript.
- **Clipboard-safe paste**: your previous clipboard is restored after dictation, tagged so clipboard managers ignore dictation fragments.
- **Menu bar agent**: no Dock icon, light idle footprint, and a local dictation history (the newest 1,000 entries) with timestamps and one-click copy.
- **Text polish**: batch transcripts get deterministic cleanup only (whitespace, capitalization). Live-inserted text is never edited after the fact.

## What's new in v0.4.0

- Local Indonesian dictation: **TinyASR** (punctuated, `id` / `ms`) and **ARBO `whistle-id`** (lowercase, `id` / `en`).
- **Peel Listen 1** local English engine, with live preview and live insertion.
- Provider API keys moved to the **login Keychain**.
- Live WebSocket reliability fixes (setup timeout, abnormal disconnects, trailing segments) and recording/history fixes (microphone changes end the recording cleanly, history capped at 1,000 entries).
- Indonesian STT benchmark harness (`swift run KansoBenchmark`).

See the [v0.4.0 release notes](https://github.com/amaldevice/kanso-dictate/releases/tag/v0.4.0) for the full list.

## How dictation works

Hold the trigger, speak, release. Audio is captured and converted in memory at 16 kHz mono, transcribed by the selected engine (locally or over the network), and pasted into the frontmost app. The full pipeline diagram and injection details live in [docs/architecture.md](docs/architecture.md).

---

## Quickstart & Installation

### Option 1: Install Release DMG (Recommended)

1. Download the latest release (`Kanso-Dictate-vX.Y.Z-macos-arm64.dmg`) from [Releases](https://github.com/amaldevice/kanso-dictate/releases).
2. Open the DMG and drag **Kanso Dictate** into the **Applications** folder.
3. Open **Kanso Dictate** via Spotlight (`Cmd + Space`).
4. Open **Settings...** from the menu bar and pick a Speech-to-Text provider. **Whistle (Local)** is the recommended default: keep the default **Whistle** variant (16.9 MB) for English (`en`, `de`, `fr`, `es`, `it`, `nl`, `pl`), or switch to **ARBO whistle-id** (29.35 MB) for offline Indonesian (`id` / `en`; output is lowercase without punctuation, and its accuracy has not been benchmarked here). For punctuated offline Indonesian, choose **TinyASR** (`id-ms`, 33 MB). **Peel Listen 1** is an English-only CPU alternative, **WhisperKit** supports many languages on the Neural Engine, and remote providers are also available — see [docs/providers.md](docs/providers.md) for details.
5. Enable **Accessibility** for app control/text insertion and **Input Monitoring** for the global Option hotkey under System Settings → Privacy & Security; refresh status in Settings.

### Option 2: Build from Source (1-Line Local Install)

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

> Building from source is covered above; for stable signing, the app-icon pipeline, tests, git hooks, and the full project structure, see [CONTRIBUTING.md](CONTRIBUTING.md).

## How to Dictate

1. Place your cursor in any text area (editor, browser, chat, or terminal).
2. **Hold down the `Right Option` key** (⌥ on the right side of your spacebar). You will hear a subtle *Tink* sound indicating recording has started.
3. **Speak naturally**.
4. **Release the `Right Option` key**. You will hear a *Pop* sound. The transcribed text will instantly type into your active text field.
5. Your previous clipboard contents remain completely safe and untouched.

---

## Troubleshooting: "Not Granted" but System Settings Shows ON

**Symptom:** Accessibility, Input Monitoring, or Microphone shows *Not Granted* in Kanso Dictate's Settings even though the app's toggle is ON in System Settings → Privacy & Security. The in-app Permissions section surfaces this case with a recovery hint.

**Cause:** macOS TCC ties each privacy grant to the app's **code-signing identity**. Every build of an ad-hoc-signed app gets a new identity, so after installing a newer build the stored grant no longer matches — System Settings keeps displaying the old entry with the toggle ON, while the app (correctly) reports it is not authorized.

**Fix — remove and re-add the entry** (toggling off and on is *not* enough):

1. System Settings → Privacy & Security → the affected permission (Accessibility / Input Monitoring / Microphone).
2. Select **Kanso Dictate** in the list, click **−** to remove it.
3. Click **+**, re-add Kanso Dictate, and enable the toggle.
4. Back in the app, the status flips to Granted within a second while its Settings window is open; the hotkey tap starts automatically (or use **Restart Hotkey Tap** in the menu bar).

Or reset via the command line, then grant again when prompted:

```bash
tccutil reset Accessibility com.amaldevice.KansoDictate
tccutil reset ListenEvent com.amaldevice.KansoDictate
tccutil reset Microphone com.amaldevice.KansoDictate
```

**Prevention:** build releases with a stable signing identity (see [Stable Signing](CONTRIBUTING.md#stable-signing-recommended)) — grants then survive every rebuild and upgrade.

> **Note for contributors:** running the raw binary via `swift run KansoDictate …` creates a *second* TCC identity (the unpackaged executable) separate from the installed `.app`. A grant given to one does not apply to the other — they appear as separate entries in System Settings.

---

---

## Documentation

- [docs/providers.md](docs/providers.md) — every provider: batch and live behaviour, model names, billing notes.
- [docs/architecture.md](docs/architecture.md) — data-flow diagram, audio pipeline, text injection.
- [CONTRIBUTING.md](CONTRIBUTING.md) — build details, stable signing, the diagnostic/test suite, git hooks, project structure.
- [GLOSSARY.md](GLOSSARY.md) — project terminology (live preview, live insertion, engines).

---

## License

MIT License. Crafted with simplicity and precision for macOS.
