import Foundation
import Testing
@testable import SkydriftCore

@Test func updateCheckIncludesPublishedPreviewsAndOrdersVersionsNumerically() throws {
    let feed = Data("""
    [
      {"tag_name":"v0.9.0","draft":false,"prerelease":true},
      {"tag_name":"v0.10.0","draft":false,"prerelease":true},
      {"tag_name":"v2.0.0","draft":true,"prerelease":false},
      {"tag_name":"continuous","draft":false,"prerelease":false}
    ]
    """.utf8)
    let update = try UpdateCheck.available(for: "0.2.1", from: feed)
    #expect(update?.tag_name == "v0.10.0")
    #expect(update?.page.absoluteString == "https://github.com/jakemoshel/openskydiver/releases/tag/v0.10.0")
    #expect(try UpdateCheck.available(for: "0.10.0", from: feed) == nil)
}

@Test func aReleaseIsInstallableOnlyWithItsImageAndChecksumOverHTTPS() throws {
    func release(_ assets: String) throws -> UpdateCheck.Release {
        let feed = Data(#"[{"tag_name":"v0.3.0","draft":false,"assets":[\#(assets)]}]"#.utf8)
        return try #require(try UpdateCheck.available(for: "0.2.1", from: feed))
    }
    let image = #"{"name":"OpenSkyDiver.dmg","browser_download_url":"https://example.com/a.dmg"}"#
    let checksum = #"{"name":"OpenSkyDiver.dmg.sha256","browser_download_url":"https://example.com/a.sha256"}"#
    let plain = #"{"name":"OpenSkyDiver.dmg.sha256","browser_download_url":"http://example.com/a.sha256"}"#

    let complete = try release("\(image),\(checksum)")
    #expect(complete.version == "0.3.0")
    #expect(complete.download?.image.absoluteString == "https://example.com/a.dmg")
    #expect(complete.download?.checksum.absoluteString == "https://example.com/a.sha256")
    #expect(try release(image).download == nil)
    #expect(try release(checksum).download == nil)
    #expect(try release("\(image),\(plain)").download == nil)
}

@Test func theChecksumIsReadForTheNamedFileOnly() {
    let digest = String(repeating: "AB", count: 32)
    let name = "OpenSkyDiver.dmg"
    #expect(UpdateCheck.checksum(for: name, in: "\(digest)  \(name)\n") == digest.lowercased())
    #expect(UpdateCheck.checksum(for: name, in: "\(digest) *\(name)\r\n") == digest.lowercased())
    #expect(UpdateCheck.checksum(for: name, in: "\(digest)  Other.dmg\n") == nil)
    #expect(UpdateCheck.checksum(for: name, in: "abc123  \(name)\n") == nil)
    #expect(UpdateCheck.checksum(for: name, in: "<html>Not Found</html>") == nil)
}

@Test func dailyCheckUsesLocalFivePMEvenAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let before = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 16, minute: 59)))
    let today = try #require(UpdateCheck.nextDailyCheck(after: before, calendar: calendar))
    #expect(today == before.addingTimeInterval(60))
    let tomorrow = UpdateCheck.nextDailyCheck(after: today, calendar: calendar)
    #expect(tomorrow == calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 17)))
}
