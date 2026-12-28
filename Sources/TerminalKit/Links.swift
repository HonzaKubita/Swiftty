import AppKit

/// Finds the web addresses in a program's output: the ones written out in full
/// ("http://…", "https://…"), which is what a click can open as it is, and the ones a
/// program put behind other text.
@MainActor
public enum LinkFinder {
    public struct Link {
        /// Where the address is in the text (UTF-16).
        public var range: NSRange
        public var url: URL
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The address a program put behind some text (OSC 8), when it is one a click may open.
    /// The program chooses it and the text says nothing of it, so it is held to web
    /// addresses: a file, or another app's own kind of link, is not opened.
    public nonisolated static func url(behind address: String) -> URL? {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// Whether an address written as a link's text is the one behind it.
    static func shows(_ written: URL, _ target: URL) -> Bool {
        func plain(_ url: URL) -> URLComponents? {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
            parts.scheme = url.scheme?.lowercased()
            parts.percentEncodedHost = url.host(percentEncoded: true)?.lowercased()
            if parts.path == "/" { parts.path = "" }
            return parts
        }
        guard let written = plain(written) else { return false }
        return written == plain(target)
    }

    /// Whether some linked text says it goes somewhere else than it does: a web address
    /// that is written there, wholly or in part, isn't the one behind it. A plain click
    /// doesn't open such a link.
    /// - Parameters:
    ///   - range: where in the text the link is (UTF-16).
    ///   - written: the addresses in the text (see `links`).
    public static func misleads(_ target: URL, at range: NSRange, written: [Link]) -> Bool {
        written.contains { NSIntersectionRange($0.range, range).length > 0 && !shows($0.url, target) }
    }

    /// What resting the pointer on a link says: where it goes, and how to open it when a
    /// click alone doesn't.
    public static func tip(for url: URL, needsCommand: Bool) -> String {
        url.absoluteString + (needsCommand ? "\n⌘-click to open" : "")
    }

    public static func links(in text: String) -> [Link] {
        // (Nothing to look for in most lines, and the detector is not cheap.)
        guard text.contains("://"), let detector else { return [] }
        let whole = text as NSString
        return detector.matches(in: text, range: NSRange(location: 0, length: whole.length)).compactMap { match in
            guard let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  whole.substring(with: match.range).contains("://") else { return nil }
            return Link(range: match.range, url: url)
        }
    }
}
