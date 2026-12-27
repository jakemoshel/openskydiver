import CryptoKit
import Foundation
import SkydriftCore

/// Replaces an app installed from the disk image with the one in a newer release.
public enum Updater {
    public enum Failure: LocalizedError, Equatable {
        case noDownload, badResponse, checksumMismatch, wrongApp, notWritable(String), tool(String)

        public var errorDescription: String? {
            switch self {
            case .noDownload: "This release has no disk image with a checksum."
            case .badResponse: "The download failed. Check your connection and try again."
            case .checksumMismatch: "The download doesn’t match its SHA-256 checksum, so it wasn’t installed."
            case .wrongApp: "The disk image doesn’t hold the expected version of OpenSkyDiver, so it wasn’t installed."
            case .notWritable(let folder): "You don’t have permission to replace the app in \(folder)."
            case .tool(let message): message
            }
        }
    }

    /// A downloaded and verified app, waiting in a scratch folder on the same disk as the old one.
    public struct Staged: Sendable {
        public let app: URL
        let folder: URL

        public func discard() { try? FileManager.default.removeItem(at: folder) }
    }

    public typealias Download = @Sendable (URL) async throws -> URL

    /// Only the disk image's app carries its own Python. A source build belongs to its checkout.
    public static func canReplace(_ app: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/Resources/python/bin/python3").path)
    }

    public static var previousVersion: URL {
        // Without ".app", Launch Services does not offer the old copy as a second OpenSkyDiver.
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Skydrift/previous-version/OpenSkyDiver.previous")
    }

    private static let upstream = "https://github.com/jakemoshel/openskydiver.git"

    public static func availableSourceCommit() async throws -> String? {
        guard let installed = Bundle.main.object(forInfoDictionaryKey: "SourceCommit") as? String else {
            throw Failure.tool("Rebuild from your OpenSkyDiver checkout with make app.")
        }
        let output = Pipe()
        try run("/usr/bin/git", ["ls-remote", "--exit-code", upstream, "refs/heads/main"], output: output)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard let commit = String(decoding: data, as: UTF8.self).split(separator: "\t").first,
              commit.count == 40, commit.allSatisfy(\.isHexDigit) else { throw Failure.badResponse }
        return commit == installed ? nil : String(commit)
    }

    public static func prepareSource(_ commit: String, replacing app: URL) async throws -> Staged {
        guard let root = BrainProcess.readInstall()?.root else {
            throw Failure.tool("Rebuild from your OpenSkyDiver checkout with make app.")
        }
        let files = FileManager.default
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        let staged = folder.appendingPathComponent("OpenSkyDiver.app")
        do {
            try run("/bin/sh", ["-ec", #"""
                export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH" GIT_TERMINAL_PROMPT=0
                cd "$1"
                changes=$(git status --porcelain)
                if [ "$(git branch --show-current)" != main ] || [ -n "$changes" ]; then
                    echo "Switch to main and save your local changes before updating." >&2
                    exit 1
                fi
                git fetch --no-tags "$4" refs/heads/main
                target=$(git rev-parse FETCH_HEAD)
                [ "$target" = "$2" ] || { echo "A newer update is available. Check again." >&2; exit 1; }
                git merge-base --is-ancestor HEAD "$target" || { echo "Local main has diverged. Update it manually." >&2; exit 1; }
                git merge --ff-only "$target"
                SKYDRIFT_BUILD_OUT="$3" make app
                codesign --verify --deep --strict "$3/OpenSkyDiver.app"
                """#, "update", root, commit, folder.path, upstream])
            return Staged(app: staged, folder: folder)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    public static func prepare(_ release: UpdateCheck.Release, replacing app: URL, identifier: String,
                               download: Download = Updater.fetch) async throws -> Staged {
        guard let source = release.download else { throw Failure.noDownload }
        let files = FileManager.default
        let parent = app.deletingLastPathComponent().path
        // The whole bundle is swapped, so only its folder has to be writable.
        guard files.isWritableFile(atPath: parent) else { throw Failure.notWritable(parent) }
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        do {
            let image = folder.appendingPathComponent(UpdateCheck.imageName)
            try files.moveItem(at: try await download(source.image), to: image)
            let list = try await download(source.checksum)
            defer { try? files.removeItem(at: list) }
            guard let expected = UpdateCheck.checksum(for: UpdateCheck.imageName,
                                                      in: try String(contentsOf: list, encoding: .utf8)),
                  try sha256(of: image) == expected else { throw Failure.checksumMismatch }

            let volume = folder.appendingPathComponent("volume")
            let staged = folder.appendingPathComponent(app.lastPathComponent)
            try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", volume.path, image.path])
            defer { _ = try? run("/usr/bin/hdiutil", ["detach", "-force", volume.path]) }
            try run("/usr/bin/ditto", [volume.appendingPathComponent("OpenSkyDiver.app").path, staged.path])
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
            let info = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist"))
            guard info?["CFBundleIdentifier"] as? String == identifier,
                  info?["CFBundleShortVersionString"] as? String == release.version,
                  canReplace(staged) else { throw Failure.wrongApp }
            return Staged(app: staged, folder: folder)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// Puts the staged app where the old one is, and keeps the old one at `backup`.
    public static func replace(_ app: URL, with staged: Staged, backup: URL = Updater.previousVersion) throws {
        let files = FileManager.default
        // Beside the app, so one rename swaps the two and the installed path is never empty.
        let next = app.deletingLastPathComponent().appendingPathComponent(".OpenSkyDiver-update-\(UUID().uuidString)")
        try files.moveItem(at: staged.app, to: next)
        guard renamex_np(next.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            let reason = String(cString: strerror(errno))
            try? files.removeItem(at: next)
            throw Failure.tool("Couldn’t replace the app: \(reason).")
        }
        do {
            try files.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            if files.fileExists(atPath: backup.path) { try files.removeItem(at: backup) }
            // macOS moves a folder to another parent only if the folder itself is writable.
            if let mode = try files.attributesOfItem(atPath: next.path)[.posixPermissions] as? Int {
                try? files.setAttributes([.posixPermissions: mode | 0o200], ofItemAtPath: next.path)
            }
            try files.moveItem(at: next, to: backup)
        } catch {
            AppLog.shared.write("update installed; the previous app stayed at \(next.path): \(error.localizedDescription)")
        }
        staged.discard()
    }

    /// Opens `app` once this process has gone.
    public static func relaunch(_ app: URL) throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
                           "relaunch", String(ProcessInfo.processInfo.processIdentifier), app.path]
        try shell.run()
    }

    public static func fetch(_ url: URL) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw Failure.badResponse
        }
        return file
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func run(_ tool: String, _ arguments: [String], output: Pipe? = nil) throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let said = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let name = URL(fileURLWithPath: tool).lastPathComponent
            throw Failure.tool("\(name) failed: \(String(decoding: said.suffix(300), as: UTF8.self))")
        }
    }
}
