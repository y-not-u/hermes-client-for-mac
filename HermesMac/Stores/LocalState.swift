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
@MainActor @Observable final class LocalState {
    private let defaults: UserDefaults
    private var services: [String: ServiceState] = [:]
    @ObservationIgnored private var draftsByService: [String: [String: String]] = [:]
    @ObservationIgnored private var loadedMetadataServices: Set<String> = []
    @ObservationIgnored private var loadedDraftServices: Set<String> = []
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

    func state(_ service: String) -> ServiceState {
        var value = loadMetadataIfNeeded(service)
        value.drafts = loadDraftsIfNeeded(service)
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

    func update(_ service: String, _ change: (inout ServiceState) -> Void) {
        let oldMetadata = loadMetadataIfNeeded(service)
        let oldDrafts = loadDraftsIfNeeded(service)
        var old = oldMetadata
        old.drafts = oldDrafts
        var value = old
        change(&value)
        guard value != old else { return }
        let prefix = Self.storageKey(service)
        var metadata = value
        metadata.drafts = [:]
        if metadata != oldMetadata {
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
