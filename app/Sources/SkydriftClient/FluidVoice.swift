import AVFoundation
import FluidAudio
import Foundation

/// The real models behind `ParakeetVoiceEngine`: Silero speech detection and
/// Parakeet transcription with either MLX or Core ML.
public enum FluidVoice {
    public static let load: VoiceModelLoader = { version, folder, progress in
        let parakeetManifest = folder.appendingPathComponent(VoiceModelVersion.parakeetMLX.modelEntry)
        if version == .parakeetMLX, !FileManager.default.fileExists(atPath: parakeetManifest.path) {
            throw MissingParakeetMLXInstall()
        }
        try prepareModelDirectory(folder)
        let detector = try await VadManager(config: VadConfig(defaultThreshold: 0.90), modelDirectory: folder)
        let report: ProgressHandler = { p in
            // Downloading is the first half of FluidAudio's scale; compiling takes
            // a few seconds at the end.
            if case .downloading = p.phase { progress(min(0.95, p.fractionCompleted * 1.9)) }
        }
        switch version {
        case .parakeetMLX:
            let fallbackWorker = syncParakeetWorker(manifest: parakeetManifest, in: folder)
            let worker = try await LocalSpeechWorker.load(parakeetManifest, workerOverride: fallbackWorker)
            return VoiceModels(detector: SileroDetector(detector), transcriber: worker)
        case .unified:
            let manager = UnifiedAsrManager()
            try await manager.loadModels(to: folder, progressHandler: report)
            return VoiceModels(detector: SileroDetector(detector), transcriber: UnifiedTranscriber(manager: manager))
        case .v3:
            // FluidAudio stores the files next to the folder name it is given.
            let models = try await AsrModels.downloadAndLoad(to: folder.appendingPathComponent(version.modelEntry), version: .v3, progressHandler: report)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return VoiceModels(detector: SileroDetector(detector), transcriber: ParakeetTranscriber(manager: manager))
        }
    }

    private struct MissingParakeetMLXInstall: LocalizedError {
        var errorDescription: String? {
            "Parakeet v3 (8-bit) is missing. In the OpenSkyDiver checkout, run scripts/setup-local-ai.sh --voice-only."
        }
    }

    static func prepareModelDirectory(_ folder: URL) throws {
        let files = FileManager.default
        if !files.fileExists(atPath: folder.path),
           (try? files.destinationOfSymbolicLink(atPath: folder.path)) != nil {
            // Older source installs could link the cache to a checkout that was moved.
            try files.removeItem(at: folder)
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    static func parakeetWorkerSourceURL(bundle: Bundle = .main, installRoot: String? = BrainProcess.readInstall()?.root) -> URL? {
        if let bundled = bundle.url(forResource: "parakeet_worker", withExtension: "py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        if let installRoot {
            let repoWorker = URL(fileURLWithPath: installRoot).appendingPathComponent("src/skydrift/parakeet_worker.py")
            if FileManager.default.fileExists(atPath: repoWorker.path) {
                return repoWorker
            }
        }
        return nil
    }

    @discardableResult
    static func syncParakeetWorker(manifest: URL, in folder: URL, source: URL? = parakeetWorkerSourceURL()) -> URL? {
        guard let source,
              let sourceData = try? Data(contentsOf: source),
              let manifestData = try? Data(contentsOf: manifest),
              let install = try? JSONDecoder().decode(LocalSpeechWorker.Install.self, from: manifestData) else {
            return nil
        }
        let workerURL = URL(fileURLWithPath: install.worker)
        let resolvedWorker = workerURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedFolder = folder.resolvingSymlinksInPath().standardizedFileURL
        let prefix = resolvedFolder.path.hasSuffix("/") ? resolvedFolder.path : resolvedFolder.path + "/"
        guard resolvedWorker.lastPathComponent == "parakeet_worker.py",
              resolvedWorker.path.hasPrefix(prefix) else {
            return nil
        }
        if (try? Data(contentsOf: workerURL)) == sourceData {
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: workerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sourceData.write(to: workerURL, options: .atomic)
            AppLog.shared.write("refreshed Parakeet speech worker from \(source.lastPathComponent)")
            return nil
        } catch {
            AppLog.shared.write("could not refresh Parakeet speech worker (\(error.localizedDescription)); using bundled worker")
            return source
        }
    }
}

actor SileroDetector: SpeechDetecting {
    private let manager: VadManager
    private var state = VadStreamState.initial()

    init(_ manager: VadManager) { self.manager = manager }

    func process(_ chunk: [Float], pause: Double) async throws -> SpeechEvent? {
        let result = try await manager.processStreamingChunk(chunk, state: state, config: Self.segmentation(pause: pause))
        state = result.state
        return result.event.map { $0.isStart ? .started : .ended }
    }

    func reset() { state = .initial() }

    /// Strictly positive floor for `minSilenceDuration`. At 0, FluidAudio's
    /// streaming state machine (`processedSamples - silenceStart >= 0`) ends
    /// speech on the very first silent chunk or brief breath; keeping it > 0
    /// guarantees at least two consecutive silent chunks before `.ended`.
    static let minSilenceFloor = 0.05

    /// FluidAudio starts counting silence at the end of the first silent
    /// chunk, so that chunk is taken off the requested pause.
    static func segmentation(pause: Double) -> VadSegmentationConfig {
        let chunk = Double(VoiceAudio.chunk) / Double(VoiceAudio.sampleRate)
        return VadSegmentationConfig(minSilenceDuration: max(minSilenceFloor, pause - chunk))
    }
}

struct UnifiedTranscriber: SpeechTranscribing {
    let manager: UnifiedAsrManager

    func transcribe(_ samples: [Float]) async throws -> String { try await manager.transcribe(samples) }
}

struct ParakeetTranscriber: SpeechTranscribing {
    let manager: AsrManager

    func transcribe(_ samples: [Float]) async throws -> String {
        var state = try TdtDecoderState()  // each utterance stands alone
        return try await manager.transcribe(samples, decoderState: &state).text
    }
}

/// The default microphone as 16 kHz mono Float32. Follows device changes
/// (AirPods connected, a display unplugged) while running.
public final class MicrophoneSource: VoiceAudioSource {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(VoiceAudio.sampleRate), channels: 1, interleaved: false)!

    enum MicrophoneError: LocalizedError {
        case noInput
        var errorDescription: String? { "no input device" }
    }

    private lazy var engine = AVAudioEngine()
    private let voiceProcessing: Bool
    private var onSamples: (@Sendable ([Float]) -> Void)?
    private var observer: NSObjectProtocol?

    public init(voiceProcessing: Bool = false) {
        self.voiceProcessing = voiceProcessing
    }

    public func start(_ onSamples: @escaping @Sendable ([Float]) -> Void) throws {
        self.onSamples = onSamples
        do {
            if voiceProcessing {
                let input = engine.inputNode
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: false, duckingLevel: .min
                )
            }
            try open()
        } catch {
            guard voiceProcessing else {
                self.onSamples = nil
                throw error
            }
            NSLog("Skydrift: using standard microphone capture: %@", error.localizedDescription)
            engine = AVAudioEngine()
            do {
                try open()
            } catch {
                self.onSamples = nil
                throw error
            }
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.onSamples != nil else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            do { try self.open() } catch { NSLog("Skydrift: microphone lost: %@", error.localizedDescription) }
        }
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        onSamples = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()
    }

    private func open() throws {
        guard let onSamples else { return }
        let input = engine.inputNode
        let native = input.outputFormat(forBus: 0)
        guard native.sampleRate > 0, native.channelCount > 0, let converter = AVAudioConverter.microphone(from: native, to: Self.format) else {
            throw MicrophoneError.noInput
        }
        AppLog.shared.write("microphone format: \(native.channelCount) channels at \(native.sampleRate) Hz")
        input.installTap(onBus: 0, bufferSize: 2048, format: native) { buffer, _ in
            let samples = Self.samples(buffer, converter)
            if !samples.isEmpty { onSamples(samples) }
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    static func samples(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) -> [Float] {
        guard let out = converter.convertChunk(buffer), let p = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}
