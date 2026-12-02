import Foundation
import Observation
import OSLog

struct InboxItem: Identifiable, Equatable {
    let id: String
    let jobID: String
    let jobName: String
    let deliveredAt: Date
    let preview: String
    var unread: Bool
    let running: Bool

    init(_ json: JSON) {
        id = json["session_id"].string
        jobID = json["job_id"].string
        jobName = json["job_name"].string
        deliveredAt = Date(timeIntervalSince1970: json["delivered_at"].number)
        preview = json["preview"].string
        unread = json["unread"].bool
        running = json["running"].bool
    }
}

/// Only the active service/profile's newest 200 results are retained.
@MainActor @Observable final class InboxStore {
    private let logger = Logger(subsystem: "com.hermes.mac", category: "Inbox")
    private(set) var items: [InboxItem] = []
    private(set) var available = false
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var error: String?
    private(set) var writing: Set<String> = []
    var unreadCount: Int { items.filter(\.unread).count }
    private var scope = ""
    private var epoch = UUID()
    private var client: (any HermesRPCExecuting)?
    private var profile = ""
    private var online = false
    private var inFlight = false
    private var followup = false
    private var eventTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var eventsAvailable = false
    // Keep completed writes across older lists; a list started after acknowledgement
    // is authoritative, including read changes made by another client.
    private var pending: [String: Bool] = [:]
    private var writeRevision = 0

    func configure(service: String, profile: String, client: (any HermesRPCExecuting)?, connected: Bool, changeEvents: Bool = false) {
        let next = service + "\u{0}" + profile
        let changed = scope != next
        epoch = UUID()
        eventTask?.cancel(); eventTask = nil
        pollTask?.cancel(); pollTask = nil
        scope = next; self.profile = profile; self.client = client; online = connected
        inFlight = false; followup = false; loading = false; writing = []
        // An interrupted write has an unknown outcome. The next list is authoritative.
        pending = [:]; writeRevision = 0; eventsAvailable = changeEvents
        if changed { items = []; available = false; loaded = false; error = nil }
        guard connected, client != nil, !profile.isEmpty else { return }
        let origin = epoch
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self, self.epoch == origin else { return }
                if !self.eventsAvailable { await self.refresh() }
            }
        }
    }

    func setChangeEvents(_ enabled: Bool) { eventsAvailable = enabled }

    func sessionsChanged(profile owner: String = "") {
        guard online, owner.isEmpty || owner == profile else { return }
        guard eventTask == nil else { return }
        let origin = epoch
        eventTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard let self, self.epoch == origin else { return }
            self.eventTask = nil
            await self.refresh()
        }
    }

    func refresh() async {
        guard online, let client, !profile.isEmpty else { return }
        if inFlight { followup = true; return }
        let origin = epoch
        inFlight = true; loading = true
        defer { if epoch == origin { inFlight = false; loading = false } }
        repeat {
            followup = false
            let revision = writeRevision
            do {
                logger.notice("inbox.list started")
                let response = try await client.execute(.inboxList(profile: profile))
                logger.notice("inbox.list completed, items=\(response["items"].array.count)")
                guard epoch == origin, !Task.isCancelled else { return }
                var seen: Set<String> = []
                items = response["items"].array.prefix(200).map(InboxItem.init).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }.map { item in
                    var item = item
                    if let unread = pending[item.id] {
                        if !writing.contains(item.id), revision == writeRevision {
                            pending.removeValue(forKey: item.id)
                        } else {
                            item.unread = unread
                        }
                    }
                    return item
                }
                let live = Set(items.map(\.id))
                pending = pending.filter { live.contains($0.key) || writing.contains($0.key) }
                available = true; loaded = true; error = nil
            } catch {
                logger.notice("inbox.list failed, rpcCode=\((error as? ClientError)?.rpcCode ?? 0)")
                guard epoch == origin, !Task.isCancelled else { return }
                if (error as? ClientError)?.rpcCode == -32601 {
                    available = false; loaded = true; items = []; pending = [:]
                    self.error = L10n.tr("当前连接未识别 inbox.list（-32601）：\(error.localizedDescription)", "This connection did not recognize inbox.list (-32601): \(error.localizedDescription)")
                } else {
                    // Only an explicit method-not-found response hides the entry.
                    // Keep initial transient failures reachable through Retry.
                    available = true
                    self.error = error.localizedDescription
                }
            }
        } while followup && epoch == origin && !Task.isCancelled
    }

    func markRead(_ id: String, read: Bool = true) async {
        guard online, let client, !writing.contains(id), let item = items.first(where: { $0.id == id }), item.unread == read else { return }
        let origin = epoch
        writing.insert(id); pending[id] = !read; writeRevision += 1
        paint(id, unread: !read)
        defer { if epoch == origin { writing.remove(id) } }
        do {
            let response = try await client.execute(.inboxRead(profile: profile, sessionID: id, read: read))
            guard epoch == origin else { return }
            guard response["session_id"].string == id, case .bool(let unread) = response["unread"] else {
                throw ClientError(message: L10n.tr("收件箱已读状态响应无效", "Invalid inbox read-state response"))
            }
            pending[id] = unread; paint(id, unread: unread); writeRevision += 1
        } catch {
            guard epoch == origin else { return }
            pending.removeValue(forKey: id); writeRevision += 1
            paint(id, unread: item.unread)
            // Read-state support must not erase a successfully loaded list.
            self.error = error.localizedDescription
        }
    }

    private func paint(_ id: String, unread: Bool) {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].unread = unread }
    }
}
