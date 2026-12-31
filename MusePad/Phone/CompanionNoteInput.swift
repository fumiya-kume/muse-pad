import Foundation

/// A local draft belongs to one editor lifetime. Neither the photo nor the
/// unselected rows become part of a NearbyNote or of the recovery queue.
struct CompanionNoteInput {
    enum Source: Equatable { case draft, paste, photo }
    enum Problem: Error, Equatable { case noText, tooMuchText, invalidText, unreadableImage, largeImage }

    // Bound both the input to the line picker and its number of controls.
    // Sending has a separate, much smaller encoded limit in NearbyNote.
    static let maximumBytes = 32 * 1024
    static let maximumLines = 160

    struct Review: Identifiable {
        let id = UUID()
        let source: Source
        let rows: [String]
        fileprivate(set) var selected = Set<Int>()

        var text: String {
            rows.indices.filter { selected.contains($0) }.map { rows[$0] }.joined(separator: " ")
        }
    }

    let id = UUID()
    private(set) var draft = ""
    private(set) var problem: Problem?
    private(set) var reading: UUID?
    private(set) var review: Review?

    var editing: Bool { reading == nil && review == nil }
    var multiline: Bool { draft.contains(where: \.isNewline) }

    mutating func edit(_ text: String) {
        guard editing else { return }
        guard text.utf8.count <= Self.maximumBytes else {
            problem = .tooMuchText
            return
        }
        draft = text
        problem = nil
    }

    mutating func dismissProblem() {
        problem = nil
    }

    mutating func beginPhoto() -> UUID? {
        guard editing else { return nil }
        let ticket = UUID()
        reading = ticket
        problem = nil
        return ticket
    }

    mutating func cancelPhoto() {
        reading = nil
    }

    mutating func finishPhoto(_ result: Result<[String], Problem>, ticket: UUID) {
        guard reading == ticket else { return }
        reading = nil
        switch result {
        case .success(let lines): present(lines, from: .photo)
        case .failure(let error): problem = error
        }
    }

    mutating func paste(_ items: [String]) {
        present(items, from: .paste)
    }

    mutating func reviewDraft() {
        present([draft], from: .draft)
    }

    private mutating func present(_ items: [String], from source: Source) {
        guard editing else { return }
        guard items.count <= Self.maximumLines else { problem = .tooMuchText; return }
        var remaining = Self.maximumBytes
        var rows = [String]()
        for item in items {
            guard item.utf8.count <= remaining else { problem = .tooMuchText; return }
            remaining -= item.utf8.count
            for part in item.split(whereSeparator: \.isNewline) {
                let text = part.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "\t", with: " ")
                guard !text.isEmpty else { continue }
                // Reject hidden direction overrides and controls instead of
                // presenting a selection that differs from the sent text.
                guard !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    problem = .invalidText
                    return
                }
                guard rows.count < Self.maximumLines else { problem = .tooMuchText; return }
                rows.append(text)
            }
        }
        guard !rows.isEmpty else { problem = .noText; return }
        problem = nil
        review = Review(source: source, rows: rows)
    }

    mutating func select(_ index: Int, in reviewID: UUID, enabled: Bool) {
        guard review?.id == reviewID, review?.rows.indices.contains(index) == true else { return }
        if enabled { review?.selected.insert(index) }
        else { review?.selected.remove(index) }
    }

    mutating func dismiss(_ reviewID: UUID) {
        guard review?.id == reviewID else { return }
        review = nil
    }

    mutating func apply(_ reviewID: UUID) {
        guard let current = review, current.id == reviewID, !current.selected.isEmpty else { return }
        let start = current.source == .draft ? "" : draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = start.isEmpty ? current.text : start + " " + current.text
        review = nil
        edit(next)
    }

    /// Validate the real packet shape, including any recovery fields and
    /// JSON escaping. Never shorten a selected line to make it fit.
    func candidate(source: String, queue: NoteOutbox?, date: Date, at time: ContinuousClock.Instant) -> NearbyNote? {
        guard editing, problem == nil, !multiline else { return nil }
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = NearbyNote(id: UUID(), text: body, source: source)
        if let queue { return queue.candidate(message, date: date, at: time) }
        return message.valid ? message : nil
    }
}
