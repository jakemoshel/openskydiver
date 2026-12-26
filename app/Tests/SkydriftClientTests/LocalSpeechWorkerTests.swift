import Darwin
import Foundation
import Testing
@testable import SkydriftClient

@Suite struct LocalSpeechWorkerTests {
    /// Stands in for parakeet_worker.py: its first run never answers, later runs do.
    private static let script = """
    import json, pathlib, sys, time
    marker = pathlib.Path(sys.argv[1]) / "started"
    hangs = not marker.exists()
    marker.touch()
    print("{}", flush=True)
    for line in sys.stdin:
        if hangs:
            time.sleep(60)
        print(json.dumps({"text": "hello"}), flush=True)
    """

    @Test func aTimedOutWorkerIsReplacedOnTheNextCall() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("worker.py")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        let manifest = folder.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": script.path, "model": folder.path]).write(to: manifest)

        let worker = try await LocalSpeechWorker.load(manifest)
        await #expect(throws: (any Error).self) { try await worker.transcribe([0, 0]) }
        #expect(try await worker.transcribe([0, 0]) == "hello")
        #expect(try await worker.transcribe([0, 0]) == "hello")
    }

    @Test func aHungWorkerDuringLargePayloadWriteTimesOutWithoutDeadlock() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-worker-hung-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("pid")
        let marker = folder.appendingPathComponent("started")
        let script = folder.appendingPathComponent("worker.py")
        let py = """
        import json, os, pathlib, sys
        folder = pathlib.Path(sys.argv[1])
        first = not (folder / "started").exists()
        (folder / "started").touch()
        if first:
            (folder / "pid").write_text(str(os.getpid()))
        print("{}", flush=True)
        for line in sys.stdin:
            print(json.dumps({"text": "recovered"}), flush=True)
        """
        try py.write(to: script, atomically: true, encoding: .utf8)
        let manifest = folder.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": script.path, "model": folder.path]).write(to: manifest)

        let worker = try await LocalSpeechWorker.load(manifest)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let pid = pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        defer { kill(pid, SIGKILL) }
        kill(pid, SIGSTOP)

        // 5 s of 16 kHz float audio (~437 KB JSON) exceeds the 64 KB macOS pipe buffer.
        let fiveSecAudio = [Float](repeating: 0.1, count: 5 * 16_000)
        let clock = ContinuousClock()
        let t0 = clock.now
        await #expect(throws: (any Error).self) { try await worker.transcribe(fiveSecAudio) }
        let elapsed = clock.now - t0
        #expect(elapsed < .seconds(4))
        // Next call replaces the wedged worker and succeeds.
        #expect(try await worker.transcribe([0, 0]) == "recovered")
    }

    @Test func aBrokenPipeWorkerFailsCleanlyWithoutSigpipeAndRecovers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-worker-epipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("worker.py")
        let py = """
        import json, pathlib, sys
        folder = pathlib.Path(sys.argv[1])
        first = not (folder / "started").exists()
        (folder / "started").touch()
        print("{}", flush=True)
        if first:
            sys.stdin.close()
            sys.exit(0)
        for line in sys.stdin:
            print(json.dumps({"text": "after-epipe"}), flush=True)
        """
        try py.write(to: script, atomically: true, encoding: .utf8)
        let manifest = folder.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": script.path, "model": folder.path]).write(to: manifest)

        let worker = try await LocalSpeechWorker.load(manifest)
        // Give the first child a brief moment to close stdin and exit before the large write.
        try? await Task.sleep(for: .milliseconds(50))
        let fiveSecAudio = [Float](repeating: 0.25, count: 5 * 16_000)
        // Must either throw cleanly (if detected mid-write) or restart cleanly — never crash with SIGPIPE.
        let result = try? await worker.transcribe(fiveSecAudio)
        if result == nil {
            #expect(try await worker.transcribe([0, 0]) == "after-epipe")
        } else {
            #expect(result == "after-epipe")
        }
    }
}
