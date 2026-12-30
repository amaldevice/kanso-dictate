# Speech-to-text providers

Reference for every STT provider: batch behaviour, live streaming (preview and
insertion), model names, and billing notes. Terms like *live preview* and
*live insertion* are defined in [GLOSSARY.md](../GLOSSARY.md). Behavioural
details that only show up with a real API key are marked as unverified where
they appear.

## Remote engine basics

  - Universal REST client supporting any endpoint implementing `/v1/audio/transcriptions` (Groq, OpenAI, Cloudflare, Ollama, self-hosted vLLM/LocalAI).
  - One-click presets for cheap drop-ins: Mistral Voxtral (`voxtral-mini-latest`), Fireworks AI (Whisper turbo), Together AI (Whisper Large v3).
  - API keys and tokens live in the login Keychain (service `com.amaldevice.KansoDictate.secrets`); models, endpoints and account IDs stay in UserDefaults. Keys saved by older builds move to the Keychain on launch. Gemini sends its key only in the `x-goog-api-key` header; Rev.ai still takes its `access_token` in the URL, as its API requires.
  - Groq `whisper-large-v3-turbo` achieves sub-250ms round-trip transcription.
  - Multipart/form-data streaming constructed in memory with custom vocabulary prompt biasing and automatic endpoint URL normalization.

## Whistle Indonesian (ARBO, local)

A second Model Variant of **Whistle (Local)**: [ARBO `whistle-id`](https://huggingface.co/arbo-team/arbo-asr-id), a fine-tune of Cactus Compute's Whistle. Checkpoint `v7-soup50`, 29.35 MB, pinned by revision and SHA-256.

- **Languages:** `id` and `en`. The original Whistle stays the recommendation for English.
- **No punctuation:** Indonesian output is lowercase without punctuation. TinyASR writes both.
- **Accuracy** has not been benchmarked on real speech here; the maintainer closed that comparison (#81) without running it.
- **Licence:** Apache-2.0 as stated in the model card's metadata; see `ThirdPartyLicenses/ARBO-whistle-id-NOTICE.txt`.

**Smoke test** with the pinned library and weights, using any Indonesian WAV (put `name.wav<TAB>condition<TAB>what is said` in `<folder>/clips.tsv`; the model downloads on first run):

```sh
swift run -c release KansoBenchmark run <folder> arbo-v7-soup50
```

## Peel Listen 1 (local, English only)

[Peel Listen 1](https://huggingface.co/BananaPeelLabs/peel-listen-1) runs on the CPU through `sherpa-onnx`; audio never leaves the Mac. The model downloads once, pinned by revision and SHA-256.

| Variant | Download | Word error rate (model card, not reproduced here) |
|---|---|---|
| Accurate (`71mb`, default) | 73 MB | 6.49% |
| Compact (`46mb`) | 48 MB | 6.83% |

- **English only.** Whistle stays the recommended default for English; use another provider for other languages.
- **Live preview/insertion:** the model cannot stream, so the sentence in progress is transcribed again on each chunk and shown as unconfirmed. It is committed (and inserted) when you pause for 0.8 seconds, or after 20 seconds without a pause. Text therefore lands a sentence at a time, not word by word.
- **Numbers** are written as words ("fifty three").
- **Licences:** model and runtime Apache-2.0, ONNX Runtime and Silero VAD MIT; see `ThirdPartyLicenses/`.

**Smoke test** with the real runtime and weights (downloaded on first run; use any 16 kHz mono 16-bit WAV of English speech, and set `KANSO_PEEL_MODEL_DIR` to keep the weights out of the app's own model folder):

```sh
scripts/fetch-sherpa-onnx.sh
KANSO_PEEL_SMOKE_WAV=/path/to/speech.wav swift run KansoCoreTests --suites PeelListen
```

## TinyASR (local, Indonesian and English)

[TinyASR](https://github.com/dkaraush/tinyasr) runs on the CPU; audio never leaves the Mac. The model downloads once, pinned by revision and SHA-256.

| Variant | Download | Languages |
|---|---|---|
| Indonesian / Malay (`id-ms`, default) | 33 MB | `id` (default), `ms` |
| English / Spanish / Italian / Portuguese (`en-es-it-pt`) | 34 MB | `en` (default), `es`, `it`, `pt` |

- **No auto-detection.** Language Override picks one of the variant's languages; blank or unsupported means its default.
- **Live preview/insertion:** the sentence in progress is shown as unconfirmed. It is committed (and inserted) once TinyASR hears that you have finished it, usually at a pause, or after 3 seconds of silence.
- **Cut-off recordings:** TinyASR marks speech that stops mid-sentence with "..."; Kanso removes it.
- **Accuracy** is not yet measured here. Upstream reports 5.9% word error rate for Indonesian on FLEURS.
- **Building:** `scripts/build-app.sh` compiles the library from a pinned commit and needs Rust 1.85 or newer. `swift build` and the tests do not.
- **Licences:** library and models Apache-2.0, Silero VAD MIT; see `ThirdPartyLicenses/`.

**Smoke test** with the real library and models (downloaded on first run; use any 16 kHz mono 16-bit WAV, set `KANSO_TINYASR_VARIANT=en-es-it-pt` for English, and set `KANSO_TINYASR_MODEL_DIR` to keep the models out of the app's own model folder):

```sh
scripts/fetch-tinyasr.sh
KANSO_TINYASR_SMOKE_WAV=/path/to/speech.wav swift run KansoCoreTests --suites TinyASR
```

## Deepgram

Deepgram ($200 credit; live preview, plus the same opt-in live insertion as Whistle).

## Cloudflare

**Cloudflare live preview/insertion**: Cloudflare's own Whisper endpoint is batch-only, so live streaming uses Deepgram Nova-3 (`@cf/deepgram/nova-3`) over Cloudflare's realtime WebSocket route with your stored Account ID/API Token — audio leaves the device through Cloudflare and is billed per websocket audio minute (~$0.0092/min after free Neurons). Decided behaviour: the HUD preview shows Deepgram text, but on release in preview mode the pasted text is the Whisper batch transcript, so wording can differ (the Whisper paste is authoritative). Live insertion pastes the Deepgram finals directly instead.

## AssemblyAI

**AssemblyAI live preview/insertion**: AssemblyAI's v3 streaming WebSocket carries the live preview (and, with the generalized live-insertion toggle on, finished turns paste live as you speak; off, the batch transcript pastes on release). Audio leaves the device to AssemblyAI, and **streaming is billed per session duration** — how long the connection stays open, not just the audio sent. The Settings model stays the *batch* model (`universal-2` by default); live streaming uses a recorded mapping to a streaming speech model (`universal-2` → `assemblyai-stt-3-7-realtime`), so batch model names never reach the streaming endpoint. **Streaming language limitation:** AssemblyAI's streaming language set is narrower than its batch set — Indonesian is not supported for streaming — so live preview/insertion only works for supported streaming languages; the batch paste on release still covers Indonesian.

## Speechmatics

**Speechmatics live preview/insertion**: realtime streaming over Speechmatics' WebSocket with your stored key — audio leaves the device as it streams and is billed per streamed minute under your plan's session limits. Release sends `EndOfStream` and drains finals until `EndOfTranscript`; in preview mode the pasted text still comes from the batch jobs transcription, while live insertion pastes the realtime finals directly.

## Mistral Voxtral Realtime

**Mistral Voxtral Realtime (optional, off by default)**: with the Mistral endpoint, enable "Use Voxtral Realtime" in Settings to stream with the distinct realtime model (`voxtral-mini-transcribe-realtime-3`, default target streaming delay 480 ms) over Mistral's WebSocket for live preview — and live insertion with the same global toggle as Whistle/Deepgram. Text deltas only preview; the done event's final text is authoritative. Audio leaves the device to Mistral and realtime sessions are billed per session, separately from batch. The batch preset (`voxtral-mini-latest`) is unchanged and stays batch-only; preview mode still pastes the batch text on release.

## Gemini

**Gemini live preview/insertion**: live streaming uses the Gemini Live API (`gemini-transcribe-live-1` by default — a distinct live model recorded separately in Settings from your editable batch model, which is never overwritten) with TEXT responses + input audio transcription only, and manual voice activity tied to your trigger (activity starts on press; activity end + audio-stream-end on release; automatic provider VAD disabled). Interim hypotheses preview in the HUD; only finalized segments commit (or insert live when the toggle above is on). In preview mode the release paste still comes from the batch Gemini model. Audio leaves the device to Google for the whole session and is billed per realtime session; live sessions have no speaker diarization (or word timestamps). Google lists Indonesian (`id-ID`) among the supported live languages, but Kanso has not verified it with a live key in manual dogfooding yet — treat Indonesian live quality as unverified for now.

## OpenAI Realtime

**OpenAI Realtime live preview/insertion**: only with OpenAI's own endpoint (`https://api.openai.com/v1`) *and* a realtime transcription model (`gpt-live-transcribe` (recommended), `gpt-transcribe`, `gpt-4o-transcribe`, `gpt-4o-mini-transcribe`) does the Remote provider stream live over OpenAI's Realtime WebSocket — audio leaves the device and is billed per realtime audio session, separately from batch. Transcript deltas preview as unconfirmed text; on release the audio buffer is committed and OpenAI's completed transcript is the authoritative inserted text (preview mode still pastes the same-provider batch transcription). Every other OpenAI-compatible endpoint (Groq, Fireworks, Together, Mistral, self-hosted) and OpenAI with a batch model stays batch-only, unchanged.

## ElevenLabs

**ElevenLabs live preview/insertion**: live mode streams Scribe realtime (`scribe_v2_realtime`, mapped from the batch `scribe_v2` setting) with VAD commits across pauses, after creating a single-use session token via REST per dictation — audio leaves the device and is billed per streamed minute, on top of batch pricing. The provider's direct key-on-WebSocket alternative is not used; the token flow keeps the long-lived key off the streaming connection. Preview-mode paste on release still comes from the batch Scribe call, so wording can differ slightly. Live limitations vs batch: no prompt/keyword biasing is sent live, no diarization is requested in either mode, and language detection/`language_code` handling matches batch.

## Rev.ai

Rev.ai (5 hrs; live preview + opt-in live insertion over its streaming WebSocket — billed per stream with a 15-second minimum and 10 concurrent streams max; streaming language is the configured code or Rev.ai's English default, no auto-detection, same as batch).
