# Glossary: Kanso Dictate

Canonical domain terms for the Kanso Dictate macOS dictation project.

## Core Concepts

### Kanso Dictate
The lightweight, native macOS dictation assistant application running in the menu bar.

### Walking Skeleton
The minimal end-to-end slice that connects audio recording, transcription (via local or remote engines), and active-window text insertion into a functioning native build.

### Push-To-Talk (PTT)
An interaction mode where audio recording activates when a designated hotkey is held down and stops immediately when released, initiating transcription and text insertion.

### Text Injector
The system subsystem responsible for pasting transcription results into the frontmost application using `NSPasteboard` and simulated `Cmd+V` keystroke synthesis via `CGEvent`.

### Speech-to-Text (STT) Engine
The polymorphic transcription abstraction interface that consumes 16kHz mono audio and returns raw text.

### Local STT Engine
A speech-to-text implementation running entirely on-device, either via `WhisperKit` (CoreML / Apple Silicon Neural Engine) or via `Whistle` (Cactus Compute's 16.9 MB CPU model; seven languages: en, de, fr, es, it, nl, pl).

### Live Streaming STT Engine
A Local STT Engine that also conforms to the live-streaming capability: it transcribes recorder chunks (1 s of 16 kHz mono) while recording is in progress and returns committed deltas plus a pending tail per chunk. Currently only `Whistle` implements it; batch-only engines (WhisperKit, remote) are unaffected.

### Live Preview
The in-HUD rendering of a live session's committed text (append-only, primary styling) and pending tail (dimmed/italic) while the user is still holding Push-To-Talk. Preview text is never inserted into the target app; on release the pasted text always comes from a full batch transcription of the same audio.

### Remote STT Engine
A speech-to-text implementation sending audio over HTTP to a cloud endpoint: either an OpenAI-compatible `/v1/audio/transcriptions` endpoint (e.g. Groq, OpenAI, Mistral Voxtral, Fireworks AI, Together AI, Ollama, self-hosted vLLM) or a first-class proprietary engine (Gemini Developer API, Deepgram, Cloudflare Workers AI, AssemblyAI, Speechmatics, Rev.ai, ElevenLabs Scribe).

### History Store
The local database layer (implemented via `SwiftData`) recording past dictations, timestamps, durations, and target application identifiers.
