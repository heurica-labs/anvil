import Foundation

/// `/search TEXT`: finds the project's saved sessions whose title or conversation text contains TEXT (case-insensitive).
/// Reads only each file's title, time and the text of its user and assistant items. The model messages, tool steps
/// and tool output are never decoded, so a long history stays quick. Pure apart from reading the folder.
nonisolated enum SessionSearch {
    struct Hit: Equatable {
        var id: UUID
        var title: String
        var updated: Date
        /// The text around the first match, split so the match can be highlighted.
        var before: String
        var match: String
        var after: String
    }

    static let limit = 20

    /// The fields a search reads from a session file.
    private nonisolated struct Head: Decodable {
        nonisolated struct Item: Decodable {
            var kind: String
            var text: String
        }
        var id: UUID
        var title: String
        var updated: Date
        var items: [Item]?
    }

    /// Searches every `.json` session file in `folder`.
    static func search(_ query: String, in folder: URL) -> [Hit] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let data = files.filter { $0.pathExtension == "json" }.compactMap { try? Data(contentsOf: $0) }
        return hits(query, among: data)
    }

    /// The matching sessions, newest first, at most `limit`. Each session gives one hit: its title if the title
    /// matches, else its first matching message.
    static func hits(_ query: String, among files: [Data]) -> [Hit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let heads = files.compactMap { try? dec.decode(Head.self, from: $0) }.sorted { $0.updated > $1.updated }
        var out: [Hit] = []
        for h in heads {
            if out.count >= limit { break }
            var source: String?
            if h.title.range(of: q, options: .caseInsensitive) != nil {
                source = h.title
            } else {
                source = h.items?.first { ($0.kind == "user" || $0.kind == "assistant") && $0.text.range(of: q, options: .caseInsensitive) != nil }?.text
            }
            guard let text = source, let s = snippet(in: text, query: q) else { continue }
            out.append(Hit(id: h.id, title: h.title, updated: h.updated, before: s.before, match: s.match, after: s.after))
        }
        return out
    }

    /// The text around the first match of `query`, with whitespace collapsed to single spaces and an ellipsis where
    /// text was cut. Nil when there is no match.
    static func snippet(in text: String, query: String, lead: Int = 40, tail: Int = 60)
        -> (before: String, match: String, after: String)? {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let r = flat.range(of: query, options: .caseInsensitive) else { return nil }
        let leadCount = flat.distance(from: flat.startIndex, to: r.lowerBound)
        let tailCount = flat.distance(from: r.upperBound, to: flat.endIndex)
        let start = flat.index(r.lowerBound, offsetBy: -min(lead, leadCount))
        let end = flat.index(r.upperBound, offsetBy: min(tail, tailCount))
        let before = (start > flat.startIndex ? "…" : "") + String(flat[start..<r.lowerBound])
        let after = String(flat[r.upperBound..<end]) + (end < flat.endIndex ? "…" : "")
        return (before, String(flat[r]), after)
    }

    /// One line per hit: short ID, title, when, and the snippet with the match in bold (plain without color).
    /// Ends with the resume hint.
    static func lines(_ hits: [Hit], when: (Date) -> String, width: Int) -> [String] {
        var out = hits.map { h -> String in
            let id = String(h.id.uuidString.lowercased().prefix(8))
            let title = Fmt.line(h.title, 40).padding(toLength: 40, withPad: " ", startingAt: 0)
            let snippet = h.before + Ansi.bold(h.match) + h.after
            return Ansi.truncate(id + "  " + title + "  " + when(h.updated) + "  " + snippet, width: width)
        }
        out.append("Resume with /resume ID (the short ID at the start of a line).")
        return out
    }
}
