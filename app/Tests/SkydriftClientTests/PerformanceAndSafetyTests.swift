import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct PerformanceAndSafetyTests {
    @Test func appCatalogCachesThreeHundredAppsAndInvalidatesOnMtimeChange() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-test-\(UUID().uuidString)")
        let util = root.appendingPathComponent("Utilities")
        let laterFolder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-later-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: util, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: laterFolder)
            AppCatalog.invalidateCache()
        }

        for i in 0..<280 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("App\(i).app"), withIntermediateDirectories: true)
        }
        for i in 0..<20 {
            try FileManager.default.createDirectory(at: util.appendingPathComponent("Util\(i).app"), withIntermediateDirectories: true)
        }

        let folders = [root, laterFolder]
        let first = AppCatalog.installed(in: folders)
        #expect(first.count == 300)

        // Second call hits cache and returns identical results.
        let cached = AppCatalog.installed(in: folders)
        #expect(cached == first)

        // Adding an app in top-level folder invalidates immediately via mtime.
        let addedTop = root.appendingPathComponent("BrandNew.app")
        try FileManager.default.createDirectory(at: addedTop, withIntermediateDirectories: true)
        let afterTopAdd = AppCatalog.installed(in: folders)
        #expect(afterTopAdd.count == 301)
        #expect(afterTopAdd.contains(where: { $0.name == "BrandNew" }))

        // Adding an app in Utilities subdir invalidates immediately via subdir mtime.
        let addedSub = util.appendingPathComponent("NewUtil.app")
        try FileManager.default.createDirectory(at: addedSub, withIntermediateDirectories: true)
        let afterSubAdd = AppCatalog.installed(in: folders)
        #expect(afterSubAdd.count == 302)
        #expect(afterSubAdd.contains(where: { $0.name == "NewUtil" }))

        // Removing an app invalidates immediately.
        try FileManager.default.removeItem(at: addedTop)
        let afterRemove = AppCatalog.installed(in: folders)
        #expect(afterRemove.count == 301)
        #expect(!afterRemove.contains(where: { $0.name == "BrandNew" }))

        // Creating a previously non-existent watched folder invalidates immediately.
        try FileManager.default.createDirectory(at: laterFolder.appendingPathComponent("LateApp.app"), withIntermediateDirectories: true)
        let afterNewFolder = AppCatalog.installed(in: folders)
        #expect(afterNewFolder.count == 302)
        #expect(afterNewFolder.contains(where: { $0.name == "LateApp" }))
    }

    @Test func axNodeSummaryNeverFetchesValueForSecureTextFields() {
        // 1. NSSecureTextField (role AXTextField, subrole AXSecureTextField)
        var fetched = false
        let secureSubrole = AXNode.buildSummary(from: [
            kAXRoleAttribute: "AXTextField" as CFString,
            kAXSubroleAttribute: "AXSecureTextField" as CFString,
            kAXTitleAttribute: "Password" as CFString,
            kAXIdentifierAttribute: "pwd" as CFString,
        ], fetchValue: {
            fetched = true
            return "super-secret"
        })
        #expect(!fetched)
        #expect(secureSubrole["role"] == "AXTextField")
        #expect(secureSubrole["title"] == "Password")
        #expect(secureSubrole["id"] == "pwd")
        #expect(secureSubrole["value"] == nil)

        // 2. Role AXSecureTextField directly
        fetched = false
        let secureRole = AXNode.buildSummary(from: [
            kAXRoleAttribute: "AXSecureTextField" as CFString,
        ], fetchValue: {
            fetched = true
            return "secret"
        })
        #expect(!fetched)
        #expect(secureRole["value"] == nil)

        // 3. Timed-out / nil attrs short-circuits without fetching value
        fetched = false
        let timedOut = AXNode.buildSummary(from: nil, fetchValue: {
            fetched = true
            return "should-not-read"
        })
        #expect(!fetched)
        #expect(timedOut == ["role": ""])

        // 4. Regular text field fetches value and truncates to 200 chars
        fetched = false
        let longVal = String(repeating: "a", count: 250)
        let normal = AXNode.buildSummary(from: [
            kAXRoleAttribute: "AXTextField" as CFString,
            kAXDescriptionAttribute: "Search" as CFString,
        ], fetchValue: {
            fetched = true
            return longVal
        })
        #expect(fetched)
        #expect(normal["label"] == "Search")
        #expect(normal["value"]?.count == 200)
    }

    @Test func cgEventPosterCachesWindowIDAcrossDragBatchAndRefreshesBetweenBatches() {
        let poster = CGEventPoster()
        let pid: pid_t = 4242
        var providerCalls = 0
        poster.windowListProvider = {
            providerCalls += 1
            return [
                [
                    kCGWindowOwnerPID as String: pid,
                    kCGWindowLayer as String: 0,
                    kCGWindowNumber as String: CGWindowID(101),
                    kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(200), "Height": CGFloat(200)],
                ],
                [
                    kCGWindowOwnerPID as String: pid,
                    kCGWindowLayer as String: 0,
                    kCGWindowNumber as String: CGWindowID(102),
                    kCGWindowBounds as String: ["X": CGFloat(300), "Y": CGFloat(0), "Width": CGFloat(200), "Height": CGFloat(200)],
                ],
            ]
        }

        // Simulate a 12-event drag batch across two windows of the same app.
        poster.withWindowCache {
            for step in 0..<6 {
                #expect(poster.cachedWindowID(pid: pid, at: CGPoint(x: 10 + step * 20, y: 50)) == 101)
            }
            for step in 0..<5 {
                #expect(poster.cachedWindowID(pid: pid, at: CGPoint(x: 310 + step * 20, y: 50)) == 102)
            }
            // Outside all windows falls back to frontmost window (101).
            #expect(poster.cachedWindowID(pid: pid, at: CGPoint(x: 999, y: 999)) == 101)
        }
        #expect(providerCalls == 1)

        // A subsequent batch refreshes the window list.
        poster.withWindowCache {
            #expect(poster.cachedWindowID(pid: pid, at: CGPoint(x: 350, y: 50)) == 102)
        }
        #expect(providerCalls == 2)
    }

    @Test func windowCacheIsThreadSafeUnderConcurrentCancellation() {
        let poster = CGEventPoster()
        let pid: pid_t = 77_777
        poster.windowListProvider = {
            [
                [
                    kCGWindowOwnerPID as String: pid,
                    kCGWindowLayer as String: 0,
                    kCGWindowNumber as String: CGWindowID(501),
                    kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(500), "Height": CGFloat(500)],
                ],
            ]
        }

        let group = DispatchGroup()
        for _ in 0..<4 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for _ in 0..<500 {
                    poster.withWindowCache {
                        _ = poster.cachedWindowID(pid: pid, at: CGPoint(x: 100, y: 100))
                    }
                }
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for _ in 0..<500 {
                    let wid = poster.cachedWindowID(pid: pid, at: CGPoint(x: 100, y: 100))
                    #expect(wid == 501)
                }
                group.leave()
            }
        }
        group.wait()
    }

    @Test func hungFixtureAppShortCircuitsAXQueries() throws {
        let candidates = [".build/debug/FixtureApp", ".build/release/FixtureApp"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        try proc.run()
        let pid = proc.processIdentifier
        defer {
            kill(pid, SIGCONT)
            proc.terminate()
            proc.waitUntilExit()
        }
        usleep(500_000)
        kill(pid, SIGSTOP)
        usleep(50_000)

        let app = AXNode.application(pid: pid)

        let t1 = CFAbsoluteTimeGetCurrent()
        let summary = app.summary
        let summaryMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        #expect(summary == ["role": ""])
        #expect(summaryMs < 700, "AXNode.summary should short-circuit after 1 timeout, took \(summaryMs) ms")

        let t2 = CFAbsoluteTimeGetCurrent()
        let windows = app.allWindows
        let windowsMs = (CFAbsoluteTimeGetCurrent() - t2) * 1000
        #expect(windows.isEmpty)
        #expect(windowsMs < 700, "AXNode.allWindows should short-circuit after 1 timeout, took \(windowsMs) ms")

        let t3 = CFAbsoluteTimeGetCurrent()
        let hit = app.elementOrDeepest(at: CGPoint(x: 200, y: 200))
        let hitMs = (CFAbsoluteTimeGetCurrent() - t3) * 1000
        #expect(hit == nil)
        #expect(hitMs < 700, "AXNode.elementOrDeepest should short-circuit after 1 timeout, took \(hitMs) ms")

        let poster = RecordingPoster()
        let ex = Executor(mode: .background, poster: poster)
        ex.bind(to: pid)
        // Point targeting takes precedence over bind(). Keep the synthetic
        // display away from real windows so AX cannot act on another app.
        let display = DisplayGeometry(id: 1, x: -100_000, y: -100_000, widthPt: 1000, heightPt: 1000, scale: 1)
        let mapping = Mapping(shotW: 1000, shotH: 1000, display: display)
        let point = mapping.toGlobal(200, 200)
        try #require(ex.targetPID(at: CGPoint(x: point.x, y: point.y)) == pid)
        let t4 = CFAbsoluteTimeGetCurrent()
        let outcome = ex.execute(.click(x: 200, y: 200, button: .left, count: 1), mapping: mapping)
        let bgMs = (CFAbsoluteTimeGetCurrent() - t4) * 1000
        #expect(outcome.ok)
        #expect(outcome.via == "pid-events")
        #expect(bgMs < 700, "Executor.background(.click) should short-circuit after 1 timeout, took \(bgMs) ms")
    }
}
