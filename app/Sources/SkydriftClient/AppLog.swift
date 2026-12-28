import Foundation

/// What the app itself noticed (microphone, connection, capture), one dated
/// JSON line each, next to the brain's session logs. `skydrift log` merges
/// both. It stays on this Mac and only its owner can read it.
public final class AppLog: @unchecked Sendable {
    public static var folder: URL { BrainProcess.logURL(named: "sessions") }
    public static let shared = AppLog(file: folder.appendingPathComponent("app.log.jsonl"))

    private struct Line: Encodable { let at: Double, text: String }

    private let queue = DispatchQueue(label: "dev.skydrift.applog", qos: .utility)
    private let encoder = JSONEncoder()
    private let file: URL
    private let limit: Int
    private var handle: FileHandle?
    private var writtenBytes = 0

    /// A file over `limit` bytes starts over.
    public init(file: URL, limit: Int = 2_000_000) {
        self.file = file
        self.limit = max(0, limit)
    }

    deinit {
        try? handle?.close()
    }

    public func write(_ text: String) {
        let line = Line(at: Date().timeIntervalSince1970, text: text)
        queue.async { [self] in
            guard var data = try? encoder.encode(line) else { return }
            data.append(UInt8(ascii: "\n"))
            guard let handle = opened(nextWriteBytes: data.count) else { return }
            if (try? handle.write(contentsOf: data)) != nil {
                writtenBytes += data.count
            }
        }
    }

    /// Waits until everything written so far is in the file.
    public func flush() { queue.sync {} }

    private func opened(nextWriteBytes: Int) -> FileHandle? {
        if let handle {
            if writtenBytes > 0 && (writtenBytes >= limit || writtenBytes + nextWriteBytes > limit) {
                return rotate(handle)
            }
            return handle
        }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        let size = (try? files.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil
        let needsReset = size.map { $0 >= limit || ($0 > 0 && $0 + nextWriteBytes > limit) } ?? true
        if needsReset {
            files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            writtenBytes = 0
        } else {
            writtenBytes = size ?? 0
        }
        return openForAppend()
    }

    private func openForAppend() -> FileHandle? {
        // A second app process may append between our writes.
        let fd = Darwin.open(file.path, O_WRONLY | O_APPEND)
        guard fd >= 0 else { return nil }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return handle
    }

    private func rotate(_ existing: FileHandle) -> FileHandle? {
        if (try? existing.truncate(atOffset: 0)) != nil,
           (try? existing.seek(toOffset: 0)) != nil {
            writtenBytes = 0
            return existing
        }
        try? existing.close()
        handle = nil
        writtenBytes = 0
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        return openForAppend()
    }
}
