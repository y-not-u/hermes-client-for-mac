import Foundation
import Observation

/// Concrete display language resolved from the user's preference or system locale.
enum ResolvedLanguage: String, Equatable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"

    var locale: Locale {
        Locale(identifier: rawValue)
    }
}

/// User-selectable application language preference.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    static let storageKey = "app.language"

    var id: String { rawValue }

    func resolve(preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedLanguage {
        switch self {
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        case .system:
            if let first = preferredLanguages.first?.lowercased(), first.hasPrefix("zh") {
                return .zhHans
            }
            return .en
        }
    }

    var displayName: String {
        switch self {
        case .system:
            return L10n.tr("跟随系统", "Follow System")
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

/// Process-wide observable language store.
///
/// SwiftUI views reading `L10n` on the main thread automatically register an
/// Observation dependency on `resolved`, so switching languages updates every
/// visible window, menu, and control immediately without recreating view state.
/// Non-main-actor services read the lock-protected mirror safely without actor hops.
@Observable
final class AppLanguageStore: @unchecked Sendable {
    static let shared = AppLanguageStore()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var mirror: ResolvedLanguage
    @ObservationIgnored private var overrideLanguage: ResolvedLanguage?
    @ObservationIgnored private var localeObserver: NSObjectProtocol?

    var selection: AppLanguage {
        didSet {
            guard selection != oldValue else { return }
            defaults.set(selection.rawValue, forKey: AppLanguage.storageKey)
            syncResolved()
        }
    }

    private(set) var resolved: ResolvedLanguage

    var locale: Locale {
        resolved.locale
    }

    init(defaults: UserDefaults = .standard, preferredLanguages: [String]? = nil) {
        self.defaults = defaults
        let stored = defaults.string(forKey: AppLanguage.storageKey)
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        let initial = stored.resolve(preferredLanguages: preferredLanguages ?? Locale.preferredLanguages)
        self.selection = stored
        self.resolved = initial
        self.mirror = initial

        if preferredLanguages == nil {
            localeObserver = NotificationCenter.default.addObserver(
                forName: NSLocale.currentLocaleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncResolved()
            }
        }
    }

    deinit {
        if let localeObserver {
            NotificationCenter.default.removeObserver(localeObserver)
        }
    }

    func refreshFromSystem(preferredLanguages: [String] = Locale.preferredLanguages) {
        syncResolved(preferredLanguages: preferredLanguages)
    }

    var currentLanguage: ResolvedLanguage {
        if Thread.isMainThread {
            if let forced = lock.withLock({ overrideLanguage }) {
                return forced
            }
            return resolved
        }
        return lock.withLock { overrideLanguage ?? mirror }
    }

    func withOverride<T>(_ language: ResolvedLanguage, perform: () throws -> T) rethrows -> T {
        let previous = lock.withLock { () -> ResolvedLanguage? in
            let old = overrideLanguage
            overrideLanguage = language
            return old
        }
        defer {
            lock.withLock {
                overrideLanguage = previous
            }
        }
        return try perform()
    }

    func withOverride<T>(_ language: ResolvedLanguage, perform: () async throws -> T) async rethrows -> T {
        let previous = lock.withLock { () -> ResolvedLanguage? in
            let old = overrideLanguage
            overrideLanguage = language
            return old
        }
        defer {
            lock.withLock {
                overrideLanguage = previous
            }
        }
        return try await perform()
    }

    private func syncResolved(preferredLanguages: [String] = Locale.preferredLanguages) {
        let next = selection.resolve(preferredLanguages: preferredLanguages)
        lock.withLock {
            mirror = next
        }
        if resolved != next {
            resolved = next
        }
    }
}

/// Lightweight bilingual localization helper.
enum L10n {
    static var language: ResolvedLanguage {
        AppLanguageStore.shared.currentLanguage
    }

    static var locale: Locale {
        language.locale
    }

    static var isChinese: Bool {
        language == .zhHans
    }

    @inline(__always)
    static func tr(_ zh: String, _ en: String) -> String {
        language == .zhHans ? zh : en
    }

    static func withLanguage<T>(_ language: ResolvedLanguage, perform: () throws -> T) rethrows -> T {
        try AppLanguageStore.shared.withOverride(language, perform: perform)
    }

    static func withLanguage<T>(_ language: ResolvedLanguage, perform: () async throws -> T) async rethrows -> T {
        try await AppLanguageStore.shared.withOverride(language, perform: perform)
    }
}
