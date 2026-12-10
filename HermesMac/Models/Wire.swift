import Foundation

// Open JSON values deliberately tolerate new event fields without losing known data.
enum JSON: Codable, Equatable, Sendable {
    case object([String: JSON]), array([JSON]), string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: JSON].self) { self = .object(v) }
        else { self = .array(try c.decode([JSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    subscript(_ key: String) -> JSON { if case .object(let o) = self { return o[key] ?? .null }; return .null }
    var string: String { if case .string(let v) = self { return v }; return "" }
    var array: [JSON] { if case .array(let v) = self { return v }; return [] }
    var bool: Bool { if case .bool(let v) = self { return v }; return false }
    var number: Double { if case .number(let v) = self { return v }; return 0 }
    var int: Int? {
        guard case .number(let v) = self, v.isFinite, v.rounded(.towardZero) == v,
              v >= Double(Int.min), v <= Double(Int.max) else { return nil }
        return Int(v)
    }
    var pretty: String { guard let data = try? JSONEncoder.pretty.encode(self) else { return "" }; return String(decoding: data, as: UTF8.self) }
}
extension JSONEncoder {
    private static let prettyThreadKey = "com.hermes.mac.JSONEncoder.pretty"

    static var pretty: JSONEncoder {
        if let existing = Thread.current.threadDictionary[prettyThreadKey] as? JSONEncoder {
            return existing
        }
        let encoder = makePrettyEncoder()
        Thread.current.threadDictionary[prettyThreadKey] = encoder
        return encoder
    }

    private static func makePrettyEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
struct Profile: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let displayName: String
    let description: String
    init(_ json: JSON) { name = json["name"].string; displayName = json["display_name"].string.isEmpty ? name : json["display_name"].string; description = json["description"].string }
}
struct SessionSummary: Identifiable, Equatable, Codable {
    let id: String
    var title: String
    let preview: String
    init(_ json: JSON) { id = json["id"].string; title = json["title"].string.isEmpty ? L10n.tr("未命名会话", "Untitled Session") : json["title"].string; preview = json["preview"].string }
    init(id: String, title: String) { self.id = id; self.title = title; preview = "" }
}
struct Message: Identifiable, Equatable {
    let id: String
    let role: String
    var text: String
    var deliveryStatus: String?
    var sentContent: SentMessageContent?

    var attachmentContent: SentMessageContent? {
        sentContent ?? SentMessageContent(prompt: text)
    }

    init(id: String = UUID().uuidString, role: String, text: String) { self.id = id; self.role = role; self.text = text }
    init(_ json: JSON) {
        let row = json["_row_id"] == .null ? json["id"] : json["_row_id"]
        id = row.string.isEmpty ? (row == .null ? UUID().uuidString : "row-" + String(row.number)) : row.string
        role = json["role"].string
        let content = json["display_content"] == .null ? json["content"] : json["display_content"]
        text = content.string.isEmpty ? (content.array.isEmpty ? json["text"].string : content.array.map { $0["text"].string }.joined()) : content.string
    }
    static func visibleHistory(_ rows: [JSON]) -> [Message] {
        rows.filter {
            $0["display_kind"].string != "hidden" && ($0["role"].string == "user" || $0["role"].string == "assistant")
        }
            .map(Message.init)
            .filter { !$0.text.isEmpty }
    }
}
struct ToolCall: Identifiable, Equatable {
    private final class FormattedCache {
        var value: String?
    }

    let id: String
    let name: String
    var complete: Bool
    private var explicitDetails: String?
    private var rawArgs: JSON?
    private var rawResult: JSON?
    private var cache = FormattedCache()

    init(id: String, name: String, details: String, complete: Bool = false) {
        self.id = id
        self.name = name
        self.complete = complete
        self.explicitDetails = details
    }

    init(id: String, name: String, args: JSON, complete: Bool = false) {
        self.id = id
        self.name = name
        self.complete = complete
        self.rawArgs = args
    }

    var details: String {
        get {
            if let explicitDetails { return explicitDetails }
            if let cached = cache.value { return cached }
            var formatted = rawArgs?.pretty ?? ""
            if let rawResult {
                formatted += "\n" + rawResult.pretty
            }
            cache.value = formatted
            return formatted
        }
        set {
            explicitDetails = newValue
            rawArgs = nil
            rawResult = nil
            cache = FormattedCache()
        }
    }

    mutating func appendResult(_ result: JSON) {
        if explicitDetails != nil {
            explicitDetails = details + "\n" + result.pretty
        } else {
            rawResult = result
            cache = FormattedCache()
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.complete == rhs.complete
            && lhs.explicitDetails == rhs.explicitDetails
            && lhs.rawArgs == rhs.rawArgs
            && lhs.rawResult == rhs.rawResult
    }
}
struct ToolActivity: Identifiable {
    let id: String
    var afterMessageID: String?
    var tools: [ToolCall]
}
enum ConversationEntry: Identifiable {
    case message(Message)
    case tools(ToolActivity)

    var id: String {
        switch self {
        case .message(let message): return "message-" + message.id
        case .tools(let activity): return "tools-" + activity.id
        }
    }
}
struct Approval: Identifiable {
    enum Kind: String, Equatable {
        case command
        case access
        case network
    }

    let id: String
    let params: JSON

    var kind: Kind {
        switch params["kind"].string {
        case "access": return .access
        case "network": return .network
        default: return .command
        }
    }

    var descriptionText: String { params["description"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var commandText: String { params["command"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var pathText: String { params["path"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var accessLevel: String { params["access"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hostText: String { params["host"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var labelText: String { params["label"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var riskText: String { params["risk"].string.trimmingCharacters(in: .whitespacesAndNewlines) }
    var choices: [String] { params["choices"].array.map(\.string).filter { !$0.isEmpty } }
    var promptID: String { params["prompt_id"].string }
    var executionGeneration: Int? { params["execution_generation"].int }

    func matches(identifier: String) -> Bool {
        guard !identifier.isEmpty else { return false }
        return id == identifier || promptID == identifier
    }
}
struct ConversationKey: Hashable, Codable, Sendable { let service: String; let profile: String; let storedID: String }
struct ClientError: LocalizedError { let message: String; var retryable = false; var httpStatus: Int? = nil; var rpcCode: Int? = nil; var rpcReason: String? = nil; var errorDescription: String? { message } }
