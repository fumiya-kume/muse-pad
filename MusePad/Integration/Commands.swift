import Foundation

/// Metadata and implementation for one link.invoke operation. Wire transport checks
/// argument types, authentication, deadlines and duplicate invocation identifiers.
struct RoomCommand {
    enum Kind: String {
        case string, integer, number, boolean, object, array
    }
    struct Field {
        let type: Kind
        let description: String
        init(_ type: Kind, _ description: String) {
            self.type = type
            self.description = description
        }
    }
    typealias Object = [String: Any]
    typealias Handler = @MainActor (Object) async throws -> Object
    let name: String
    let description: String
    let required: [String: Field]
    let optional: [String: Field]
    let timeoutMS: Int
    let run: Handler

    init(_ name: String, _ description: String, required: [String: Field] = [:],
         optional: [String: Field] = [:], timeoutMS: Int = 30_000,
         run: @escaping Handler) {
        self.name = name
        self.description = description
        self.required = required
        self.optional = optional
        self.timeoutMS = timeoutMS
        self.run = run
    }
}

/// Only pass fixed, non-sensitive descriptions to the paired channel.
struct RoomFailure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}
