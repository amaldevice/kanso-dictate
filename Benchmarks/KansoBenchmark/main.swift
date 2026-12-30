import AVFoundation
import Foundation
import KansoCore

// Compares local Indonesian speech models on your own recordings (#81).
// See Benchmarks/README.md.

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Clip {
    let file: URL
    let condition: String
    let reference: String
}

struct Outcome: Codable {
    let file: String
    let text: String
    let seconds: Double
}

struct Report: Codable {
    var plain: [Outcome] = []
    /// Same clips with keywords; nil for engines without keyword support.
    var biased: [Outcome]?
    var audioSeconds = 0.0
    var modelBytes = 0
    var peakMemoryBytes = 0
}

let models = URL(fileURLWithPath: ".build/benchmark-models", isDirectory: true)
let engines = ["arbo-v7-soup50", "arbo-v4-distill", "whisperkit-base", "spacewave", "tinyasr"]

func arboVariant(_ engine: String) -> WhistleModelVariant {
    let shipped = WhistleModelVariant.whistleID
    guard engine == "arbo-v4-distill" else { return shipped }
    return WhistleModelVariant(
        id: engine,
        displayName: engine,
        downloadURL: shipped.downloadURL.deletingLastPathComponent().appendingPathComponent("whistle-id-v4-distill.cact"),
        sha256: "c7116c553df9834ed24fa8b4f1b26829ab88820504af610446d3eba5d7e1dc96",
        relativePath: "whistle-id/whistle-id-v4-distill.cact",
        approximateSize: "",
        supportedLanguages: shipped.supportedLanguages
    )
}

func readClips(_ folder: URL) throws -> [Clip] {
    let list = folder.appendingPathComponent("clips.tsv")
    guard let text = try? String(contentsOf: list, encoding: .utf8) else {
        throw Failure("\(list.path) not found; record first with: swift run KansoBenchmark record \(folder.path)")
    }
    return try text.split(whereSeparator: \.isNewline).map { line in
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, !normalizedWords(fields[2]).isEmpty else {
            throw Failure("expected file<TAB>condition<TAB>transcript in clips.tsv: \(line)")
        }
        return Clip(file: folder.appendingPathComponent(fields[0]), condition: fields[1], reference: fields[2])
    }
}

/// Any audio file as 16 kHz mono samples.
func readSamples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    guard file.length > 0,
          let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
        throw Failure("cannot read \(url.path)")
    }
    try file.read(into: input)
    let capacity = AVAudioFrameCount(Double(file.length) * 16_000 / file.processingFormat.sampleRate) + 1_024
    let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    nonisolated(unsafe) var pending: AVAudioPCMBuffer? = input
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        defer { pending = nil }
        status.pointee = pending == nil ? .endOfStream : .haveData
        return pending
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
}

func size(of url: URL) -> Int {
    let keys: Set<URLResourceKey> = [.fileSizeKey]
    if let bytes = try? url.resourceValues(forKeys: keys).fileSize, bytes > 0,
       (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false { return bytes }
    let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
    return (files?.allObjects as? [URL] ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: keys).fileSize) ?? 0) }
}

/// Child process: one engine only, so peak memory is that engine's own.
func measure(_ engine: String, clips: [Clip], keywords: [String]) async throws -> Report {
    typealias Transcribe = ([Float]) async throws -> String
    var report = Report()
    let plain: Transcribe
    var biased: Transcribe?
    let modelLocation: () -> URL

    switch engine {
    case "arbo-v7-soup50", "arbo-v4-distill":
        func transcriber(_ keywords: [String]) -> (WhistleEngine, Transcribe) {
            let whistle = WhistleEngine(config: WhistleConfig(
                variant: arboVariant(engine), downloadBase: models, language: "id", keywords: keywords
            ))
            return (whistle, { try await whistle.transcribe(samples: $0).text })
        }
        let (whistle, run) = transcriber([])
        plain = run
        if !keywords.isEmpty { biased = transcriber(keywords).1 }
        modelLocation = { whistle.effectiveModelURL }
    case "whisperkit-base":
        let whisper = WhisperKitEngine(config: WhisperKitConfig(modelVariant: "openai_whisper-base", downloadBase: models))
        plain = { try await whisper.transcribe(samples: $0, language: "id").text }
        modelLocation = {
            let files = FileManager.default.enumerator(at: models, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            // The downloader keeps a metadata folder of the same name.
            return files.filter { $0.lastPathComponent == "openai_whisper-base" }
                .max { size(of: $0) < size(of: $1) } ?? whisper.effectiveModelFolder
        }
    case "spacewave":
        let directory = models.appendingPathComponent("spacewave", isDirectory: true)
        try await StreamingZipformer.download(to: directory)
        let zipformer = try StreamingZipformer(directory: directory)
        plain = { try zipformer.transcribe($0) }
        modelLocation = { directory }
    case "tinyasr":
        let directory = models.appendingPathComponent("tinyasr", isDirectory: true)
        func transcriber(_ keywords: [String]) -> Transcribe {
            let tinyASR = TinyASREngine(config: TinyASRConfig(keywords: keywords, modelDirectory: directory))
            return {
                let wav = WAVWriter.createWAVData(from: $0, sampleRate: 16_000, channels: 1)
                return try await tinyASR.transcribe(audioData: wav, language: "id", prompt: nil).text
            }
        }
        plain = transcriber([])
        if !keywords.isEmpty { biased = transcriber(keywords) }
        modelLocation = { directory }
    default:
        throw Failure("unknown engine \(engine); have \(engines.joined(separator: ", "))")
    }

    let audio = try clips.map { try readSamples($0.file) }
    report.audioSeconds = audio.reduce(0) { $0 + Double($1.count) / 16_000 }
    func runAll(_ transcribe: Transcribe) async throws -> [Outcome] {
        var outcomes: [Outcome] = []
        for (clip, samples) in zip(clips, audio) {
            let start = ContinuousClock.now
            let text = try await transcribe(samples)
            let elapsed = (ContinuousClock.now - start) / .seconds(1)
            outcomes.append(Outcome(file: clip.file.lastPathComponent, text: text, seconds: elapsed))
        }
        return outcomes
    }
    _ = try await plain(audio[0]) // Downloads, loads and warms up, untimed.
    report.plain = try await runAll(plain)
    if let biased { report.biased = try await runAll(biased) }

    report.modelBytes = size(of: modelLocation())
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    report.peakMemoryBytes = usage.ru_maxrss
    return report
}

func percent(_ part: Int, _ whole: Int) -> String {
    whole == 0 ? "–" : String(format: "%.1f%%", 100 * Double(part) / Double(whole))
}

func compare(folder: URL, engines selected: [String]) throws {
    if let unknown = selected.first(where: { !engines.contains($0) }) {
        throw Failure("unknown model \(unknown); have \(engines.joined(separator: ", "))")
    }
    let clips = try readClips(folder)
    guard !clips.isEmpty else { throw Failure("clips.tsv is empty") }
    let keywords = readKeywords(folder)
    let conditions = clips.map(\.condition).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    let references = clips.map { normalizedWords($0.reference) }
    let words = references.reduce(0) { $0 + $1.count }

    func errors(_ outcomes: [Outcome], in condition: String? = nil) -> String {
        var wrong = 0, total = 0
        for (i, clip) in clips.enumerated() where condition == nil || clip.condition == condition {
            wrong += wordErrors(reference: references[i], output: normalizedWords(outcomes[i].text))
            total += references[i].count
        }
        return percent(wrong, total)
    }
    func hits(_ outcomes: [Outcome]) -> String {
        let counts = zip(references, outcomes).map {
            keywordHits(keywords, reference: $0, output: normalizedWords($1.text))
        }
        return "\(counts.reduce(0) { $0 + $1.found })/\(counts.reduce(0) { $0 + $1.spoken })"
    }

    var table = ["| Model | WER | " + conditions.map { "WER \($0)" }.joined(separator: " | ") + " | Median latency | Real-time factor | Peak RSS | Model size |",
                 "|---" + String(repeating: "|---:", count: conditions.count + 5) + "|"]
    var biasing = ["| Model | WER without | WER with | Keywords found without | with |", "|---|---:|---:|---:|---:|"]
    var details = ["file\tcondition\tmodel\tkeywords\terrors\ttranscript"]
    details += clips.map { "\($0.file.lastPathComponent)\t\($0.condition)\treference\t\t\t\($0.reference)" }

    for engine in selected {
        FileHandle.standardError.write(Data("Running \(engine)…\n".utf8))
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("kanso-benchmark-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: result) }
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["measure", folder.path, engine, result.path]
        child.standardOutput = FileHandle.standardError
        try child.run()
        child.waitUntilExit()
        guard child.terminationStatus == 0, let data = try? Data(contentsOf: result) else {
            table.append("| \(engine) | failed |" + String(repeating: " |", count: conditions.count + 4))
            continue
        }
        let report = try JSONDecoder().decode(Report.self, from: data)
        let latency = report.plain.map(\.seconds).sorted()
        let cells = [errors(report.plain)] + conditions.map { errors(report.plain, in: $0) } + [
            String(format: "%.2f s", latency[latency.count / 2]),
            String(format: "%.3f", latency.reduce(0, +) / report.audioSeconds),
            "\(report.peakMemoryBytes / 1_000_000) MB",
            String(format: "%.1f MB", Double(report.modelBytes) / 1_000_000),
        ]
        table.append("| \(engine) | " + cells.joined(separator: " | ") + " |")
        for (label, outcomes) in [("no", report.plain), ("yes", report.biased ?? [])] {
            for (i, outcome) in outcomes.enumerated() {
                let wrong = wordErrors(reference: references[i], output: normalizedWords(outcome.text))
                let text = outcome.text.replacingOccurrences(of: "[\t\n]", with: " ", options: .regularExpression)
                details.append("\(outcome.file)\t\(clips[i].condition)\t\(engine)\t\(label)\t\(wrong)\t\(text)")
            }
        }
        if let biased = report.biased {
            biasing.append("| \(engine) | \(errors(report.plain)) | \(errors(biased)) | \(hits(report.plain)) | \(hits(biased)) |")
        }
    }

    var output = "\(clips.count) clips, \(words) words.\n\n" + table.joined(separator: "\n") + "\n"
    if biasing.count > 2 { output += "\nKeyword biasing:\n\n" + biasing.joined(separator: "\n") + "\n" }
    print("\n" + output)
    try output.write(to: folder.appendingPathComponent("results.md"), atomically: true, encoding: .utf8)
    try (details.joined(separator: "\n") + "\n")
        .write(to: folder.appendingPathComponent("transcripts.tsv"), atomically: true, encoding: .utf8)
    print("Saved results.md (numbers only) and transcripts.tsv (every transcript) in \(folder.path)")
}

func readKeywords(_ folder: URL) -> [String] {
    WhistleConfig.parseKeywords((try? String(contentsOf: folder.appendingPathComponent("keywords.txt"), encoding: .utf8)) ?? "")
}

/// Shows each sentence and records it; sentences already recorded are skipped.
func record(folder: URL) async throws {
    guard await AVCaptureDevice.requestAccess(for: .audio) else {
        throw Failure("allow the microphone for your terminal in System Settings → Privacy & Security → Microphone")
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let sentences = try String(contentsOfFile: "Benchmarks/sentences-id.tsv", encoding: .utf8)
        .split(whereSeparator: \.isNewline)
        .map { $0.split(separator: "\t", maxSplits: 1).map(String.init) }
    let keywords = folder.appendingPathComponent("keywords.txt")
    if !FileManager.default.fileExists(atPath: keywords.path) {
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "Benchmarks/keywords-id.txt"), to: keywords)
    }
    let list = folder.appendingPathComponent("clips.tsv")
    var lines = ((try? String(contentsOf: list, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).map(String.init)
    let recorder = AudioRecorder()
    var condition = ""
    for (i, sentence) in sentences.enumerated() {
        let name = String(format: "%02d.wav", i + 1)
        if lines.contains(where: { $0.hasPrefix(name + "\t") }) { continue }
        if sentence[0] != condition {
            condition = sentence[0]
            print(condition == "bising"
                ? "\n=== BISING: nyalakan kipas, musik, atau TV dulu ==="
                : "\n=== \(condition.uppercased()): ruangan tenang ===")
        }
        while true {
            print("\n[\(i + 1)/\(sentences.count)] \(sentence[1])\nEnter untuk mulai merekam (q untuk berhenti dulu): ", terminator: "")
            guard let answer = readLine(), answer != "q" else { return }
            try recorder.startRecording()
            print("● Merekam. Baca kalimatnya, lalu Enter: ", terminator: "")
            _ = readLine()
            let recording = try recorder.stopRecording()
            let peak = recording.samples.map(abs).max() ?? 0
            if peak < 0.01 { print("⚠️  Hampir tidak ada suara; periksa mikrofon.") }
            print(String(format: "%.1f detik. Enter untuk simpan, u untuk ulangi: ", recording.durationSeconds), terminator: "")
            if readLine() == "u" { continue }
            try recording.wavData.write(to: folder.appendingPathComponent(name))
            lines.append("\(name)\t\(sentence[0])\t\(sentence[1])")
            try (lines.joined(separator: "\n") + "\n").write(to: list, atomically: true, encoding: .utf8)
            break
        }
    }
    print("\nSelesai. Sekarang jalankan: swift run -c release KansoBenchmark run \(folder.path)")
}

setvbuf(stdout, nil, _IONBF, 0)
checkScoring()
let arguments = Array(CommandLine.arguments.dropFirst())
do {
    guard arguments.count >= 2 else {
        throw Failure("usage: KansoBenchmark record <folder> | run <folder> [\(engines.joined(separator: "|")) …]")
    }
    let folder = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
    switch arguments[0] {
    case "record":
        try await record(folder: folder)
    case "run":
        try compare(folder: folder, engines: arguments.count > 2 ? Array(arguments[2...]) : engines)
    case "measure" where arguments.count == 4:
        let report = try await measure(arguments[2], clips: readClips(folder), keywords: readKeywords(folder))
        try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: arguments[3]))
    default:
        throw Failure("unknown command \(arguments[0])")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
