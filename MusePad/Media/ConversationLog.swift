import Foundation

struct ConversationLog {
    struct Line: Equatable {
        enum Role { case owner, muse }
        let id: String
        let role: Role
        var text: String {
            didSet { normalized = role == .muse ? SpokenText.key(text) : "" }
        }
        let partial: Bool
        let order: UInt64
        fileprivate let written: Bool
        fileprivate var normalized: String

        init(id: String, role: Role, text: String, partial: Bool = false, order: UInt64) {
            self.id = id
            self.role = role
            self.text = text
            self.partial = partial
            self.order = order
            written = id.hasPrefix("w/")
            normalized = role == .muse ? SpokenText.key(text) : ""
        }
    }

    // Build this once per group of spoken captions, not for each written
    // row. Short texts need exact equality only. Allocate adjacent pairs
    // lazily for longer comparisons, including across speech fragments.
    private struct ReplyIndex {
        private struct Pair: Hashable {
            let left: Character
            let right: Character
        }
        private let keys: Set<String>
        private let joined: String
        private var adjacent: Set<Pair>?

        init(_ normalized: [String] = []) {
            keys = Set(normalized)
            joined = normalized.joined()
        }

        private static func pairs(_ text: String) -> Set<Pair> {
            var result = Set<Pair>()
            guard var previous = text.first else { return result }
            for next in text.dropFirst() {
                result.insert(Pair(left: previous, right: next))
                previous = next
            }
            return result
        }

        mutating func matches(_ normalized: String) -> Bool {
            guard !normalized.isEmpty, !joined.isEmpty else { return false }
            if keys.contains(normalized) || joined == normalized { return true }
            guard normalized.count >= 5 else { return false }
            // A contiguous substring already shares all its adjacent pairs.
            if adjacent == nil { adjacent = Self.pairs(joined) }
            guard let adjacent else { return false }
            let expected = Self.pairs(normalized)
            var common = 0
            for pair in expected where adjacent.contains(pair) { common += 1 }
            return common * 10 >= expected.count * 7
        }
    }
    // Only newly relevant captions and corrections affect the idle timer.
    // Displaying a message after the overlap delay is not a new reply.
    struct ReplyEdit {
        let id: String
        let text: String?
        let correction: Bool
    }
    private struct Waiting {
        let id: String
        var row: Line
        let firstCheck: Double
        var duplicate: Bool
    }
    private var entries = [Line]()
    private var partialDisplay: [Line]?
    private var spokenFinals = ReplyIndex()
    var lines: [Line] { partialDisplay ?? entries }

    // A partial spoken overlap is reversible. Filter once when the display
    // changes; LiveCall compares and publishes the same snapshot.
    private mutating func refreshDisplay() {
        guard recentSpoken.contains(where: { $0.partial }), entries.contains(where: { $0.written }) else {
            partialDisplay = nil
            return
        }
        var index = ReplyIndex(recentSpoken.map(\.normalized))
        partialDisplay = entries.filter { !$0.written || !index.matches($0.normalized) }
    }
    private var recentSpoken = [Line]()
    private var recentWritten = [String]()
    // Match the call subscription's bounded ID lifetime. A persistent edit
    // for a trimmed or interrupted row cannot start another exchange.
    private var writtenIDs = Set<String>()
    private var hiddenWritten = [String: Line]()
    private var pending = [Waiting]()
    private var order: UInt64 = 0
    private var ownerOrder: UInt64?
    private var lastWasOwner = false

    // Reserve a place at receipt, including for the owner's late transcript.
    // Delayed display, trimming and corrections must not move a reply across
    // a subsequent question.
    private mutating func reserve() -> UInt64 {
        order &+= 1
        return order
    }
    mutating func started() {
        ownerOrder = reserve()
        lastWasOwner = false
    }
    private mutating func reserveReply() -> UInt64 {
        if !lastWasOwner && entries.isEmpty && pending.isEmpty && ownerOrder == nil { started() }
        return reserve()
    }
    private mutating func insert(_ row: Line) {
        if let last = entries.last, last.order > row.order,
           let index = entries.firstIndex(where: { $0.order > row.order }) {
            entries.insert(row, at: index)
        } else { entries.append(row) }
    }
    @discardableResult
    mutating func owner(id: String, text: String) -> Bool {
        let key = "u/" + id
        guard !entries.contains(where: { $0.id == key }) else { return false }
        let position = ownerOrder ?? reserve()
        let late = entries.contains { $0.order > position && $0.role == .muse && !$0.partial } ||
            pending.contains { $0.row.order > position && !$0.duplicate }
        insert(Line(id: key, role: .owner, text: text, order: position))
        ownerOrder = nil
        lastWasOwner = !late
        trim()
        refreshDisplay()
        return late
    }
    mutating func response(id: String, text: String, final: Bool, report: (ReplyEdit) -> Void = { _ in }) {
        let key = "a/" + id
        let previous = recentSpoken.first { $0.id == key } ?? entries.first { $0.id == key }
        let position = previous?.order ?? reserveReply()
        let line = Line(id: key, role: .muse, text: String(text.suffix(2_400)), partial: !final, order: position)
        guard previous != line, final || previous?.partial != false else { return }
        if let index = entries.firstIndex(where: { $0.id == key }) {
            entries[index] = line
        } else {
            insert(line)
        }
        lastWasOwner = false
        recentSpoken.removeAll { $0.id == key }
        recentSpoken.append(line)
        var droppedFinal = false
        if recentSpoken.count > 8 { droppedFinal = !recentSpoken.removeFirst().partial }
        if final || droppedFinal {
            spokenFinals = ReplyIndex(recentSpoken.filter { !$0.partial }.map(\.normalized))
        }
        if final {
            // Remember a confirmed match even if more than eight utterances
            // arrive during the remaining overlap delay.
            var index = spokenFinals
            for i in pending.indices where !pending[i].duplicate {
                guard index.matches(pending[i].row.normalized) else { continue }
                pending[i].duplicate = true
                report(ReplyEdit(id: pending[i].row.id, text: nil, correction: true))
            }
            var hidden = [Line]()
            entries.removeAll { row in
                guard row.written, index.matches(row.normalized) else { return false }
                hidden.append(row)
                return true
            }
            spokenFinals = index
            for row in hidden {
                rememberHidden(id: String(row.id.dropFirst(2)), row: row)
                report(ReplyEdit(id: row.id, text: nil, correction: true))
            }
            let visible = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !visible.isEmpty || previous?.partial == false {
                report(ReplyEdit(id: key, text: visible.isEmpty ? nil : visible, correction: previous?.partial == false))
            }
        }
        trim()
        refreshDisplay()
    }
    mutating func interrupt() {
        entries.removeAll { $0.partial }
        recentSpoken.removeAll { $0.partial }
        partialDisplay = nil
        ownerOrder = nil
        pending.removeAll()
        hiddenWritten.removeAll()
    }

    private mutating func rememberHidden(id: String, row: Line) {
        if recentWritten.contains(id) { hiddenWritten[id] = row }
    }

    private func hasLaterReply(than position: UInt64) -> Bool {
        entries.contains { $0.order > position && !$0.partial } ||
            pending.contains { $0.row.order > position && !$0.duplicate } ||
            (ownerOrder ?? 0) > position
    }

    @discardableResult
    mutating func supplemental(id: String, text: String, now: Double,
                               report: (ReplyEdit) -> Void = { _ in }) -> Bool {
        let visible = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(visible.prefix(600)) + (visible.count > 600 ? "…" : "")
        let key = "w/" + id
        let duplicate = spokenFinals.matches(SpokenText.key(clipped))
        let relevant = !clipped.isEmpty && !duplicate
        let correction: Bool
        // A persistent correction can arrive before or after the overlap
        // check. It updates one row and never restarts the original delay.
        if let index = pending.firstIndex(where: { $0.id == id }) {
            guard pending[index].row.text != clipped else { return false }
            correction = !pending[index].duplicate || hasLaterReply(than: pending[index].row.order)
            // Empty display text retracts the body. Retain its original
            // position and deadline for an authoritative later correction.
            pending[index].row.text = clipped
            pending[index].duplicate = !relevant
        } else if let index = entries.firstIndex(where: { $0.id == key }) {
            guard entries[index].text != clipped else { return false }
            correction = true
            if relevant {
                entries[index].text = clipped
                trim()
            } else {
                var row = entries.remove(at: index)
                row.text = clipped
                rememberHidden(id: id, row: row)
            }
            refreshDisplay()
        } else if var hidden = hiddenWritten[id] {
            guard hidden.text != clipped else { return false }
            hidden.text = clipped
            correction = hasLaterReply(than: hidden.order)
            if relevant {
                hiddenWritten[id] = nil
                insert(hidden)
                trim()
                refreshDisplay()
            } else { hiddenWritten[id] = hidden }
        } else {
            guard !clipped.isEmpty, writtenIDs.count < 32_768, writtenIDs.insert(id).inserted else { return false }
            correction = false
            recentWritten.append(id)
            if recentWritten.count > 128 { hiddenWritten[recentWritten.removeFirst()] = nil }
            let position = reserveReply()
            let row = Line(id: key, role: .muse, text: clipped, order: position)
            pending.append(Waiting(id: id, row: row, firstCheck: now + 3, duplicate: duplicate))
            if pending.count > 64 { pending.removeFirst() }
        }
        if relevant || correction {
            report(ReplyEdit(id: key, text: relevant ? clipped : nil, correction: correction))
        }
        return true
    }

    @discardableResult
    mutating func drain(now: Double, speaking: Bool, report: (ReplyEdit) -> Void = { _ in }) -> String? {
        var latest: String?
        while let item = pending.first, now >= item.firstCheck {
            if speaking && now < item.firstCheck + 20 { break }
            pending.removeFirst()
            if item.duplicate || spokenFinals.matches(item.row.normalized) {
                rememberHidden(id: item.id, row: item.row)
                if !item.duplicate { report(ReplyEdit(id: item.row.id, text: nil, correction: true)) }
                continue
            }
            insert(item.row)
            latest = item.row.text
        }
        if latest != nil {
            trim()
            refreshDisplay()
        }
        return latest
    }

    var lastExchange: [Line] {
        // Hangup ends the window for matching new spoken captions. Resolve
        // confirmed writes using the same overlap rules as a normal tick.
        var closed = self
        closed.entries.removeAll { $0.partial }
        closed.drain(now: .infinity, speaking: false)
        let complete = closed.entries.filter { !$0.text.isEmpty }
        if let owner = complete.lastIndex(where: { $0.role == .owner }) {
            return Array(complete[owner...])
        }
        return Array(complete.suffix(1))
    }
    private mutating func trim() {
        var excess = entries.reduce(0) { $0 + $1.text.count } - 2_400
        var discarded = 0
        while discarded < entries.count && excess > 0 {
            let length = entries[discarded].text.count
            if excess < length {
                entries[discarded].text = String(entries[discarded].text.dropFirst(excess))
                break
            }
            excess -= length
            discarded += 1
        }
        if discarded > 0 { entries.removeFirst(discarded) }
    }
    static func overlaps(_ written: String, _ replies: [String]) -> Bool {
        var index = ReplyIndex(replies.suffix(8).map(SpokenText.key))
        return index.matches(SpokenText.key(written))
    }
}

struct MusicQueueWindow {
    static func rows(total: Int, current: Int) -> Range<Int> {
        guard current >= 1 && current <= total else { return 0..<0 }
        let width = min(total, 50)
        let start = max(1, min(total - width + 1, current - 5))
        return start..<(start + width)
    }
}
