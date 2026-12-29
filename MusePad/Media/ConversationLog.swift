import Foundation

struct ConversationLog {
    struct Line: Equatable {
        enum Role { case owner, muse }
        let id: String
        let role: Role
        var text: String
        var partial = false
    }
    private struct Waiting {
        let id: String
        var text: String
        let firstCheck: Double
    }
    private(set) var lines = [Line]()
    private var recentSpoken = [Line]()
    private var recentWritten = [String]()
    private var pending = [Waiting]()
    private var turnStart: Int?
    private var lastWasOwner = false

    mutating func started() {
        turnStart = lines.count
        lastWasOwner = false
    }
    @discardableResult
    mutating func owner(id: String, text: String) -> Bool {
        let key = "u/" + id
        guard !lines.contains(where: { $0.id == key }) else { return false }
        let position = min(lines.count, turnStart ?? lines.count)
        let late = lines[position...].contains { $0.role == .muse && !$0.partial }
        lines.insert(Line(id: key, role: .owner, text: text), at: position)
        turnStart = nil
        lastWasOwner = !late
        trim()
        return late
    }
    mutating func response(id: String, text: String, final: Bool) {
        let key = "a/" + id
        let line = Line(id: key, role: .muse, text: String(text.suffix(2_400)), partial: !final)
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
        lines.removeAll { $0.id.hasPrefix("w/") && Self.overlaps($0.text, replies) }
        trim()
    }
    mutating func interrupt() {
        lines.removeAll { $0.partial }
        recentSpoken.removeAll { $0.partial }
        turnStart = nil
        pending.removeAll()
    }

    @discardableResult
    mutating func supplemental(id: String, text: String, now: Double) -> Bool {
        let visible = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(visible.prefix(600)) + (visible.count > 600 ? "…" : "")
        // A persistent correction can arrive before or after the overlap
        // check. It updates one row and never restarts the original delay.
        if let index = pending.firstIndex(where: { $0.id == id }) {
            guard pending[index].text != clipped else { return false }
            if clipped.isEmpty {
                pending.remove(at: index)
                recentWritten.removeAll { $0 == id }
            } else { pending[index].text = clipped }
            return true
        }
        if let index = lines.firstIndex(where: { $0.id == "w/" + id }) {
            guard lines[index].text != clipped else { return false }
            if clipped.isEmpty || Self.overlaps(clipped, recentSpoken.map(\.text)) {
                lines.remove(at: index)
                if let start = turnStart, start > index { turnStart = start - 1 }
                if clipped.isEmpty { recentWritten.removeAll { $0 == id } }
            } else {
                lines[index].text = clipped
                trim()
            }
            return true
        }
        guard !clipped.isEmpty, !recentWritten.contains(id) else { return false }
        recentWritten.append(id)
        if recentWritten.count > 128 { recentWritten.removeFirst() }
        pending.append(Waiting(id: id, text: clipped, firstCheck: now + 3))
        if pending.count > 64 { pending.removeFirst() }
        return true
    }

    @discardableResult
    mutating func drain(now: Double, speaking: Bool) -> String? {
        var latest: String?
        while let item = pending.first, now >= item.firstCheck {
            if speaking && now < item.firstCheck + 20 { break }
            pending.removeFirst()
            if Self.overlaps(item.text, recentSpoken.map(\.text)) { continue }
            lines.append(Line(id: "w/" + item.id, role: .muse, text: item.text))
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
