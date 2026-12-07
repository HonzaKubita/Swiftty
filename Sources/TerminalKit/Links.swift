import AppKit

/// Finds the web addresses in a program's output: the ones written out in full
/// ("http://…", "https://…"), which is what a click can open as it is.
@MainActor
public enum LinkFinder {
    public struct Link {
        /// Where the address is in the text (UTF-16).
        public var range: NSRange
        public var url: URL
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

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
