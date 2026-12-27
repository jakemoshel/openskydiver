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

    @Test func syncParakeetWorkerRefreshesStaleWorkerInModelsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-worker-\(UUID().uuidString)")
        let models = root.appendingPathComponent("models")
        let speech = models.appendingPathComponent("parakeet-mlx")
        try FileManager.default.createDirectory(at: speech, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installed = speech.appendingPathComponent("parakeet_worker.py")
        try "# stale worker\n".write(to: installed, atomically: true, encoding: .utf8)
        let manifest = models.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": installed.path, "model": speech.path]).write(to: manifest)

        let bundled = root.appendingPathComponent("bundled_parakeet_worker.py")
        let fresh = "# fresh worker with mx.set_cache_limit(128 * 1024 * 1024)\n"
        try fresh.write(to: bundled, atomically: true, encoding: .utf8)

        let override = FluidVoice.syncParakeetWorker(manifest: manifest, in: models, source: bundled)
        #expect(override == nil)
        #expect(try String(contentsOf: installed, encoding: .utf8) == fresh)
    }

    @Test func syncParakeetWorkerFallsBackToBundledSourceWhenWorkerFolderIsReadOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-worker-ro-\(UUID().uuidString)")
        let models = root.appendingPathComponent("models")
        let speech = models.appendingPathComponent("parakeet-mlx")
        try FileManager.default.createDirectory(at: speech, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: speech.path)
            try? FileManager.default.removeItem(at: root)
        }

        let installed = speech.appendingPathComponent("parakeet_worker.py")
        let stalePy = """
        import json, sys
        print("{}", flush=True)
        for _ in sys.stdin:
            print(json.dumps({"text": "stale"}), flush=True)
        """
        try stalePy.write(to: installed, atomically: true, encoding: .utf8)
        let manifest = models.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": installed.path, "model": speech.path]).write(to: manifest)

        let bundled = root.appendingPathComponent("bundled_parakeet_worker.py")
        let freshPy = """
        import json, sys
        print("{}", flush=True)
        for _ in sys.stdin:
            print(json.dumps({"text": "fresh"}), flush=True)
        """
        try freshPy.write(to: bundled, atomically: true, encoding: .utf8)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: speech.path)
        let override = FluidVoice.syncParakeetWorker(manifest: manifest, in: models, source: bundled)
        #expect(override == bundled)

        let worker = try await LocalSpeechWorker.load(manifest, workerOverride: override)
        #expect(try await worker.transcribe([0, 0]) == "fresh")
    }

    @Test func syncParakeetWorkerLeavesCustomWorkerOutsideModelsFolderUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-worker-custom-\(UUID().uuidString)")
        let models = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let custom = root.appendingPathComponent("parakeet_worker.py")
        try "# custom\n".write(to: custom, atomically: true, encoding: .utf8)
        let manifest = models.appendingPathComponent("parakeet-mlx.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": custom.path, "model": root.path]).write(to: manifest)

        let bundled = root.appendingPathComponent("bundled_parakeet_worker.py")
        try "# bundled\n".write(to: bundled, atomically: true, encoding: .utf8)

        #expect(FluidVoice.syncParakeetWorker(manifest: manifest, in: models, source: bundled) == nil)
        #expect(try String(contentsOf: custom, encoding: .utf8) == "# custom\n")
    }
}
