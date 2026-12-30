import Foundation

/// A reference document has a transport receipt, with no conversation turn.
struct LinkMaterial {
    let chat: LinkDestination
    let note: String
    let attachment: LinkAttachment

    func request(node: String) throws -> LinkRequest {
        guard chat.valid, LinkRules.token(node) != nil,
              ["application/zip", "audio/ogg"].contains(attachment.mime),
              !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              note.utf8.count <= 65_536 else { throw LinkFailure.invalid }
        let items: [LinkObject] = [["type": "text", "text": note], try attachment.item()]
        var parameters: LinkObject = [
            "message": note, "output_modality": "text", "device_id": node,
            "items": items, "session_id": NSNull()
        ]
        if let thread = chat.thread { parameters["session_id"] = thread }
        return try .post("/chat/stream", json: parameters)
    }

    func check(_ reply: LinkReply) throws {
        guard reply.success else { throw LinkFailure.http(reply.status, nil) }
        if reply.body.isEmpty { return }
        guard let object = try? LinkWire.object(reply.body) else { throw LinkFailure.uncertain }
        func checkEnvelope(_ value: LinkObject) throws {
            guard LinkWire.validReply(value),
                  value["success"] == nil || LinkWire.bool(value["success"]) == true,
                  value["accepted"] == nil || LinkWire.bool(value["accepted"]) == true,
                  !["error", "failed", "rejected"].contains((value["status"] as? String ?? "").lowercased())
            else { throw LinkFailure.refused }
            if let raw = value["is_thread"], LinkWire.bool(raw) != (chat.id != nil) {
                throw LinkFailure.uncertain
            }
            if let received = value["session_id"] {
                if let thread = chat.thread {
                    guard received as? String == thread else { throw LinkFailure.uncertain }
                } else if !(received is NSNull) && received as? String != "" && received as? String != "main" {
                    throw LinkFailure.uncertain
                }
            }
        }
        try checkEnvelope(object)
        for key in ["result", "payload"] {
            if let nested = object[key] as? LinkObject { try checkEnvelope(nested) }
            else if LinkWire.bool(object[key]) == false { throw LinkFailure.refused }
        }
    }
}

extension LinkChatClient {
    /// Verify the selected existing destination before submitting, including
    /// for Main. Do not wait for chat events, synthesize speech or auto-retry.
    func deliver(_ document: LinkMaterial, authorized: @escaping () -> Bool) async throws {
        try Task.checkCancellation()
        guard authorized() else { throw LinkFailure.refused }
        let request = try document.request(node: node)
        let check = try await subscribe(document.chat, authorized: authorized)
        defer { check.stream.cancel() }
        let permitted = { !mux.closed && authorized() && check.stream.receiving }
        guard permitted() else { throw LinkFailure.refused }
        let admission = LinkMultiplexer.Admission { guard permitted() else { throw LinkFailure.refused } }
        let reply: LinkReply
        do {
            reply = try await mux.request(request, timeout: 60, admission: admission, authorized: permitted)
        } catch {
            if admission.started { throw LinkFailure.uncertain }
            throw error
        }
        guard authorized(), !Task.isCancelled else { throw LinkFailure.uncertain }
        // An upstream timeout or server failure does not prove that the
        // submitted attachment failed to reach the selected chat.
        if !reply.success && !LinkDevicePost.wasRejected(reply.status) { throw LinkFailure.uncertain }
        try document.check(reply)
    }
}
