import Foundation

/// `/rewind` in the terminal session: which requests of a session can be rewound to, and what rewinding to one does.
/// It follows the Mac app's `rewind(to:)` (SessionController): files first, then the conversation cut before the
/// request. Pure apart from the file writes that `Checkpoints.restore` makes, so the rules can be tested over temp files.
nonisolated enum SessionRewind {
    /// One user request of the session. `number` 1 is the newest.
    struct Request: Equatable {
        var number: Int
        var itemIndex: Int
        var text: String
        var date: Date
        /// Distinct files this request's own (unrestored) checkpoints changed.
        var files: Int
    }

    /// What `/rewind N` is about to do, shown in the confirmation before anything changes.
    struct Plan: Equatable {
        var itemIndex: Int
        /// Requests undone: the chosen one and every newer one.
        var requests: Int
        /// Every file that rewinding restores, sorted.
        var files: [String]
    }

    struct Outcome: Equatable {
        var restored: [String]
        /// False when the conversation could not be cut safely: only the files were restored.
        var conversationCut: Bool
    }

    /// Why a rewind is refused right now, or nil when it may go ahead.
    static func blockedReason(running: Bool) -> String? {
        running ? "Wait for the current request to finish (or Esc to stop) before /rewind." : nil
    }

    /// The session's user requests, newest first. A request's files are the unrestored checkpoints created after
    /// its own date and before the next request's date.
    static func requests(in s: Session) -> [Request] {
        let users = s.items.indices.filter { s.items[$0].kind == .user }
        var out: [Request] = []
        for (k, idx) in users.enumerated().reversed() {
            let date = s.items[idx].date
            let next = k + 1 < users.count ? s.items[users[k + 1]].date : nil
            var paths = Set<String>()
            for cp in s.checkpoints where !cp.restored && cp.created >= date && (next.map { cp.created < $0 } ?? true) {
                for f in cp.files { paths.insert(f.path) }
            }
            out.append(Request(number: users.count - k, itemIndex: idx, text: s.items[idx].text, date: date, files: paths.count))
        }
        return out
    }

    /// The rewind to request `number`: every unrestored checkpoint from that request on, as the app does it.
    static func plan(in s: Session, number: Int) -> Plan? {
        guard let r = requests(in: s).first(where: { $0.number == number }) else { return nil }
        var paths = Set<String>()
        if let first = s.checkpoints.firstIndex(where: { $0.created >= r.date && !$0.restored }) {
            for cp in s.checkpoints[first...] where !cp.restored {
                for f in cp.files { paths.insert(f.path) }
            }
        }
        return Plan(itemIndex: r.itemIndex, requests: number, files: paths.sorted())
    }

    /// True when the conversation can be cut back to just before the request at `itemIndex`: the request knows its
    /// place in the model history, that place exists, and no compaction happened after the request.
    static func canCut(_ s: Session, itemIndex: Int) -> Bool {
        guard s.items.indices.contains(itemIndex) else { return false }
        let item = s.items[itemIndex]
        guard let h = item.historyIndex, h <= s.messages.count else { return false }
        if let c = s.compactedAt, c > item.date { return false }
        return true
    }

    /// Restores the files of the plan, then cuts the conversation and the transcript back before the request when
    /// that is safe. When it is not, only the files change and the conversation is left as it was.
    static func apply(_ s: inout Session, plan p: Plan) throws -> Outcome {
        let date = s.items[p.itemIndex].date
        let cut = canCut(s, itemIndex: p.itemIndex)
        var restored: [String] = []
        if let first = s.checkpoints.first(where: { $0.created >= date && !$0.restored }) {
            restored = try Checkpoints.rewind(&s.checkpoints, to: first.id)
        }
        if cut, let h = s.items[p.itemIndex].historyIndex {
            s.messages = Array(s.messages.prefix(h))
            s.items = Array(s.items.prefix(p.itemIndex))
            if !s.items.contains(where: { $0.kind == .plan }) {
                s.plan = nil
                s.todos = []
            }
        }
        return Outcome(restored: restored, conversationCut: cut)
    }

    /// "2 requests", "1 file": a count with its noun.
    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }

    /// The question asked before a rewind changes anything.
    static func question(_ p: Plan) -> String {
        "Rewind \(count(p.requests, "request")) and restore \(count(p.files.count, "file"))? [y/N]"
    }

    /// The `/rewind` list: `1  fix the login bug   (2m ago, 3 files changed)`, newest first.
    static func listLines(_ requests: [Request], when: (Date) -> String) -> [String] {
        let width = String(requests.count).count
        var lines = requests.map { r -> String in
            let number = String(r.number).padding(toLength: width, withPad: " ", startingAt: 0)
            let files = r.files == 0 ? "no files changed" : count(r.files, "file") + " changed"
            return number + "  " + Fmt.line(r.text, 60) + "   (" + when(r.date) + ", " + files + ")"
        }
        lines.append("Rewind with /rewind N")
        return lines
    }
}
