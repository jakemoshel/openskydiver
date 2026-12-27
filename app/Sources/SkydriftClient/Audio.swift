import Accelerate
import AVFoundation
import Foundation

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let converter: AVAudioConverter

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter.microphone(from: input, to: Self.outputFormat) else { return nil }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        guard let out = converter.convertChunk(buffer), let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

extension AVAudioConverter {
    static func microphone(from input: AVAudioFormat, to output: AVAudioFormat) -> AVAudioConverter? {
        let converter = AVAudioConverter(from: input, to: output)
        // Core Audio can map every discrete mic channel to silence when asked for mono.
        if input.channelCount > 2 || input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | 2) {
            converter?.channelMap = [0]
        }
        return converter
    }

    /// Convert one buffer of a continuous stream; the resampler keeps its
    /// short tail for the next one.
    func convertChunk(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * outputFormat.sampleRate / buffer.format.sampleRate + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var fed = false
        var err: NSError?
        convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return err == nil ? out : nil
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []
    var readOffset = 0

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        if readOffset == pending.count {
            pending.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        pending.append(contentsOf: samples)
        let available = pending.count - readOffset
        guard available >= samplesPerChunk else { return [] }
        let chunkCount = available / samplesPerChunk
        var out: [Data] = []
        out.reserveCapacity(chunkCount)
        for _ in 0..<chunkCount {
            let end = readOffset + samplesPerChunk
            out.append(Self.littleEndian(pending[readOffset..<end]))
            readOffset = end
        }
        if readOffset == pending.count {
            pending.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= max(samplesPerChunk * 4, pending.count / 2) {
            pending.removeFirst(readOffset)
            readOffset = 0
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard readOffset < pending.count else { return nil }
        defer {
            pending.removeAll()
            readOffset = 0
        }
        return Self.littleEndian(pending[readOffset...])
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        littleEndian(s[...])
    }

    private static func littleEndian(_ s: ArraySlice<Int16>) -> Data {
        guard !s.isEmpty else { return Data() }
        #if _endian(little)
        return s.withUnsafeBytes { Data($0) }
        #else
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
        #endif
    }
}

/// RMS level in 0...1 (dBFS -50...0 mapped linearly), drives the listening rings.
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: s.count) { floats in
            var rmsValue: Float = 0
            s.withUnsafeBufferPointer { buf in
                vDSP_vflt16(buf.baseAddress!, 1, floats.baseAddress!, 1, vDSP_Length(buf.count))
                vDSP_rmsqv(floats.baseAddress!, 1, &rmsValue, vDSP_Length(buf.count))
            }
            return Double(rmsValue) / 32768.0
        }
    }

    public static func level(_ s: [Int16]) -> Double { level(rms: rms(s)) }

    /// Same for samples in -1...1.
    public static func level(_ s: [Float]) -> Double {
        guard !s.isEmpty else { return 0 }
        var rmsValue: Float = 0
        s.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress!, 1, &rmsValue, vDSP_Length(buf.count))
        }
        return level(rms: Double(rmsValue))
    }

    static func level(rms r: Double) -> Double {
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Microphone -> 24 kHz mono PCM16 chunks. Starting it opens the mic (and may
/// prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer {
    let engine = AVAudioEngine()
    var converter: PCMConverter?
    var chunker = PCMChunker()
    public var onChunk: ((Data) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public private(set) var running = false

    public init() {}

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    public func start() throws {
        guard !running else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        converter = PCMConverter(from: fmt)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf) }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)  // a second tap on the next try would crash the app
            throw error
        }
        running = true
    }

    public func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        if converter == nil { converter = PCMConverter(from: buf.format) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }
}
