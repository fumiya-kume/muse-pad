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
    typealias Prepare = @MainActor (Object) async throws -> RoomReply
    let prepare: Prepare

    init(_ name: String, _ description: String, required: [String: Field] = [:],
         optional: [String: Field] = [:], timeoutMS: Int = 30_000,
         run: @escaping Handler) {
        self.init(protected: name, description, required: required, optional: optional, timeoutMS: timeoutMS) {
            RoomReply(try await run($0))
        }
    }

    init(protected name: String, _ description: String, required: [String: Field] = [:],
         optional: [String: Field] = [:], timeoutMS: Int = 30_000, prepare: @escaping Prepare) {
        self.name = name
        self.description = description
        self.required = required
        self.optional = optional
        self.timeoutMS = timeoutMS
        self.prepare = prepare
    }

    /// Local invocations consume their result immediately. The control channel
    /// instead keeps the permission alive through its final transport write.
    @MainActor func run(_ args: Object) async throws -> Object {
        let reply = try await prepare(args)
        defer { reply.finish() }
        guard reply.authorized, !Task.isCancelled, await reply.revalidate?() != false,
              reply.authorized, !Task.isCancelled else { throw RoomFailure("Result unavailable") }
        return reply.payload
    }
}

/// A private reply stays bound to one operation. Its synchronous authorization
/// is cheap enough to check on every frame. Slow source checks run once, when
/// the write reaches the head of the queue, followed by a fresh authorization.
@MainActor final class RoomReply {
    let payload: RoomCommand.Object
    private let permitted: (() -> Bool)?
    let revalidate: (@MainActor () async -> Bool)?
    private var retire: (() -> Void)?
    private var finished = false

    init(_ payload: RoomCommand.Object, authorized: (() -> Bool)? = nil,
         revalidate: (@MainActor () async -> Bool)? = nil, retire: (() -> Void)? = nil) {
        self.payload = payload
        self.permitted = authorized
        self.revalidate = revalidate
        self.retire = retire
    }

    var isProtected: Bool { permitted != nil || revalidate != nil }
    var authorized: Bool { !finished && permitted?() != false }

    func finish() {
        guard !finished else { return }
        finished = true
        retire?()
        retire = nil
    }
}

/// Only pass fixed, non-sensitive descriptions to the paired channel.
struct RoomFailure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}
