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
