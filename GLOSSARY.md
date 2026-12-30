# Glossary: Kanso Dictate

Canonical domain terms for the Kanso Dictate macOS dictation project.

## Core Concepts

### Kanso Dictate
The lightweight, native macOS dictation assistant application running in the menu bar.

### Walking Skeleton
The minimal end-to-end slice that connects audio recording, transcription (via local or remote engines), and active-window text insertion into a functioning native build.

### Push-To-Talk (PTT)
An interaction mode where audio recording activates when a designated hotkey is held down and stops immediately when released, initiating transcription and text insertion. The alternative **Toggle** trigger mode (tap to start, tap to stop) shares the same coordinator pipeline; sessions auto-stop after a maximum duration with a near-limit HUD warning.

### Final Polish
Deterministic, conservative cleanup applied only to batch-path transcripts before paste (horizontal whitespace collapsing, space-before-closing-punctuation removal, standalone "i" → "I", first-letter capitalization). Never applied retroactively to live-inserted text, and never via a network/LLM call.

### Text Injector
The system subsystem responsible for pasting transcription results into the frontmost application using `NSPasteboard` and simulated `Cmd+V` keystroke synthesis via `CGEvent`.

### Speech-to-Text (STT) Engine
The polymorphic transcription abstraction interface that consumes 16kHz mono audio and returns raw text.

### Local STT Engine
A speech-to-text implementation running entirely on-device, either via `WhisperKit` (CoreML / Apple Silicon Neural Engine) or via `Whistle` (Cactus Compute's 16.9 MB CPU model; seven languages: en, de, fr, es, it, nl, pl; or its Indonesian variant, ARBO's 29.35 MB `whistle-id` for id and en, whose Indonesian output has no capitals or punctuation), or via `Peel Listen 1` (BananaPeelLabs' English-only CPU model on the `sherpa-onnx` runtime), or via `TinyASR` (dkaraush's CPU model; Indonesian/Malay and English/Spanish/Italian/Portuguese packs, one language per recognition).

### Live Streaming STT Engine
An STT Engine that also conforms to the live-streaming capability: it transcribes recorder chunks (1 s of 16 kHz mono) while recording is in progress and returns committed deltas plus a pending tail per chunk. Currently `Whistle`, `Peel Listen 1` (an offline model: it re-transcribes the utterance in progress as the pending tail and commits it when the speaker pauses), `TinyASR` (commits a sentence once its end-of-turn head or a long pause says it is over), `Deepgram`, `Cloudflare` (Deepgram Nova-3 over the Workers AI realtime WebSocket route, reusing the Deepgram adapter; preview mode still pastes the Whisper batch transcript on release, so preview and pasted wording can differ), `AssemblyAI` (v3 streaming `Turn` events; the stored batch model maps by a recorded table to a streaming speech model — `universal-2` → `assemblyai-stt-3-7-realtime` — streaming is billed per session duration, and streaming languages are narrower than batch, e.g. Indonesian is batch-only), `Speechmatics` (realtime WebSocket beside its batch jobs engine; preview mode still pastes the batch transcript on release), `Gemini` (Gemini Live API `gemini-transcribe-live-1` by default — a live model distinct from the editable batch model — with manual VAD tied to the trigger; preview mode still pastes the batch Gemini transcript on release), conditionally Mistral Voxtral Realtime (`voxtral-mini-transcribe-realtime-3` over its dedicated WebSocket, only when explicitly selected in Settings on the Mistral endpoint — the batch preset `voxtral-mini-latest` stays batch-only; deltas only preview, the done event's final text is committed), the Remote/OpenAI-compatible provider **only in a qualifying OpenAI Realtime configuration** (OpenAI's endpoint plus a realtime-capable transcription model; the factory builds a live-capable wrapper only then), `ElevenLabs` (Scribe realtime `scribe_v2_realtime` mapped from the batch model, VAD commits, single-use session-token setup per dictation; preview mode still pastes the batch Scribe transcript on release), and `Rev.ai` implement it (live preview always; live insertion when the generalized preference is on, otherwise the batch transcript pastes on release); batch-only engines (WhisperKit, other remote providers and non-qualifying OpenAI-compatible configs) are unaffected.

### Live Preview
The in-HUD rendering of a live session's committed text (append-only, primary styling) and pending tail (dimmed/italic) while the user is still holding Push-To-Talk. With live insertion off, preview text is never inserted into the target app and the pasted text comes from a full batch transcription of the same audio on release.

### Live Insertion
The opt-in mode for whichever provider is live-capable (currently `Whistle`, `Peel Listen 1`, `TinyASR`, `Deepgram`, `Cloudflare`, `AssemblyAI`, `Speechmatics`, `Gemini`, conditionally Mistral Voxtral Realtime, qualifying OpenAI Realtime remote configs, `ElevenLabs`, and `Rev.ai`, governed by one generalized preference) where each committed delta is pasted into the frontmost app at the cursor while still holding Push-To-Talk, via a `LiveTextInjectorSession` that snapshots the clipboard once and restores it once at session end. The unconfirmed pending tail is never inserted speculatively; switching apps (or changing the clipboard) mid-session, or a failed paste, stops insertion and preserves the full transcript in history, flagged incomplete. If the stream dies before anything was inserted, the batch transcript of the same audio is inserted instead.

### Remote STT Engine
A speech-to-text implementation sending audio over HTTP to a cloud endpoint: either an OpenAI-compatible `/v1/audio/transcriptions` endpoint (e.g. Groq, OpenAI, Mistral Voxtral, Fireworks AI, Together AI, Ollama, self-hosted vLLM) or a first-class proprietary engine (Gemini Developer API, Deepgram, Cloudflare Workers AI, AssemblyAI, Speechmatics, Rev.ai, ElevenLabs Scribe).

### History Store
The local JSON file (`HistoryStore`, in Application Support) recording past dictations with their timestamps, durations, engine identifiers, and whether they are incomplete. An unreadable file is set aside, never overwritten.
