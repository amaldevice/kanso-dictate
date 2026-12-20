# kanso-dictate (簡素)

<p align="center"><img src="docs/assets/app-icon-1024.png" width="180" alt="Kanso Dictate app icon"></p>

> **Kanso (簡素)**: Japanese aesthetic of simplicity, eliminating clutter to reveal the core essence.

A minimalist, high-performance, local-first macOS dictation assistant written in pure Swift 6, engineered from scratch for Apple Silicon (macOS 14+).

Commercial tools like Wispr Flow and Superwhisper wrap 120MB+ Electron containers, consume 300MB–500MB of RAM, lack offline on-device fallbacks, and lock users into third-party cloud subscriptions. `kanso-dictate` strips away framework bloat to expose the pure mechanics of native voice typing: low-level `CGEventTap` Push-To-Talk, zero-disk in-memory audio processing, Apple Neural Engine (ANE) CoreML acceleration, universal OpenAI-compatible remote streaming, and non-polluting synthetic pasteboard injection.

---

## Key Features & Capabilities

### 1. Pure Push-To-Talk (PTT) Interaction
- **Instant Hardware Key Interception**: Intercepts modifier key transitions for the standalone `Right Option` key (keycode `0x3D` / 61 decimal) using a low-level Quartz event tap (`CGEvent.tapCreate` on `.flagsChanged`).
- **Tactile Walkie-Talkie Feel**: Hold `Right Option` to speak, release to immediately transcribe and type into the active cursor position.
- **Micro-Tap Protection**: Accidental key bumps lasting under 300 milliseconds are discarded cleanly without triggering unnecessary inference calls or system alerts.
- **Auditory Cues**: Subtle native macOS audio feedback (`Tink` on recording start, `Pop` on completion) confirms state transitions without requiring visual attention.
- **Optional Tap-to-Toggle Mode**: Switch the trigger from hold to tap-to-toggle in Settings for hands-free, long-form dictation (works with every provider). Debounced against double-taps, auto-stops after 5 minutes with an HUD warning. In toggle mode you can click around while recording — live insertion appends at the current cursor and, if you switch apps, pauses for the rest of the dictation (returning does not dump the backlog; the full text is saved to history). Hold mode remains the recommendation for short messages.
- **Conservative Batch Polish**: Text pasted from a batch transcription gets deterministic cleanup only (whitespace collapsing, space-before-punctuation removal, standalone "i" → "I", first-letter capitalization). Live-inserted text is never edited after the fact.

### 2. Dual-Engine Speech-to-Text Architecture
- **Local On-Device Engine (WhisperKit)**:
  - Hardware-accelerated inference utilizing the Apple Silicon Neural Engine (ANE) and GPU via `argmax-inc/WhisperKit`.
  - 100% private and offline: audio bytes never touch the network.
  - Isolated inside a dedicated background `actor WhisperTranscriptionActor` off the main thread to prevent UI hitches during model loading and tensor evaluation.
  - Automatic model caching in `~/Library/Application Support/KansoDictate/models` (defaults to `openai_whisper-base` for sub-100ms chunk processing).
- **Local Whistle Engine (16.9 MB) — Recommended Default (EN Only)**:
  - Ultra-light on-device speech model by Cactus Compute — a 16.9 MB download (first use), CPU-only, Apache-2.0 — a fraction of WhisperKit's size with near-instant results on release.
  - **Recommended default model for English (`EN` only)**: Indonesian (`ID`) is **not supported yet** (a model limitation; for Indonesian/`ID` or other languages, use WhisperKit or a remote provider).
  - **Live preview**: while holding the trigger, committed words and the still-unconfirmed tail stream into the floating HUD.
  - **Live insertion (opt-in, off by default)**: committed words paste into the frontmost app as you speak, Wispr Flow-style; your clipboard is restored when you release. Each chunk is its own undo unit, and switching apps mid-dictation pauses insertion (the full text is saved to history instead).
  - Vocabulary biasing via a keywords list in Settings (names, places, jargon the model should favour).
- **Remote Cloud Turbo Engine (OpenAI-Compatible + Free-Tier Engines)**:
  - Universal REST client supporting any endpoint implementing `/v1/audio/transcriptions` (Groq, OpenAI, Cloudflare, Ollama, self-hosted vLLM/LocalAI).
  - One-click presets for cheap drop-ins: Mistral Voxtral (`voxtral-mini-latest`), Fireworks AI (Whisper turbo), Together AI (Whisper Large v3).
  - First-class free-tier engines with isolated credentials: Google Gemini Developer API (free RPD, no card; live preview/insertion via the Gemini Live API, separate live model below), Deepgram ($200 credit; live preview, plus the same opt-in live insertion as Whistle), Cloudflare Workers AI (daily free pool), AssemblyAI ($50 credit; live preview/insertion — see below), Speechmatics ($100 grant; live preview/insertion over its realtime WebSocket), Rev.ai (5 hrs; live preview + opt-in live insertion over its streaming WebSocket — billed per stream with a 15-second minimum and 10 concurrent streams max; streaming language is the configured code or Rev.ai's English default, no auto-detection, same as batch), ElevenLabs Scribe (live preview/insertion over its realtime WebSocket).
  - **Cloudflare live preview/insertion**: Cloudflare's own Whisper endpoint is batch-only, so live streaming uses Deepgram Nova-3 (`@cf/deepgram/nova-3`) over Cloudflare's realtime WebSocket route with your stored Account ID/API Token — audio leaves the device through Cloudflare and is billed per websocket audio minute (~$0.0092/min after free Neurons). Decided behaviour: the HUD preview shows Deepgram text, but on release in preview mode the pasted text is the Whisper batch transcript, so wording can differ (the Whisper paste is authoritative). Live insertion pastes the Deepgram finals directly instead.
  - **AssemblyAI live preview/insertion**: AssemblyAI's v3 streaming WebSocket carries the live preview (and, with the generalized live-insertion toggle on, finished turns paste live as you speak; off, the batch transcript pastes on release). Audio leaves the device to AssemblyAI, and **streaming is billed per session duration** — how long the connection stays open, not just the audio sent. The Settings model stays the *batch* model (`universal-2` by default); live streaming uses a recorded mapping to a streaming speech model (`universal-2` → `assemblyai-stt-3-7-realtime`), so batch model names never reach the streaming endpoint. **Streaming language limitation:** AssemblyAI's streaming language set is narrower than its batch set — Indonesian is not supported for streaming — so live preview/insertion only works for supported streaming languages; the batch paste on release still covers Indonesian.
  - **Speechmatics live preview/insertion**: realtime streaming over Speechmatics' WebSocket with your stored key — audio leaves the device as it streams and is billed per streamed minute under your plan's session limits. Release sends `EndOfStream` and drains finals until `EndOfTranscript`; in preview mode the pasted text still comes from the batch jobs transcription, while live insertion pastes the realtime finals directly.
  - **Mistral Voxtral Realtime (optional, off by default)**: with the Mistral endpoint, enable "Use Voxtral Realtime" in Settings to stream with the distinct realtime model (`voxtral-mini-transcribe-realtime-3`, default target streaming delay 480 ms) over Mistral's WebSocket for live preview — and live insertion with the same global toggle as Whistle/Deepgram. Text deltas only preview; the done event's final text is authoritative. Audio leaves the device to Mistral and realtime sessions are billed per session, separately from batch. The batch preset (`voxtral-mini-latest`) is unchanged and stays batch-only; preview mode still pastes the batch text on release.
  - **Gemini live preview/insertion**: live streaming uses the Gemini Live API (`gemini-transcribe-live-1` by default — a distinct live model recorded separately in Settings from your editable batch model, which is never overwritten) with TEXT responses + input audio transcription only, and manual voice activity tied to your trigger (activity starts on press; activity end + audio-stream-end on release; automatic provider VAD disabled). Interim hypotheses preview in the HUD; only finalized segments commit (or insert live when the toggle above is on). In preview mode the release paste still comes from the batch Gemini model. Audio leaves the device to Google for the whole session and is billed per realtime session; live sessions have no speaker diarization (or word timestamps). Google lists Indonesian (`id-ID`) among the supported live languages, but Kanso has not verified it with a live key in manual dogfooding yet — treat Indonesian live quality as unverified for now.
  - **OpenAI Realtime live preview/insertion**: only with OpenAI's own endpoint (`https://api.openai.com/v1`) *and* a realtime transcription model (`gpt-live-transcribe` (recommended), `gpt-transcribe`, `gpt-4o-transcribe`, `gpt-4o-mini-transcribe`) does the Remote provider stream live over OpenAI's Realtime WebSocket — audio leaves the device and is billed per realtime audio session, separately from batch. Transcript deltas preview as unconfirmed text; on release the audio buffer is committed and OpenAI's completed transcript is the authoritative inserted text (preview mode still pastes the same-provider batch transcription). Every other OpenAI-compatible endpoint (Groq, Fireworks, Together, Mistral, self-hosted) and OpenAI with a batch model stays batch-only, unchanged.
  - **ElevenLabs live preview/insertion**: live mode streams Scribe realtime (`scribe_v2_realtime`, mapped from the batch `scribe_v2` setting) with VAD commits across pauses, after creating a single-use session token via REST per dictation — audio leaves the device and is billed per streamed minute, on top of batch pricing. The provider's direct key-on-WebSocket alternative is not used; the token flow keeps the long-lived key off the streaming connection. Preview-mode paste on release still comes from the batch Scribe call, so wording can differ slightly. Live limitations vs batch: no prompt/keyword biasing is sent live, no diarization is requested in either mode, and language detection/`language_code` handling matches batch.
  - Groq `whisper-large-v3-turbo` achieves sub-250ms round-trip transcription.
  - Multipart/form-data streaming constructed in memory with custom vocabulary prompt biasing and automatic endpoint URL normalization.
- **Dynamic Hot-Swapping**: Switch between Local CoreML and Remote Cloud modes on the fly from the Settings window without restarting the application.

### 3. Low-Level In-Memory Audio Pipeline
- **Zero Disk I/O**: Live microphone buffers are captured, converted, and packaged entirely in RAM, preventing flash storage wear and eliminating temporary file leaks.
- **Hardware-Agnostic Resampling**: Downsamples arbitrary microphone hardware formats (44.1kHz or 48kHz stereo/mono) into standard 16,000 Hz 1-channel mono Float32 arrays via `AVAudioConverter`.
- **In-Memory RIFF WAV Serialization**: Custom `WAVWriter` generates canonical 44-byte RIFF/WAVE containers with 16-bit linear PCM payloads in memory, simultaneously feeding local model tensors and remote multipart uploads.

### 4. Resilient, Safe Text Injection
- **Universal Application Support**: Types transcribed text into any active text field across macOS (Slack, Cursor, VS Code, Safari, Chrome, Terminal, Notes, Discord) by simulating `Cmd+V` (`0x09` with `kCGEventFlagMaskCommand`).
- **Transient Pasteboard Tagging**: Tags transient text items with de-facto standard clipboard flags:
  - `org.nspasteboard.TransientType`
  - `org.nspasteboard.AutoGeneratedType`  
  *Prevents third-party clipboard history managers (Raycast, Maccy, Alfred, Paste) from polluting your clipboard history with ephemeral dictation fragments.*
- **Concurrency-Guarded Clipboard Restore**: Captures a complete multi-type snapshot (`String: Data`) of existing clipboard contents before pasting. Restores the user's previous clipboard after a 200ms delay, guarded by a `changeCount` check to ensure user copies during the window are never overwritten.

### 5. Native macOS UI & Local Persistence
- **Unobtrusive Menu Bar Agent (`LSUIElement = true`)**: Runs with zero Dock icon clutter, drawing less than 40 MB of idle RAM.
- **Real-Time State Indicators**: Menu Bar icon dynamically tracks pipeline states: idle (`mic`), listening (`record.circle.fill`), transcribing (`hourglass`), and success (`checkmark.circle.fill`).
- **Local History Viewer**: Reverse-chronological history list in SwiftUI displaying timestamps, audio durations, engine badges, and one-click copy buttons.
- **Zero-Macro Local Storage**: Thread-safe JSON storage in `~/Library/Application Support/KansoDictate/history.json` with no fragile compiler plugins.

---

## Architectural Data Flow

```
[User holds Right Option]
          │
          ▼
┌─────────────────────────┐
│     EventTapManager     │ ──(flagsChanged / 0x3D)──► KeyDown: Play Tink
└─────────────────────────┘
          │
          ▼
┌─────────────────────────┐
│      AudioRecorder      │ ──(AVAudioEngine / 16kHz mono)──► In-Memory PCM Buffer
└─────────────────────────┘
          │
[User releases Right Option] ──► KeyUp: Play Pop
          │
          ▼
┌─────────────────────────┐
│   DictationCoordinator  │ ──(Micro-Tap Guard: Duration >= 0.3s)
└─────────────────────────┘
          │
          ├──► Mode = Local  ──► [WhisperKitEngine / WhistleEngine]
          └──► Mode = Remote ──► [OpenAICompatibleSTTEngine (Groq/OpenAI)]
          │
          ▼ (TranscriptionResult)
┌─────────────────────────┐
│       TextInjector      │
└─────────────────────────┘
          ├──► Snapshot existing NSPasteboard items
          ├──► Stage text with org.nspasteboard.TransientType
          ├──► Synthesize Cmd+V via CGEvent
          ├──► Append to HistoryStore (history.json)
          └──► Restore user clipboard after 200ms (guarded by changeCount)
```

---

## Quickstart & Installation

### Option 1: Install Release DMG (Recommended)

1. Download the latest release (`Kanso-Dictate-vX.Y.Z-macos-arm64.dmg`) from [Releases](https://github.com/amaldevice/kanso-dictate/releases).
2. Open the DMG and drag **Kanso Dictate** into the **Applications** folder.
3. Open **Kanso Dictate** via Spotlight (`Cmd + Space`).
4. Open **Settings...** from the menu bar. Select **Whistle (Local, 16.9 MB)** as the recommended default Speech-to-Text provider for English (`EN` only — Indonesian/`ID` is not supported yet; use **WhisperKit** or a remote provider for `ID`).
5. Enable **Accessibility** for app control/text insertion and **Input Monitoring** for the global Option hotkey under System Settings → Privacy & Security; refresh status in Settings.

### Option 2: Build from Source (1-Line Local Install)

Prerequisites: macOS 14+ on Apple Silicon with Xcode Command Line Tools installed (`xcode-select --install`).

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

**Prevention:** build releases with a stable signing identity (see [Stable Signing](#stable-signing-recommended)) — grants then survive every rebuild and upgrade.

> **Note for contributors:** running the raw binary via `swift run KansoDictate …` creates a *second* TCC identity (the unpackaged executable) separate from the installed `.app`. A grant given to one does not apply to the other — they appear as separate entries in System Settings.

---

---

## Documentation for Contributors

Development details — building with stable signing, the command-line diagnostic/test suite, git hooks, and the full project structure — live in [CONTRIBUTING.md](CONTRIBUTING.md). The README itself covers features, configuration, and day-to-day usage.

## License

MIT License. Crafted with simplicity and precision for macOS.
