import Foundation

/// Typed inputs for the chat/model RPC contract. Dynamic responses remain open JSON
/// so additive server fields and snapshot receive ordinals survive transport decoding.
enum HermesRPCRequest {
    struct ImageInput: Sendable {
        let path: String
        let mimeType: String
    }

    enum FollowUpMethod: String, Sendable {
        case redirect = "session.redirect"
        case steer = "session.steer"
    }

    case capabilities
    case describeRuntime
    case describeSession
    case inboxList(profile: String)
    case inboxRead(profile: String, sessionID: String, read: Bool)
    case createSession(profile: String, source: String = "dashboard", closeOnDisconnect: Bool? = false)
    case resumeSession(profile: String, sessionID: String)
    case modelOptions(profile: String, runtimeID: String?, refresh: Bool)
    case setModel(profile: String, runtimeID: String, choice: ModelChoice, confirmed: Bool)
    case submitPrompt(profile: String, runtimeID: String, text: String, queued: Bool = false, images: [ImageInput] = [], submissionID: String? = nil)
    case followUp(FollowUpMethod, profile: String, runtimeID: String, text: String, executionGeneration: Int? = nil)
    case attach(profile: String, runtimeID: String, attachment: ComposerAttachment)
    case detachImage(profile: String, runtimeID: String, path: String)
    case interrupt(profile: String, runtimeID: String, executionGeneration: Int? = nil)
    case clarifyRespond(profile: String, runtimeID: String, executionGeneration: Int, promptID: String, answer: String)
    case approve(profile: String, runtimeID: String, executionGeneration: Int, promptID: String, choice: String)

    var method: String {
        switch self {
        case .capabilities: return "client.capabilities"
        case .describeRuntime: return "runtime.describe"
        case .describeSession: return "session.describe"
        case .inboxList: return "inbox.list"
        case .inboxRead: return "inbox.read"
        case .createSession: return "session.create"
        case .resumeSession: return "session.resume"
        case .modelOptions: return "model.options"
        case .setModel: return "config.set"
        case .submitPrompt: return "prompt.submit"
        case .followUp(let method, _, _, _, _): return method.rawValue
        case .attach(_, _, let attachment): return attachment.isImage ? "image.attach_bytes" : "file.attach"
        case .detachImage: return "image.detach"
        case .interrupt: return "session.interrupt"
        case .clarifyRespond: return "clarify.respond"
        case .approve: return "approval.respond"
        }
    }

    var params: [String: JSON] {
        switch self {
        case .inboxList(let profile):
            return ["profile": .string(profile), "limit": .number(200)]
        case .inboxRead(let profile, let sessionID, let read):
            return ["profile": .string(profile), "session_id": .string(sessionID), "read": .bool(read)]
        case .capabilities:
            return ["server_requests": .bool(true)]
        case .describeRuntime, .describeSession: return [:]
        case .createSession(let profile, let source, let closeOnDisconnect):
            var params: [String: JSON] = ["profile": .string(profile), "source": .string(source)]
            if let closeOnDisconnect { params["close_on_disconnect"] = .bool(closeOnDisconnect) }
            return params
        case .resumeSession(let profile, let sessionID):
            return ["profile": .string(profile), "session_id": .string(sessionID), "omit_messages": .bool(true)]
        case .modelOptions(let profile, let runtimeID, let refresh):
            var params: [String: JSON] = ["profile": .string(profile)]
            if let runtimeID { params["session_id"] = .string(runtimeID) }
            if refresh { params["refresh"] = .bool(true) }
            return params
        case .setModel(let profile, let runtimeID, let choice, let confirmed):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["key"] = .string("model"); params["value"] = .string(choice.switchValue)
            if confirmed { params["confirm_expensive_model"] = .bool(true) }
            return params
        case .submitPrompt(let profile, let runtimeID, let text, let queued, let images, let submissionID):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["text"] = .string(text)
            if queued { params["queued"] = .bool(true) }
            if let submissionID, !submissionID.isEmpty { params["submission_id"] = .string(submissionID) }
            if !images.isEmpty {
                params["attachments"] = .array(images.map { .object(["path": .string($0.path), "mime": .string($0.mimeType)]) })
            }
            return params
        case .followUp(_, let profile, let runtimeID, let text, let executionGeneration):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["text"] = .string(text)
            if let executionGeneration { params["execution_generation"] = .number(Double(executionGeneration)) }
            return params
        case .attach(let profile, let runtimeID, let attachment):
            return Self.attachParams(
                profile: profile,
                runtimeID: runtimeID,
                filename: attachment.name,
                mimeType: attachment.mimeType,
                isImage: attachment.isImage,
                data: attachment.data
            )
        case .detachImage(let profile, let runtimeID, let path):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["path"] = .string(path)
            return params
        case .interrupt(let profile, let runtimeID, let executionGeneration):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            if let executionGeneration { params["execution_generation"] = .number(Double(executionGeneration)) }
            return params
        case .clarifyRespond(let profile, let runtimeID, let executionGeneration, let promptID, let answer):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["execution_generation"] = .number(Double(executionGeneration))
            params["prompt_id"] = .string(promptID)
            params["answer"] = .string(answer)
            return params
        case .approve(let profile, let runtimeID, let executionGeneration, let promptID, let choice):
            var params = Self.sessionParams(profile: profile, runtimeID: runtimeID)
            params["execution_generation"] = .number(Double(executionGeneration))
            params["prompt_id"] = .string(promptID)
            params["choice"] = .string(choice)
            return params
        }
    }

    static func attachParams(
        profile: String,
        runtimeID: String,
        filename: String,
        mimeType: String,
        isImage: Bool,
        data: Data
    ) -> [String: JSON] {
        var params = sessionParams(profile: profile, runtimeID: runtimeID)
        if isImage {
            params["filename"] = .string(filename)
            params["content_base64"] = .string(data.base64EncodedString())
        } else {
            params["name"] = .string(filename)
            params["data_url"] = .string("data:\(mimeType);base64," + data.base64EncodedString())
        }
        return params
    }

    private static func sessionParams(profile: String, runtimeID: String) -> [String: JSON] {
        ["profile": .string(profile), "session_id": .string(runtimeID)]
    }
}

@MainActor protocol HermesRPCExecuting {
    func execute(_ request: HermesRPCRequest) async throws -> JSON
}
