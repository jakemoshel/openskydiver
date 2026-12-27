import Foundation

public enum UpdateCheck {
    public static func nextDailyCheck(after now: Date, calendar: Calendar = .current) -> Date? {
        calendar.nextDate(after: now, matching: DateComponents(hour: 17, minute: 0, second: 0),
                          matchingPolicy: .nextTime)
    }

    public static let releasesPage = URL(string: "https://github.com/jakemoshel/openskydiver/releases")!
    private static let feed = URL(string: "https://api.github.com/repos/jakemoshel/openskydiver/releases?per_page=100")!

    /// The disk image a release carries, next to `<name>.sha256`.
    public static let imageName = "OpenSkyDiver.dmg"

    public struct Asset: Decodable, Sendable {
        public let name: String
        public let browser_download_url: URL
    }

    public struct Release: Decodable, Sendable {
        public let tag_name: String
        public let draft: Bool
        public let assets: [Asset]?

        public var page: URL { UpdateCheck.releasesPage.appendingPathComponent("tag").appendingPathComponent(tag_name) }
        public var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }

        /// The disk image and its checksum; nil unless both are there over HTTPS.
        public var download: (image: URL, checksum: URL)? {
            func url(_ name: String) -> URL? {
                assets?.first { $0.name == name && $0.browser_download_url.scheme == "https" }?.browser_download_url
            }
            guard let image = url(UpdateCheck.imageName), let checksum = url(UpdateCheck.imageName + ".sha256") else { return nil }
            return (image, checksum)
        }
    }

    /// The digest for `name` in `shasum -a 256` output.
    public static func checksum(for name: String, in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.count == 2, words[1] == name || words[1] == "*" + name,
                  words[0].count == 64, words[0].allSatisfy(\.isHexDigit) else { continue }
            return words[0].lowercased()
        }
        return nil
    }

    public static func available(for current: String) async throws -> Release? {
        var request = URLRequest(url: feed, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try available(for: current, from: data)
    }

    static func available(for current: String, from data: Data) throws -> Release? {
        guard let installed = version(current) else { throw URLError(.cannotParseResponse) }
        return try JSONDecoder().decode([Release].self, from: data)
            .compactMap { release -> (Release, [Int])? in
                guard !release.draft, let candidate = version(release.tag_name),
                      installed.lexicographicallyPrecedes(candidate) else { return nil }
                return (release, candidate)
            }
            .max { $0.1.lexicographicallyPrecedes($1.1) }?.0
    }

    private static func version(_ tag: String) -> [Int]? {
        let parts = (tag.hasPrefix("v") ? tag.dropFirst() : tag[...]).split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }
}
