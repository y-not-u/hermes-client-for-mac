import Foundation
import Observation

enum ReadOnlyReason: Equatable {
    case profileDeleted
    case historyUnavailable(String)
    case custom(String)

    var localizedMessage: String {
        switch self {
        case .profileDeleted:
            return L10n.tr("此角色已被删除", "This profile has been deleted")
        case .historyUnavailable(let detail):
            return L10n.tr(
                "历史暂无法恢复，当前为只读：\(detail)",
                "History is temporarily unavailable; read-only: \(detail)"
            )
        case .custom(let raw):
            return raw
        }
    }
}

enum DeliveryStatus: Equatable {
    case submitting
    case steerSubmitted
    case queuedNextTurn
    case submittedNextTurn
    case failed
    case unknown
    case recalledToComposer
    case custom(String)

    var localizedTitle: String {
        switch self {
        case .submitting:
            return L10n.tr("正在提交…", "Submitting…")
        case .steerSubmitted:
            return L10n.tr("已提交补充，等待执行边界", "Guidance submitted, waiting for next step")
        case .queuedNextTurn:
            return L10n.tr("已排队，等待下一轮", "Queued for next turn")
        case .submittedNextTurn:
            return L10n.tr("已提交下一轮", "Submitted for next turn")
        case .failed:
            return L10n.tr("提交失败", "Submission failed")
        case .unknown:
            return L10n.tr("提交结果未知", "Submission outcome unknown")
        case .recalledToComposer:
            return L10n.tr("发送未确认 · 已取回到输入框", "Unconfirmed · Restored to composer")
        case .custom(let raw):
            return raw
        }
    }

    init(rawStatus: String) {
        switch rawStatus {
        case "正在提交…", "Submitting…":
            self = .submitting
        case "已提交补充，等待执行边界", "Guidance submitted, waiting for next step":
            self = .steerSubmitted
        case "已排队，等待下一轮", "Queued for next turn":
            self = .queuedNextTurn
        case "已提交下一轮", "Submitted for next turn":
            self = .submittedNextTurn
        case "提交失败", "Submission failed":
            self = .failed
        case "提交结果未知", "Submission outcome unknown":
            self = .unknown
        case "发送未确认 · 已取回到输入框", "Unconfirmed · Restored to composer":
            self = .recalledToComposer
        default:
            self = .custom(rawStatus)
        }
    }
}

@MainActor @Observable final class Conversation {
    let key: ConversationKey
    var runtimeID: String?
    private(set) var hasMessages = false
    private var storedMessages: [Message] = [] {
        didSet {
            entriesRevision &+= 1
            let nonEmpty = !storedMessages.isEmpty
            if hasMessages != nonEmpty {
                hasMessages = nonEmpty
            }
        }
    }
    private var deliveryStatuses: [String: DeliveryStatus] = [:] {
        didSet { entriesRevision &+= 1 }
    }
    var messages: [Message] {
        get {
            let states = deliveryStatuses
            guard !states.isEmpty else { return storedMessages }
            return storedMessages.map { message in
                guard let state = states[message.id] else { return message }
                var copy = message
                copy.deliveryStatus = state.localizedTitle
                return copy
            }
        }
        set {
            storedMessages = newValue
            for message in newValue {
                if let raw = message.deliveryStatus, deliveryStatuses[message.id]?.localizedTitle != raw {
                    deliveryStatuses[message.id] = DeliveryStatus(rawStatus: raw)
                }
            }
        }
        _modify {
            yield &storedMessages
        }
    }
    private(set) var lastSubmittedMessageID: String?
    var toolActivities: [ToolActivity] = [] {
        didSet { entriesRevision &+= 1 }
    }
    @ObservationIgnored private var entriesRevision: UInt64 = 1
    @ObservationIgnored private var cachedEntriesRevision: UInt64 = 0
    @ObservationIgnored private var cachedEntriesLanguage: ResolvedLanguage?
    @ObservationIgnored private var cachedEntries: [ConversationEntry] = []
    var tools: [ToolCall] { toolActivities.flatMap(\.tools) }
    var toolCount: Int { toolActivities.reduce(0) { $0 + $1.tools.count } }
    var entries: [ConversationEntry] {
        // Read observed properties unconditionally so @Observable registers tracking
        // even on cache hits.
        let _ = storedMessages
        let _ = deliveryStatuses
        let currentToolActivities = toolActivities
        let currentLanguage = L10n.language
        if cachedEntriesRevision == entriesRevision && cachedEntriesLanguage == currentLanguage {
            return cachedEntries
        }
        let currentMessages = messages
        // Index once instead of scanning every tool group for every message.
        // Unanchored groups lead the transcript; groups for unloaded history stay hidden.
        let activitiesByMessage = Dictionary(grouping: currentToolActivities, by: \.afterMessageID)
        var result: [ConversationEntry] = []
        result.reserveCapacity(currentMessages.count + currentToolActivities.count)
        result.append(contentsOf: (activitiesByMessage[nil] ?? []).map(ConversationEntry.tools))
        for message in currentMessages {
            result.append(.message(message))
            if let activities = activitiesByMessage[message.id] {
                result.append(contentsOf: activities.map(ConversationEntry.tools))
            }
        }
        cachedEntries = result
        cachedEntriesRevision = entriesRevision
        cachedEntriesLanguage = currentLanguage
        return result
    }
    var approvals: [Approval] = []
    @ObservationIgnored var notifiedApprovalIDs: Set<String> = []
    var submittingApprovals: Set<String> = []
    var approvalErrors: [String: String] = [:]
    @ObservationIgnored var notifiedClarifyIDs: Set<String> = []
    var clarifyRequests: [ClarifyRequest] = []
    var submittingClarify: Set<String> = []
    var clarifyErrors: [String: String] = [:]
    var secretRequests: [SecretRequest] = []
    var submittingSecrets: Set<String> = []
    var secretErrors: [String: String] = [:]
    var sudoRequests: [SudoRequest] = []
    var submittingSudo: Set<String> = []
    var sudoErrors: [String: String] = [:]
    var generating = false
    var uncertain = false
    var queryingStatus = false
    var statusQueryResult: String?
    private(set) var recoverableMessageID: String?
    // Inbox viewers never settle requests or mutate a run until explicitly continued.
    var inboxResult = false
    // Explicit continuation survives temporarily viewing the same session in Inbox.
    var inboxContinued = false
    var readOnlyState: ReadOnlyReason?
    var readOnlyReason: String? {
        get { readOnlyState?.localizedMessage }
        set {
            guard let newValue else {
                readOnlyState = nil
                return
            }
            if newValue == "此角色已被删除" || newValue == "此 profile 已被删除" || newValue == "This profile has been deleted" {
                readOnlyState = .profileDeleted
            } else {
                readOnlyState = .custom(newValue)
            }
        }
    }
    var error: String?
    var unread = false
    var loading = false
    var loadingEpoch: UUID?
    var receivedAfter: Double = 0
    var historyReadAfter: Double = 0
    @ObservationIgnored var executionGeneration: Int?
    var historyBacklog: [Message] = []
    var historyOffset = 0
    var hasOlder = false
    private var streamID: String?
    private var activityID: String?
    /// Streaming deltas are merged before they touch `messages`: a WebSocket burst
    /// arrives far faster than the transcript can redraw, and each committed delta
    /// re-renders the rows that follow it.
    private var pendingStream = ""
    private var pendingStreamFlush: Task<Void, Never>?
    private var lastStreamCommit = Date.distantPast
    private static let streamCommitInterval: TimeInterval = 0.1
    private var followUpStreams: [String: (stream: String?, activity: String?)] = [:]
    init(key: ConversationKey) { self.key = key }
    func snapshot(_ json: JSON, history: [Message]? = nil) {
        commitPendingStream()
        let previousMessages = messages
        let wasUncertain = uncertain
        runtimeID = json["session_id"].string
        receivedAfter = json["_responseOrdinal"].number
        noteExecutionGeneration(json["execution_generation"].int)
        // A metadata-only resume must not erase the visible transcript. Its inflight
        // snapshot replaces the previous partial assistant rather than appending it twice.
        messages = history ?? (json["messages_omitted"].bool
            ? previousMessages.filter { $0.id != streamID || json["inflight"]["assistant"].string.isEmpty }
            : Message.visibleHistory(json["messages"].array))
        approvals = []; streamID = nil
        generating = json["running"].bool || json["inflight"]["streaming"].bool
        uncertain = false; readOnlyState = nil; recoverableMessageID = nil
        let inflight = json["inflight"]
        let corrections = inflight["corrections"].array.map(\.string).filter { !$0.isEmpty }
        // Local optimistic corrections must follow the restored assistant checkpoint.
        let localCorrections = messages.filter { $0.role == "user" && $0.deliveryStatus != nil && corrections.contains($0.text) }
        let localIDs = Set(localCorrections.map(\.id))
        messages.removeAll { localIDs.contains($0.id) }
        let hasOriginal = corrections.isEmpty ? messages.last?.text == inflight["user"].string
            : messages.contains { $0.role == "user" && $0.text == inflight["user"].string }
        if !inflight["user"].string.isEmpty, !hasOriginal {
            messages.append(Message(role: "user", text: inflight["user"].string))
        }
        if !inflight["assistant"].string.isEmpty { appendStream(inflight["assistant"].string) }
        var remainingLocal = localCorrections
        for text in corrections {
            if let index = remainingLocal.firstIndex(where: { $0.text == text }) {
                messages.append(remainingLocal.remove(at: index))
            } else if !messages.contains(where: { $0.role == "user" && $0.text == text }) {
                messages.append(Message(role: "user", text: text))
            }
        }
        if !corrections.isEmpty { streamID = nil }
        for prompt in json["prompts"].array where prompt["kind"].string == "approval" {
            let promptID = prompt["prompt_id"].string
            guard !promptID.isEmpty else { continue }
            appendApprovalIfMissing(Approval(id: promptID, params: prompt))
        }
        let liveApprovals = Set(approvals.map(\.id))
        submittingApprovals.formIntersection(liveApprovals)
        approvalErrors = approvalErrors.filter { liveApprovals.contains($0.key) }
        // Each list is authoritative only for its own transport. Metadata-only snapshots omit them.
        var replayed = clarifyRequests.filter {
            json[$0.promptGeneration == nil ? "open_requests" : "prompts"] == .null
        }
        let batches = json["open_requests"].array.filter { $0["method"].string == "clarify" }.compactMap(ClarifyRequest.init)
        let prompts = json["prompts"].array.filter { $0["kind"].string == "clarify" }.compactMap {
            ClarifyRequest(prompt: $0, generation: json["execution_generation"].int)
        }
        for request in batches + prompts where !replayed.contains(where: { $0.id == request.id }) {
            if let staged = clarifyRequests.first(where: { $0.id == request.id && $0.promptGeneration == request.promptGeneration }),
               staged.questions == request.questions {
                replayed.append(request.mergingStaged(staged))
            } else {
                replayed.append(request)
            }
        }
        clarifyRequests = replayed
        let liveClarify = Set(clarifyRequests.map(\.id))
        submittingClarify.formIntersection(liveClarify)
        clarifyErrors = clarifyErrors.filter { liveClarify.contains($0.key) }
        var replayedSecrets: [SecretRequest] = []
        for frame in json["open_requests"].array where frame["method"].string == "secret" {
            guard let replayed = SecretRequest(frame),
                  !replayedSecrets.contains(where: { $0.id == replayed.id }) else { continue }
            replayedSecrets.append(replayed)
        }
        if json["open_requests"] == .null { replayedSecrets = secretRequests }
        secretRequests = replayedSecrets
        let liveSecrets = Set(secretRequests.map(\.id))
        submittingSecrets.formIntersection(liveSecrets)
        secretErrors = secretErrors.filter { liveSecrets.contains($0.key) }
        var replayedSudo: [SudoRequest] = []
        for frame in json["open_requests"].array where frame["method"].string == "sudo" {
            guard let replayed = SudoRequest(frame),
                  !replayedSudo.contains(where: { $0.id == replayed.id }) else { continue }
            replayedSudo.append(replayed)
        }
        if json["open_requests"] == .null { replayedSudo = sudoRequests }
        sudoRequests = replayedSudo
        let liveSudo = Set(sudoRequests.map(\.id))
        submittingSudo.formIntersection(liveSudo)
        sudoErrors = sudoErrors.filter { liveSudo.contains($0.key) }
        error = inflight["error"].string.isEmpty ? nil : inflight["error"].string
        if wasUncertain, let sent = previousMessages.last(where: { $0.role == "user" }), !messages.contains(where: { $0.role == "user" && $0.text == sent.text }) {
            messages = previousMessages
            uncertain = true
            if !generating, history != nil {
                recoverableMessageID = sent.id
                error = L10n.tr(
                    "服务端当前未在生成，但历史中未找到上次消息。可取回到输入框，检查后手动发送。",
                    "The server is not currently generating, and your last message wasn't found in history. You can restore it to the composer to review and resend."
                )
            } else if generating {
                error = L10n.tr(
                    "服务端仍在生成，上次消息尚未确认。请等待回复完成后再查询。",
                    "The server is still generating and your last message is unconfirmed. Please wait for the reply to finish before checking again."
                )
            } else {
                error = L10n.tr(
                    "未能读取服务端历史，暂时无法确认上次消息。请稍后重新查询。",
                    "Could not load server history to confirm your last message. Please check again later."
                )
            }
        }
        restoreSentContent(from: previousMessages)
        historyBacklog = Array(storedMessages.dropLast(100)); storedMessages = Array(storedMessages.suffix(100))
        let liveMessageIDs = Set(storedMessages.map(\.id)).union(historyBacklog.map(\.id))
        deliveryStatuses = deliveryStatuses.filter { liveMessageIDs.contains($0.key) }
        // History responses can replace local UUIDs with server row IDs.
        // Keep locally observed tool groups attached to the same transcript message.
        for index in toolActivities.indices {
            guard let anchor = toolActivities[index].afterMessageID,
                  !storedMessages.contains(where: { $0.id == anchor }),
                  let previous = previousMessages.first(where: { $0.id == anchor }),
                  let restored = storedMessages.last(where: { $0.role == previous.role && $0.text == previous.text }) else { continue }
            toolActivities[index].afterMessageID = restored.id
        }
        if !generating { activityID = nil }
    }
    private func restoreSentContent(from previous: [Message]) {
        let previousUsers = previous.filter { $0.role == "user" }
        let sent = previousUsers.filter { $0.sentContent != nil }
        guard !sent.isEmpty else { return }
        let byID = Dictionary(grouping: sent, by: \.id)
        let promptKey: (Message) -> String = { SentMessageContent.withoutImagePlaceholders($0.text) }
        let byText = Dictionary(grouping: previousUsers, by: promptKey)
        let restoredByText = Dictionary(grouping: storedMessages.filter { $0.role == "user" }, by: promptKey)
        let restoredIDs = Set(storedMessages.map(\.id))
        for index in storedMessages.indices where storedMessages[index].role == "user" && storedMessages[index].sentContent == nil {
            let message = storedMessages[index]
            let prompt = promptKey(message)
            if let sameRow = byID[message.id]?.first(where: { promptKey($0) == prompt }) {
                storedMessages[index].sentContent = sameRow.sentContent
            } else if let matches = byText[prompt], matches.count == 1,
                      restoredByText[prompt]?.count == 1, !restoredIDs.contains(matches[0].id) {
                // The first history response replaces the optimistic ID. Identical prompts
                // can carry different images, so ambiguous matches use the filename card.
                storedMessages[index].sentContent = matches[0].sentContent
            }
        }
    }
    func recoverUnconfirmedMessage() -> String? {
        commitPendingStream()
        guard uncertain, !generating, !loading, !queryingStatus,
              let id = recoverableMessageID,
              let index = storedMessages.firstIndex(where: { $0.id == id }) else { return nil }
        deliveryStatuses[id] = .recalledToComposer
        let text = storedMessages[index].text
        recoverableMessageID = nil; uncertain = false; error = nil; statusQueryResult = nil
        return text
    }
    func appendStream(_ text: String) {
        if let streamID, let i = storedMessages.firstIndex(where: { $0.id == streamID }) { storedMessages[i].text += text }
        else { let message = Message(role: "assistant", text: text); streamID = message.id; storedMessages.append(message) }
    }
    /// Receives one `message.delta`. The first delta of a burst is committed at once
    /// so a slow reply still paints immediately; deltas that follow within
    /// `streamCommitInterval` are buffered and committed together.
    private func receiveDelta(_ text: String) {
        guard !text.isEmpty else { return }
        pendingStream += text
        guard pendingStreamFlush == nil else { return }
        let remaining = Self.streamCommitInterval - Date().timeIntervalSince(lastStreamCommit)
        if remaining <= 0 {
            commitPendingStream()
        } else {
            pendingStreamFlush = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.commitPendingStream()
            }
        }
    }
    /// Commits buffered deltas before handled event boundaries so text keeps its
    /// order and the tail of a reply is not dropped.
    func commitPendingStream() {
        pendingStreamFlush?.cancel()
        pendingStreamFlush = nil
        guard !pendingStream.isEmpty else { return }
        let text = pendingStream
        pendingStream = ""
        lastStreamCommit = Date()
        appendStream(text)
    }
    func noteExecutionGeneration(_ generation: Int?) {
        if let generation { executionGeneration = generation }
    }
    func begin(_ text: String, sentContent: SentMessageContent? = nil) {
        commitPendingStream()
        streamID = nil; activityID = nil; error = nil; generating = true; unread = false
        var message = Message(role: "user", text: text)
        message.sentContent = sentContent
        storedMessages.append(message)
        lastSubmittedMessageID = message.id
    }
    func appendFollowUp(_ text: String, splitReply: Bool) -> String {
        commitPendingStream()
        let previous = (stream: streamID, activity: activityID)
        if splitReply { streamID = nil; activityID = nil }
        error = nil
        let message = Message(role: "user", text: text)
        followUpStreams[message.id] = previous
        deliveryStatuses[message.id] = .submitting
        storedMessages.append(message)
        lastSubmittedMessageID = message.id
        return message.id
    }
    func setDelivery(_ id: String, _ status: DeliveryStatus?, preserveReply: Bool = false) {
        commitPendingStream()
        if let previous = followUpStreams.removeValue(forKey: id), preserveReply, generating, streamID == nil {
            streamID = previous.stream; activityID = previous.activity
        }
        guard storedMessages.contains(where: { $0.id == id }) else { return }
        if let status {
            deliveryStatuses[id] = status
        } else {
            deliveryStatuses.removeValue(forKey: id)
        }
    }
    func setDelivery(_ id: String, _ status: String?, preserveReply: Bool = false) {
        setDelivery(id, status.map(DeliveryStatus.init(rawStatus:)), preserveReply: preserveReply)
    }
    func moveFollowUpToEnd(_ id: String) {
        commitPendingStream()
        guard let index = storedMessages.firstIndex(where: { $0.id == id }) else { return }
        let message = storedMessages.remove(at: index); storedMessages.append(message)
    }
    func apply(type: String, payload: JSON, visible: Bool) {
        // Flush at handled event boundaries so buffered text keeps its order.
        // Unknown events have no effect and must not defeat coalescing.
        switch type {
        case "message.start", "message.interim", "message.complete", "error", "tool.start", "tool.complete", "request.cancel":
            commitPendingStream()
        default:
            break
        }
        switch type {
        case "message.start": generating = true
        case "message.delta": receiveDelta(payload["text"].string)
        case "message.interim":
            if !payload["already_streamed"].bool { appendStream(payload["text"].string) }; streamID = nil
        case "message.complete":
            let text = payload["text"].string
            if !text.isEmpty && !payload["response_reused"].bool {
                if let streamID, let i = storedMessages.firstIndex(where: { $0.id == streamID }) { storedMessages[i].text = text }
                else if storedMessages.last?.role != "assistant" || storedMessages.last?.text != text {
                    storedMessages.append(Message(role: "assistant", text: text))
                }
            }
            streamID = nil; activityID = nil; generating = false; uncertain = false; unread = !visible
            approvals = []; submittingApprovals = []; approvalErrors = [:]; clarifyRequests = []; submittingClarify = []; clarifyErrors = [:]; secretRequests = []; submittingSecrets = []; secretErrors = [:]; sudoRequests = []; submittingSudo = []; sudoErrors = [:]; error = payload["error"].string.isEmpty ? nil : payload["error"].string
        case "error": error = payload["message"].string; generating = false
        case "tool.start":
            let id = payload["tool_id"].string
            if !toolActivities.contains(where: { $0.tools.contains(where: { $0.id == id }) }) {
                if activityID == nil {
                    let activity = ToolActivity(id: UUID().uuidString, afterMessageID: storedMessages.last?.id, tools: [])
                    activityID = activity.id
                    toolActivities.append(activity)
                }
                if let index = toolActivities.firstIndex(where: { $0.id == activityID }) {
                    toolActivities[index].tools.append(ToolCall(id: id, name: payload["name"].string, args: payload["args"]))
                }
                // Text after tool execution belongs below the activity, even if
                // the server did not emit an interim message boundary.
                streamID = nil
            }
        case "tool.complete":
            for index in toolActivities.indices {
                if let toolIndex = toolActivities[index].tools.firstIndex(where: { $0.id == payload["tool_id"].string }) {
                    toolActivities[index].tools[toolIndex].complete = true
                    toolActivities[index].tools[toolIndex].appendResult(payload["result"])
                    break
                }
            }
        case "clarify.request":
            guard let request = ClarifyRequest(prompt: payload, generation: executionGeneration),
                  !clarifyRequests.contains(where: { $0.id == request.id }) else { break }
            clarifyRequests.append(request)
        case "clarify.settled":
            let id = payload["prompt_id"].string
            guard let index = clarifyRequests.firstIndex(where: { $0.id == id && $0.promptGeneration != nil }),
                  payload["execution_generation"].int == nil || payload["execution_generation"].int == clarifyRequests[index].promptGeneration else { break }
            clarifyRequests.remove(at: index)
            submittingClarify.remove(id)
            clarifyErrors.removeValue(forKey: id)
        case "approval.request":
            let promptID = payload["prompt_id"].string
            guard !promptID.isEmpty else { break }
            noteExecutionGeneration(payload["execution_generation"].int)
            appendApprovalIfMissing(Approval(id: promptID, params: payload))
        case "approval.settled":
            removeApprovals(matching: [payload["prompt_id"].string])
        case "approval.cancelled":
            let ids = payload["request_ids"].array.map(\.string).filter { !$0.isEmpty }
            if !ids.isEmpty {
                removeApprovals(matching: ids)
            } else if payload["cancelled_count"].number > 0 {
                approvals = []
                submittingApprovals = []
                approvalErrors = [:]
            }
        case "request.cancel":
            // The server withdraws one open request (`payload={id, method, reason}`); match on the id
            // so cancelling one card never tears down another.
            let id = payload["id"].string
            clarifyRequests.removeAll { $0.id == id }
            submittingClarify.remove(id)
            clarifyErrors.removeValue(forKey: id)
            secretRequests.removeAll { $0.id == id }
            submittingSecrets.remove(id)
            secretErrors.removeValue(forKey: id)
            sudoRequests.removeAll { $0.id == id }
            submittingSudo.remove(id)
            sudoErrors.removeValue(forKey: id)
        default: break
        }
    }

    func appendApprovalIfMissing(_ approval: Approval) {
        guard !approval.id.isEmpty else { return }
        let keys = [approval.id, approval.promptID].filter { !$0.isEmpty }
        guard !approvals.contains(where: { existing in keys.contains(where: { existing.matches(identifier: $0) }) }) else { return }
        approvals.append(approval)
    }

    private func removeApprovals(matching identifiers: [String]) {
        let valid = identifiers.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }
        let removedIDs = approvals.filter { approval in valid.contains(where: { approval.matches(identifier: $0) }) }.map(\.id)
        guard !removedIDs.isEmpty else { return }
        let removedSet = Set(removedIDs)
        approvals.removeAll { removedSet.contains($0.id) }
        submittingApprovals.subtract(removedSet)
        approvalErrors = approvalErrors.filter { !removedSet.contains($0.key) }
    }
}
