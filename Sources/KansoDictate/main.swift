import Foundation
import AppKit
import KansoCore

if CommandLine.arguments.contains("--test-mic") {
    print("🎙️ Kanso Dictate: Testing Microphone & AudioRecorder...")
    let recorder = AudioRecorder()

    do {
        print("Starting recording for 3 seconds...")
        try recorder.startRecording()
        Thread.sleep(forTimeInterval: 3.0)
        let recording = try recorder.stopRecording()

        let sampleCount = recording.samples.count
        var peak: Float = 0.0
        var sumSquares: Double = 0.0
        for s in recording.samples {
            let absVal = abs(s)
            if absVal > peak { peak = absVal }
            sumSquares += Double(s * s)
        }
        let rms = sqrt(sumSquares / Double(max(1, sampleCount)))

        print("✔ Recording stopped successfully:")
        print("  - Samples captured: \(sampleCount) (16kHz mono)")
        print("  - Measured duration: \(String(format: "%.2f", recording.durationSeconds))s")
        print("  - In-memory WAV size: \(recording.wavData.count) bytes")
        print("  - Peak volume: \(String(format: "%.4f", peak))")
        print("  - RMS volume: \(String(format: "%.4f", rms))")
        if peak > 0.001 {
            print("  - Status: Audible sound captured! 🔊")
        } else {
            print("  - Status: Silence or zero audio input captured.")
        }
    } catch {
        print("❌ Audio recording failed: \(error.localizedDescription)")
    }
} else if let keyIndex = CommandLine.arguments.firstIndex(of: "--test-remote"), keyIndex + 1 < CommandLine.arguments.count {
    let apiKey = CommandLine.arguments[keyIndex + 1]
    print("🌐 Kanso Dictate: Testing Remote STT with Groq / OpenAI...")
    let recorder = AudioRecorder()
    let config = OpenAICompatibleConfig(
        baseURL: URL(string: "https://api.groq.com/openai/v1")!,
        apiKey: apiKey,
        model: "whisper-large-v3-turbo"
    )
    let engine = OpenAICompatibleSTTEngine(config: config)

    Task {
        do {
            print("🎙️ Recording 3 seconds for transcription test...")
            try recorder.startRecording()
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let recording = try recorder.stopRecording()
            print("⏳ Uploading \(recording.wavData.count) bytes to \(engine.displayName)...")
            let result = try await engine.transcribe(audioData: recording.wavData, language: "en", prompt: nil)
            print("✔ Transcription Succeeded! Result:")
            print("  - Text: \"\(result.text)\"")
            print("  - Duration: \(String(format: "%.2f", result.durationSeconds))s")
            exit(0)
        } catch {
            print("❌ Remote transcription failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else if let engineIndex = CommandLine.arguments.firstIndex(of: "--test-engine"), engineIndex + 2 < CommandLine.arguments.count {
    // ponytail: single generic key check for every Remote STT Engine; per-engine flags if this one confuses users.
    let modeArg = CommandLine.arguments[engineIndex + 1]
    let credential = CommandLine.arguments[engineIndex + 2]
    let engine: any SpeechToTextEngine
    switch modeArg {
    case "gemini":
        engine = GeminiSTTEngine(config: GeminiSTTConfig(apiKey: credential))
    case "deepgram":
        engine = DeepgramSTTEngine(config: DeepgramSTTConfig(apiKey: credential))
    case "assemblyai":
        engine = AssemblyAISTTEngine(config: AssemblyAISTTConfig(apiKey: credential))
    case "speechmatics":
        engine = SpeechmaticsSTTEngine(config: SpeechmaticsSTTConfig(apiKey: credential))
    case "revai":
        engine = RevAISTTEngine(config: RevAISTTConfig(apiKey: credential))
    case "elevenlabs":
        engine = ElevenLabsSTTEngine(config: ElevenLabsSTTConfig(apiKey: credential))
    case "cloudflare":
        let parts = credential.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            print("❌ Cloudflare needs \"<accountId>:<apiToken>\" as credential.")
            exit(2)
        }
        engine = CloudflareSTTEngine(config: CloudflareSTTConfig(accountID: parts[0], apiToken: parts[1]))
    default:
        print("❌ Unknown engine mode \"\(modeArg)\".")
        exit(2)
    }
    print("🌐 Kanso Dictate: Testing \(engine.displayName)...")
    let recorder = AudioRecorder()
    Task {
        do {
            print("🎙️ Recording 3 seconds for transcription test...")
            try recorder.startRecording()
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let recording = try recorder.stopRecording()
            print("⏳ Uploading \(recording.wavData.count) bytes to \(engine.displayName)...")
            let result = try await engine.transcribe(audioData: recording.wavData, language: "en", prompt: nil)
            print("✔ Transcription Succeeded! Result:")
            print("  - Text: \"\(result.text)\"")
            print("  - Duration: \(String(format: "%.2f", result.durationSeconds))s")
            exit(0)
        } catch {
            print("❌ Transcription failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else if let injectIndex = CommandLine.arguments.firstIndex(of: "--test-inject"), injectIndex + 1 < CommandLine.arguments.count {
    let textToPaste = CommandLine.arguments[injectIndex + 1]
    print("⌨️ Kanso Dictate: Testing TextInjector with simulated Cmd+V...")
    print("Switch focus to any text box in 2 seconds...")

    Task {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let injector = TextInjector(restoreDelayMs: 200)
        do {
            try await injector.inject(text: textToPaste)
            print("✔ Text injected successfully: \"\(textToPaste)\"")
            print("  - Clipboard will restore in 200ms.")
            try? await Task.sleep(nanoseconds: 300_000_000)
            exit(0)
        } catch {
            print("❌ Text injection failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else if let shotIndex = CommandLine.arguments.firstIndex(of: "--screenshot-settings"), shotIndex + 1 < CommandLine.arguments.count {
    // Diagnostic: render the Settings window offscreen to a PNG so GUI
    // layout can be verified headlessly (no Screen Recording permission).
    // Usage: --screenshot-settings <output.png> [width] [height]
    let outputPath = CommandLine.arguments[shotIndex + 1]
    let width = shotIndex + 2 < CommandLine.arguments.count ? Double(CommandLine.arguments[shotIndex + 2]) ?? 720 : 720
    let height = shotIndex + 3 < CommandLine.arguments.count ? Double(CommandLine.arguments[shotIndex + 3]) ?? 980 : 980
    // The swift-run binary has its own defaults domain; seed the provider
    // choice from the installed app's so the shot matches the real UI.
    if let suite = UserDefaults(suiteName: "com.amaldevice.KansoDictate"),
       let mode = suite.string(forKey: "stt_provider_mode") {
        UserDefaults.standard.set(mode, forKey: "stt_provider_mode")
    }
    Task { @MainActor in
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.appearance = NSAppearance(named: .darkAqua)
        let coordinator = DictationCoordinator(secrets: CachedSecretStore(KeychainSecretStore()))
        let windowManager = WindowManager()
        windowManager.openSettings(coordinator: coordinator)
        guard let window = windowManager.settingsWindow, let view = window.contentView else {
            print("❌ Screenshot failed: Settings window unavailable.")
            exit(1)
        }
        window.setContentSize(NSSize(width: width, height: height))
        try? await Task.sleep(nanoseconds: 600_000_000)
        view.wantsLayer = true
        view.layoutSubtreeIfNeeded()
        guard let layer = view.layer else {
            print("❌ Screenshot failed: content view has no layer.")
            exit(1)
        }
        let scale: CGFloat = 2
        let pixelWidth = Int(view.bounds.width * scale)
        let pixelHeight = Int(view.bounds.height * scale)
        guard let context = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            print("❌ Screenshot failed: cannot create bitmap context.")
            exit(1)
        }
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)
        // CALayer renders with a bottom-left origin; flip vertically so
        // the bitmap matches the on-screen flipped view.
        context.translateBy(x: 0, y: view.bounds.height)
        context.scaleBy(x: 1, y: -1)
        layer.render(in: context)
        guard let image = context.makeImage() else {
            print("❌ Screenshot failed: cannot encode PNG.")
            exit(1)
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("❌ Screenshot failed: cannot encode PNG.")
            exit(1)
        }
        do {
            try data.write(to: URL(fileURLWithPath: outputPath))
            print("✔ Settings screenshot written to \(outputPath)")
            exit(0)
        } catch {
            print("❌ Screenshot failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else {
    // Launch MenuBarExtra App
    KansoDictateApp.main()
}
