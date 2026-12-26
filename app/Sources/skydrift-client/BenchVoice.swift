import AVFoundation
import SkydriftClient
import SkydriftCore

/// `skydrift-client bench-voice [--runs 5] [--version unified|v3|parakeetMLX] [--out PATH]`
///
/// Speaks three sentences into files with the Mac's own voice and times the
/// real voice models on them. No microphone, no brain, no sound.
///
/// Prints JSON lines, one `meta` row and then one `sample` row per run, to
/// stdout or PATH; progress and the summary go to stderr. Failed runs are
/// recorded and counted, never dropped, and make the exit code 1.
enum BenchVoice {
    private struct Meta: Encodable {
        let kind = "meta"
        let bench = "voice"
        let app = Skydrift.version
        let date = ISO8601DateFormatter().string(from: Date())
        let chip = BenchVoice.chip
        let macos = ProcessInfo.processInfo.operatingSystemVersionString
        let version: String
        let runs: Int
        let voice: String
        let pause_s = ParakeetVoiceEngine.defaultEndOfSpeechPause
        let chunk_ms = VoiceAudio.chunk * 1000 / VoiceAudio.sampleRate
        let silence_s = VoiceBench.silence
        let load_ms: Double
    }

    private struct Sample: Encodable {
        let kind = "sample"
        let clip: String
        let run: Int
        let audio_s: Double
        var ok = false
        var endpoint_ms: Double?
        var detector_ms: Double?
        var transcribe_ms: Double?
        var utterances: Int?
        var text: String?
        var missing: [String]?
        var error: String?
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ why: String) { errorDescription = why }
    }

    private static let usage = "bench-voice [--runs N] [--version unified|v3|parakeetMLX] [--out PATH]"

    static func run(_ args: Args) {
        guard args.positional.isEmpty, args.flags.isEmpty, Set(args.options.keys).isSubset(of: ["runs", "version", "out"]) else { fail("usage: \(usage)") }
        guard let runs = Int(args.options["runs"] ?? "5"), runs > 0 else { fail("--runs needs a whole number above 0") }
        guard let version = VoiceModelVersion(rawValue: args.options["version"] ?? "parakeetMLX") else { fail("--version is unified, v3, or parakeetMLX") }
        let out: FileHandle
        if let path = args.options["out"] {
            // Opened first: a bad path must not cost a whole run.
            guard FileManager.default.createFile(atPath: path, contents: nil), let file = FileHandle(forWritingAtPath: path) else { fail("cannot write \(path)") }
            out = file
        } else {
            out = .standardOutput
        }
        Task {
            do {
                exit(try await bench(version: version, runs: runs, out: out) ? 0 : 1)
            } catch {
                fail(error.localizedDescription)
            }
        }
        dispatchMain()
    }

    /// False when a run failed or misheard.
    private static func bench(version: VoiceModelVersion, runs: Int, out: FileHandle) async throws -> Bool {
        let (voice, recordings) = try record(VoiceBench.clips)
        note("loading voice model \(version.rawValue) from \(ParakeetVoiceEngine.defaultModelsFolder.path) (downloaded first if missing)")
        let began = ContinuousClock.now
        let models = try await FluidVoice.load(version, ParakeetVoiceEngine.defaultModelsFolder) { _ in }
        let loaded = VoiceBench.milliseconds(since: began)
        try write(Meta(version: version.rawValue, runs: runs, voice: voice, load_ms: rounded(loaded)), to: out)

        for (clip, audio) in zip(VoiceBench.clips, recordings) {
            note("warming up: \(clip.name)")
            _ = try? await VoiceBench.measure(padded(audio, lead: 0), with: models)  // a failure shows up in the runs
        }
        var samples: [Sample] = []
        for run in 0..<runs {
            for (clip, audio) in zip(VoiceBench.clips, recordings) {
                let sample = await measure(clip, audio, run: run, of: runs, with: models)
                try write(sample, to: out)
                samples.append(sample)
            }
        }
        note(summary(samples))
        return samples.allSatisfy(\.ok)
    }

    private static func measure(_ clip: VoiceBench.Clip, _ audio: [Float], run: Int, of runs: Int, with models: VoiceModels) async -> Sample {
        var sample = Sample(clip: clip.name, run: run, audio_s: rounded(Double(audio.count) / Double(VoiceAudio.sampleRate), digits: 2))
        do {
            let m = try await VoiceBench.measure(padded(audio, lead: VoiceBench.lead(run: run, of: runs)), with: models)
            let missing = VoiceBench.missing(clip.words, in: m.text)
            (sample.endpoint_ms, sample.detector_ms, sample.transcribe_ms) = (rounded(m.endpointMs), rounded(m.detectorMs), rounded(m.transcribeMs))
            (sample.utterances, sample.text, sample.missing, sample.ok) = (m.utterances, m.text, missing, missing.isEmpty)
        } catch {
            sample.error = error.localizedDescription
        }
        return sample
    }

    // MARK: - Speech

    /// Each clip as 16 kHz mono samples, and the voice that spoke them. The
    /// files are gone when this returns.
    private static func record(_ clips: [VoiceBench.Clip]) throws -> (voice: String, samples: [[Float]]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The same English voice on every Mac, unless it was removed.
        let voice = "Samantha"
        if let samples = try? clips.map({ try record($0, voice: voice, in: folder) }) { return (voice, samples) }
        return ("system default", try clips.map { try record($0, voice: nil, in: folder) })
    }

    private static func record(_ clip: VoiceBench.Clip, voice: String?, in folder: URL) throws -> [Float] {
        let spoken = folder.appendingPathComponent("\(clip.name).aiff"), converted = folder.appendingPathComponent("\(clip.name).wav")
        try launch("/usr/bin/say", (voice.map { ["-v", $0] } ?? []) + ["-o", spoken.path, clip.text])
        try launch("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEF32@\(VoiceAudio.sampleRate)", "-c", "1", spoken.path, converted.path])
        let file = try AVAudioFile(forReading: converted, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure("say recorded nothing for “\(clip.text)”")
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData else { throw Failure("cannot read the recording of “\(clip.text)”") }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
    }

    private static func launch(_ tool: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure("\(tool) failed with exit code \(p.terminationStatus)") }
    }

    private static func padded(_ audio: [Float], lead: Int) -> [Float] {
        [Float](repeating: 0, count: lead) + audio + [Float](repeating: 0, count: Int(VoiceBench.silence * Double(VoiceAudio.sampleRate)))
    }

    // MARK: - Output

    private static func write(_ row: some Encodable, to out: FileHandle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try out.write(contentsOf: try encoder.encode(row) + Data("\n".utf8))
    }

    private static func summary(_ samples: [Sample]) -> String {
        func cell(_ s: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - s.count)) + s }
        func stats(_ values: [Double]) -> String {
            guard let middle = VoiceBench.median(values), let most = values.max() else { return "-" }
            return String(format: "%.0f / %.0f", middle, most)
        }
        let head = "clip".padding(toLength: 8, withPad: " ", startingAt: 0) + cell("audio s", 9) + cell("endpoint ms", 15) + cell("transcribe ms", 16) + cell("ok", 8)
        let rows = VoiceBench.clips.map { clip in
            let mine = samples.filter { $0.clip == clip.name }
            return clip.name.padding(toLength: 8, withPad: " ", startingAt: 0) + cell(String(format: "%.2f", mine.first?.audio_s ?? 0), 9)
                + cell(stats(mine.compactMap(\.endpoint_ms)), 15) + cell(stats(mine.compactMap(\.transcribe_ms)), 16)
                + cell("\(mine.filter(\.ok).count)/\(mine.count)", 8)
        }
        return (["", head] + rows + ["median / slowest"]).joined(separator: "\n")
    }

    private static func note(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

    private static func rounded(_ value: Double, digits: Int = 1) -> Double {
        let scale = pow(10, Double(digits))
        return (value * scale).rounded() / scale
    }

    private static var chip: String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
