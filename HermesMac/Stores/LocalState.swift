import Foundation
import Observation
struct ServiceState: Codable, Equatable {
    var profileOrder: [String] = []
    var selectedProfile = ""
    var lastSession: [String: String] = [:]
    var drafts: [String: String] = [:]
    // Optional so metadata written before pinning was introduced still decodes.
    var pinnedSessions: [String: [SessionSummary]]?
    // Optional so metadata written before custom icons was introduced still decodes.
    var profileIcons: [String: String]?
}
private struct LegacyLastSessionMetadata: Decodable {
    var lastSession: [String: String]?
}
@MainActor @Observable final class LocalState {
    private let defaults: UserDefaults
    private var services: [String: ServiceState] = [:]
    @ObservationIgnored private var draftsByService: [String: [String: String]] = [:]
    @ObservationIgnored private var lastSessionsByService: [String: [String: String]] = [:]
    @ObservationIgnored private var legacyLastSessionProfilesByService: [String: Set<String>] = [:]
    @ObservationIgnored private var loadedMetadataServices: Set<String> = []
    @ObservationIgnored private var loadedDraftServices: Set<String> = []
    @ObservationIgnored private var loadedLastSessionServices: Set<String> = []
    private static let storagePrefix = "serviceState.v2."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Migrate the old aggregate once, preserving every service and draft.
        if let data = defaults.data(forKey: "serviceState"),
           let legacy = try? JSONDecoder().decode([String: ServiceState].self, from: data) {
            for (service, value) in legacy {
                update(service) { $0 = value }
            }
            defaults.removeObject(forKey: "serviceState")
        }
    }

    private static func storageKey(_ service: String) -> String {
        storagePrefix + Data(service.utf8).base64EncodedString() + "."
    }

    var address: String {
        get { defaults.string(forKey: "serviceAddress") ?? "http://127.0.0.1:9119" }
        set { defaults.set(newValue, forKey: "serviceAddress") }
    }
    private func loadMetadataIfNeeded(_ service: String) -> ServiceState {
        if !loadedMetadataServices.contains(service) {
            let prefix = Self.storageKey(service)
            var metadata = defaults.data(forKey: prefix + "metadata")
                .flatMap { try? JSONDecoder().decode(ServiceState.self, from: $0) } ?? ServiceState()
            metadata.drafts = [:]
            metadata.lastSession = [:]
            services[service] = metadata
            loadedMetadataServices.insert(service)
        }
        return services[service] ?? ServiceState()
    }

    private func loadDraftsIfNeeded(_ service: String) -> [String: String] {
        if loadedDraftServices.contains(service) {
            return draftsByService[service] ?? [:]
        }
        let prefix = Self.storageKey(service)
        let draftPrefix = prefix + "draft."
        var drafts: [String: String] = [:]
        for (key, text) in defaults.dictionaryRepresentation() where key.hasPrefix(draftPrefix) {
            guard let text = text as? String,
                  let data = Data(base64Encoded: String(key.dropFirst(draftPrefix.count))),
                  let draftKey = String(data: data, encoding: .utf8) else { continue }
            drafts[draftKey] = text
        }
        draftsByService[service] = drafts
        loadedDraftServices.insert(service)
        return drafts
    }

    private func loadLastSessionsIfNeeded(_ service: String) -> [String: String] {
        if loadedLastSessionServices.contains(service) {
            return lastSessionsByService[service] ?? [:]
        }
        let prefix = Self.storageKey(service)
        let sessionPrefix = prefix + "lastSession."
        var sessions: [String: String] = [:]
        var clearedProfiles: Set<String> = []
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(sessionPrefix) {
            guard let data = Data(base64Encoded: String(key.dropFirst(sessionPrefix.count))),
                  let profile = String(data: data, encoding: .utf8) else { continue }
            if let sessionID = value as? String {
                sessions[profile] = sessionID
            } else if (value as? Bool) == false {
                clearedProfiles.insert(profile)
            }
        }
        if let data = defaults.data(forKey: prefix + "metadata"),
           let legacy = try? JSONDecoder().decode(LegacyLastSessionMetadata.self, from: data),
           let legacySessions = legacy.lastSession, !legacySessions.isEmpty {
            legacyLastSessionProfilesByService[service] = Set(legacySessions.keys)
            for (profile, sessionID) in legacySessions where sessions[profile] == nil && !clearedProfiles.contains(profile) {
                sessions[profile] = sessionID
            }
        }
        lastSessionsByService[service] = sessions
        loadedLastSessionServices.insert(service)
        return sessions
    }

    func state(_ service: String) -> ServiceState {
        var value = loadMetadataIfNeeded(service)
        value.drafts = loadDraftsIfNeeded(service)
        value.lastSession = loadLastSessionsIfNeeded(service)
        return value
    }

    func draft(for key: String, service: String) -> String {
        loadDraftsIfNeeded(service)[key] ?? ""
    }

    /// Hot path for keystrokes: avoid touching observed metadata or copying/diffing other drafts.
    func setDraft(_ text: String, for key: String, service: String) {
        var drafts = loadDraftsIfNeeded(service)
        guard drafts[key] != text else { return }
        drafts[key] = text
        draftsByService[service] = drafts
        defaults.set(text, forKey: Self.storageKey(service) + "draft." + Data(key.utf8).base64EncodedString())
    }

    func lastSession(for profile: String, service: String) -> String? {
        loadLastSessionsIfNeeded(service)[profile]
    }

    /// Hot path for session switches: avoid touching observed metadata or re-encoding unrelated state.
    func setLastSession(_ sessionID: String?, for profile: String, service: String) {
        var sessions = loadLastSessionsIfNeeded(service)
        guard sessions[profile] != sessionID else { return }
        if let sessionID {
            sessions[profile] = sessionID
        } else {
            sessions.removeValue(forKey: profile)
        }
        lastSessionsByService[service] = sessions
        let storageKey = Self.storageKey(service) + "lastSession." + Data(profile.utf8).base64EncodedString()
        if let sessionID {
            defaults.set(sessionID, forKey: storageKey)
        } else if legacyLastSessionProfilesByService[service]?.contains(profile) == true {
            defaults.set(false as Any, forKey: storageKey)
        } else {
            defaults.removeObject(forKey: storageKey)
        }
    }

    func update(_ service: String, _ change: (inout ServiceState) -> Void) {
        let oldMetadata = loadMetadataIfNeeded(service)
        let oldDrafts = loadDraftsIfNeeded(service)
        let oldLastSessions = loadLastSessionsIfNeeded(service)
        var old = oldMetadata
        old.drafts = oldDrafts
        old.lastSession = oldLastSessions
        var value = old
        change(&value)
        guard value != old else { return }
        let prefix = Self.storageKey(service)
        var metadata = value
        metadata.drafts = [:]
        metadata.lastSession = [:]
        let metadataChanged = metadata != oldMetadata
        if metadataChanged {
            services[service] = metadata
            if let data = try? JSONEncoder().encode(metadata) {
                defaults.set(data, forKey: prefix + "metadata")
            }
        }
        let newDrafts = value.drafts
        if newDrafts != oldDrafts {
            draftsByService[service] = newDrafts
            // Typing writes only the changed draft string, without encoding other drafts.
            for key in Set(oldDrafts.keys).union(newDrafts.keys) where oldDrafts[key] != newDrafts[key] {
                let storageKey = prefix + "draft." + Data(key.utf8).base64EncodedString()
                if let text = newDrafts[key] { defaults.set(text, forKey: storageKey) }
                else { defaults.removeObject(forKey: storageKey) }
            }
        }
        let newLastSessions = value.lastSession
        let legacyProfiles = metadataChanged ? (legacyLastSessionProfilesByService.removeValue(forKey: service) ?? []) : []
        if newLastSessions != oldLastSessions || !legacyProfiles.isEmpty {
            lastSessionsByService[service] = newLastSessions
            let changedProfiles = Set(oldLastSessions.keys).union(newLastSessions.keys).filter {
                oldLastSessions[$0] != newLastSessions[$0]
            }
            for profile in changedProfiles.union(legacyProfiles) {
                let storageKey = prefix + "lastSession." + Data(profile.utf8).base64EncodedString()
                if let sessionID = newLastSessions[profile] {
                    if defaults.string(forKey: storageKey) != sessionID {
                        defaults.set(sessionID, forKey: storageKey)
                    }
                } else if !metadataChanged, legacyLastSessionProfilesByService[service]?.contains(profile) == true {
                    defaults.set(false as Any, forKey: storageKey)
                } else if defaults.object(forKey: storageKey) != nil {
                    defaults.removeObject(forKey: storageKey)
                }
            }
        }
    }
    static func draftKey(profile: String, session: String?) -> String { profile + "\u{001f}" + (session ?? "new") }
}

/// Shared, durable typography preference for session lists, conversation content, and composing.
enum ChatTypography {
    static let key = "chatFontSize"
    static let defaultSize = 13.5
    static let range = 11.0...24.0

    static func size(_ value: Double) -> CGFloat {
        CGFloat(value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : defaultSize)
    }

    static func scaled(_ base: CGFloat, for value: Double) -> CGFloat {
        base * size(value) / CGFloat(defaultSize)
    }
}

/// Shared, durable display preference for markdown code blocks.
enum CodeBlockDisplay {
    static let wrapKey = "codeBlockWrapLines"
    static let defaultWrap = true
}
