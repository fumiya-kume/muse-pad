import Foundation

struct ConversationLog {
    struct Line: Equatable {
        enum Role { case owner, muse }
        let id: String
        let role: Role
        var text: String
        var partial = false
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
        var text: String
        let firstCheck: Double
        var duplicate: Bool
        let turn: UInt64
    }
    private(set) var lines = [Line]()
    private var recentSpoken = [Line]()
    private var recentWritten = [String]()
    private var hiddenWritten = [String: String]()
    private var turn: UInt64 = 0
    private var pending = [Waiting]()
    private var turnStart: Int?
    private var lastWasOwner = false

    mutating func started() {
        turn &+= 1
        turnStart = lines.count
        lastWasOwner = false
    }
    @discardableResult
    mutating func owner(id: String, text: String) -> Bool {
        let key = "u/" + id
        guard !lines.contains(where: { $0.id == key }) else { return false }
        let position = min(lines.count, turnStart ?? lines.count)
        let late = lines[position...].contains { $0.role == .muse && !$0.partial } ||
            (turnStart != nil && pending.contains { $0.turn == turn && !$0.duplicate })
        lines.insert(Line(id: key, role: .owner, text: text), at: position)
        turnStart = nil
        lastWasOwner = !late
        trim()
        return late
    }
    mutating func response(id: String, text: String, final: Bool, report: (ReplyEdit) -> Void = { _ in }) {
        let key = "a/" + id
        let line = Line(id: key, role: .muse, text: String(text.suffix(2_400)), partial: !final)
        let previous = recentSpoken.first { $0.id == key } ?? lines.first { $0.id == key }
        guard previous != line, final || previous?.partial != false else { return }
        if let index = lines.firstIndex(where: { $0.id == key }) {
            lines[index] = line
        } else {
            if !lastWasOwner && lines.isEmpty && turnStart == nil { turnStart = 0 }
            lines.append(line)
        }
        lastWasOwner = false
        recentSpoken.removeAll { $0.id == key }
        recentSpoken.append(line)
        if recentSpoken.count > 8 { recentSpoken.removeFirst() }
        let replies = recentSpoken.map(\.text)
        for index in lines.indices.reversed() {
            let row = lines[index]
            guard row.id.hasPrefix("w/"), Self.overlaps(row.text, replies) else { continue }
            rememberHidden(id: String(row.id.dropFirst(2)), text: row.text)
            removeLine(at: index)
            report(ReplyEdit(id: row.id, text: nil, correction: true))
        }
        if final {
            let visible = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !visible.isEmpty || previous?.partial == false {
                report(ReplyEdit(id: key, text: visible.isEmpty ? nil : visible, correction: previous?.partial == false))
            }
        }
        trim()
    }
    mutating func interrupt() {
        lines.removeAll { $0.partial }
        recentSpoken.removeAll { $0.partial }
        turnStart = nil
        pending.removeAll()
        hiddenWritten.removeAll()
    }

    private mutating func removeLine(at index: Int) {
        lines.remove(at: index)
        if let start = turnStart, start > index { turnStart = start - 1 }
    }

    private mutating func rememberHidden(id: String, text: String) {
        if recentWritten.contains(id) { hiddenWritten[id] = text }
    }

    @discardableResult
    mutating func supplemental(id: String, text: String, now: Double,
                               report: (ReplyEdit) -> Void = { _ in }) -> Bool {
        let visible = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(visible.prefix(600)) + (visible.count > 600 ? "…" : "")
        let key = "w/" + id
        let duplicate = Self.overlaps(clipped, recentSpoken.map(\.text))
        let relevant = !clipped.isEmpty && !duplicate
        let correction: Bool
        // A persistent correction can arrive before or after the overlap
        // check. It updates one row and never restarts the original delay.
        if let index = pending.firstIndex(where: { $0.id == id }) {
            guard pending[index].text != clipped else { return false }
            correction = !pending[index].duplicate
            if clipped.isEmpty { pending.remove(at: index) }
            else {
                pending[index].text = clipped
                pending[index].duplicate = duplicate
            }
        } else if let index = lines.firstIndex(where: { $0.id == key }) {
            guard lines[index].text != clipped else { return false }
            correction = true
            if relevant {
                lines[index].text = clipped
                trim()
            } else {
                removeLine(at: index)
                if duplicate { rememberHidden(id: id, text: clipped) }
            }
        } else if let hidden = hiddenWritten[id] {
            guard hidden != clipped else { return false }
            correction = false
            if relevant {
                hiddenWritten[id] = nil
                lines.append(Line(id: key, role: .muse, text: clipped))
                trim()
            } else { hiddenWritten[id] = clipped }
        } else {
            guard !clipped.isEmpty, !recentWritten.contains(id) else { return false }
            correction = false
            recentWritten.append(id)
            if recentWritten.count > 128 { hiddenWritten[recentWritten.removeFirst()] = nil }
            pending.append(Waiting(id: id, text: clipped, firstCheck: now + 3,
                                   duplicate: duplicate, turn: turn))
            if pending.count > 64 { pending.removeFirst() }
        }
        if clipped.isEmpty {
            recentWritten.removeAll { $0 == id }
            hiddenWritten[id] = nil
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
            let key = "w/" + item.id
            if item.duplicate || Self.overlaps(item.text, recentSpoken.map(\.text)) {
                rememberHidden(id: item.id, text: item.text)
                if !item.duplicate { report(ReplyEdit(id: key, text: nil, correction: true)) }
                continue
            }
            lines.append(Line(id: key, role: .muse, text: item.text))
            latest = item.text
            trim()
        }
        return latest
    }

    var lastExchange: [Line] {
        let complete = lines.filter { !$0.partial && !$0.text.isEmpty }
        if let owner = complete.lastIndex(where: { $0.role == .owner }) {
            return Array(complete[owner...])
        }
        return Array(complete.suffix(1))
    }
    private mutating func trim() {
        var excess = lines.reduce(0) { $0 + $1.text.count } - 2_400
        while !lines.isEmpty && excess > 0 {
            if excess < lines[0].text.count {
                lines[0].text = String(lines[0].text.dropFirst(excess))
                return
            }
            excess -= lines.removeFirst().text.count
            if let start = turnStart { turnStart = max(0, start - 1) }
        }
    }
    static func overlaps(_ written: String, _ replies: [String]) -> Bool {
        let text = SpokenText.key(written)
        guard !text.isEmpty else { return false }
        let keys = replies.suffix(8).map(SpokenText.key)
        if keys.contains(text) { return true }
        let utterances = keys.joined()
        if text.count < 5 { return utterances == text }
        if utterances.contains(text) { return true }
        func pairs(_ s: String) -> Set<String> {
            Set(zip(s, s.dropFirst()).map { String($0.0) + String($0.1) })
        }
        let expected = pairs(text)
        let common = pairs(utterances).intersection(expected)
        return common.count * 10 >= expected.count * 7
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
