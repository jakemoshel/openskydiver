import Foundation
import Testing
@testable import SkydriftClient

struct AppLogTests {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("applog-\(UUID().uuidString)/app.log.jsonl")

    func lines() throws -> [[String: Any]] {
        try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    @Test func eachNoteIsOneDatedLineOnlyTheOwnerCanRead() throws {
        let log = AppLog(file: file)
        log.write("first \"quoted\"\nline")
        log.write("second")
        log.flush()
        let all = try lines()
        #expect(all.map { $0["text"] as? String } == ["first \"quoted\"\nline", "second"])
        #expect(abs((all[0]["at"] as? Double ?? 0) - Date().timeIntervalSince1970) < 5)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func independentWritersKeepWholeLines() throws {
        let first = AppLog(file: file)
        let second = AppLog(file: file)
        first.write("start")
        first.flush()
        second.write("another longer event")
        second.flush()
        first.write("end")
        first.flush()
        let rows = try lines()
        #expect(rows.compactMap { $0["text"] as? String } == ["start", "another longer event", "end"])
    }

    @Test func aBigLogStartsOver() throws {
        let old = AppLog(file: file)
        old.write(String(repeating: "x", count: 300))
        old.flush()
        let log = AppLog(file: file, limit: 200)
        log.write("new")
        log.flush()
        #expect(try lines().map { $0["text"] as? String } == ["new"])
    }

    @Test func longLivedSessionRotatesMultipleTimesWithinLimit() throws {
        let limit = 500
        let log = AppLog(file: file, limit: limit)
        let payload = String(repeating: "a", count: 60)
        for i in 0..<60 {
            log.write("entry-\(i)-\(payload)")
            if i % 5 == 4 {
                log.flush()
                let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
                let size = try #require(attrs[.size] as? Int)
                #expect(size <= limit)
                #expect(attrs[.posixPermissions] as? Int == 0o600)
            }
        }
        log.flush()
        let finalSize = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        #expect(finalSize > 0 && finalSize <= limit)
        let parsed = try lines()
        #expect(parsed.last?["text"] as? String == "entry-59-\(payload)")
    }

    @Test func singleLineOverLimitWritesThenRotatesOnNextWrite() throws {
        let log = AppLog(file: file, limit: 100)
        let big = String(repeating: "z", count: 150)
        log.write(big)
        log.flush()
        #expect(try lines().map { $0["text"] as? String } == [big])

        log.write("small")
        log.flush()
        #expect(try lines().map { $0["text"] as? String } == ["small"])
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        #expect(size <= 100)
    }
}
