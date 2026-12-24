import Foundation

/// What the update check needs from GitHub's "latest release" response.
///
/// Whoever can edit the release controls this text, and every installed copy reads it at launch,
/// so each part has a size limit and is read in one forward pass, off the main thread (security
/// finding, 2026-12: two patterns rescanned the text from every line and bracket).
nonisolated struct ReleaseInfo: Sendable {
    let version: String
    let notes: String
    let downloadURL: URL?

    /// GitHub allows 125,000 characters of notes; this holds that many even when all are escaped.
    static let maxResponseBytes = 1 << 20
    /// Longest notes shown in the update sheet, in Unicode scalars.
    static let maxNotesLength = 20_000
    static let maxVersionLength = 64

    init?(response data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, tag.utf8.count <= Self.maxVersionLength else { return nil }
        version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        notes = Self.plainNotes(json["body"] as? String ?? "")
        downloadURL = (json["assets"] as? [[String: Any]])?.lazy
            .filter { ($0["name"] as? String)?.hasSuffix(".dmg") == true }
            .compactMap { ($0["browser_download_url"] as? String).flatMap(URL.init(string:)) }
            .first
    }

    /// Release notes as plain text for the update sheet: headings, bullets, links and emphasis
    /// lose their markup.
    static func plainNotes(_ markdown: String) -> String {
        var body = markdown
        if let end = body.unicodeScalars.index(body.startIndex, offsetBy: maxNotesLength, limitedBy: body.endIndex), end < body.endIndex {
            body = String(body.unicodeScalars[..<end]) + "\u{2026}"
        }
        var lines: [String] = []
        for line in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let indented = line.drop(while: \.isWhitespace)
            if indented.isEmpty {
                if let last = lines.last, !last.isEmpty { lines.append("") }   // one blank line at most
            } else if let marker = indented.first, marker == "-" || marker == "*", indented.dropFirst().first?.isWhitespace == true {
                if lines.last?.isEmpty == true { lines.removeLast() }          // lists follow their heading directly
                lines.append("- " + plainInline(indented.dropFirst().drop(while: \.isWhitespace)))
            } else if line.first == "#" {
                let hashes = line.prefix(6).prefix(while: { $0 == "#" }).count
                lines.append(plainInline(line.dropFirst(hashes).drop(while: \.isWhitespace)))
            } else {
                lines.append(plainInline(line))
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Neither pattern reads past the next character that could start another match, so one
    /// line costs time in proportion to its length.
    private static func plainInline(_ line: Substring) -> String {
        String(line)
            .replacingOccurrences(of: #"\[([^\[\]]+)\]\([^)\[]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\*{1,3}([^*]+)\*{1,3}"#, with: "$1", options: .regularExpression)
    }
}
