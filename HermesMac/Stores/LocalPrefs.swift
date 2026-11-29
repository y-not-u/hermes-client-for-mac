import Foundation

/// Process-wide layout preferences: window frame, session-list width, the
/// chat/computer split, and whether the computer pane is open. These are
/// global (not per-service), stored directly in UserDefaults.
@MainActor enum LocalPrefs {
    static let windowFrameKey = "layout.windowFrame"
    static let sessionListWidthKey = "layout.sessionListWidth"
    static let chatSplitFractionKey = "layout.chatSplitFraction"
    static let botScreenOpenKey = "layout.botScreenOpen"

    static var windowFrame: CGRect? {
        get {
            guard let data = UserDefaults.standard.data(forKey: windowFrameKey) else { return nil }
            return decode(data)
        }
        set {
            guard let newValue, let data = try? encode(newValue) else {
                UserDefaults.standard.removeObject(forKey: windowFrameKey)
                return
            }
            UserDefaults.standard.set(data, forKey: windowFrameKey)
        }
    }

    static var sessionListWidth: CGFloat? {
        get { sessionListWidth(in: .standard) }
        set { setSessionListWidth(newValue, in: .standard) }
    }

    static func sessionListWidth(in defaults: UserDefaults) -> CGFloat? {
        guard let value = defaults.object(forKey: sessionListWidthKey) as? Double,
              value.isFinite, value > 0 else { return nil }
        return CGFloat(value)
    }

    static func setSessionListWidth(_ newValue: CGFloat?, in defaults: UserDefaults) {
        if let newValue, newValue.isFinite, newValue > 0 {
            defaults.set(Double(newValue), forKey: sessionListWidthKey)
        } else {
            defaults.removeObject(forKey: sessionListWidthKey)
        }
    }

    static var chatSplitFraction: CGFloat? {
        get { chatSplitFraction(in: .standard) }
        set { setChatSplitFraction(newValue, in: .standard) }
    }

    static func chatSplitFraction(in defaults: UserDefaults) -> CGFloat? {
        guard let value = defaults.object(forKey: chatSplitFractionKey) as? Double,
              value.isFinite, (0...1).contains(value) else { return nil }
        return CGFloat(value)
    }

    static func setChatSplitFraction(_ newValue: CGFloat?, in defaults: UserDefaults) {
        if let newValue, newValue.isFinite {
            defaults.set(min(1, max(0, Double(newValue))), forKey: chatSplitFractionKey)
        } else {
            defaults.removeObject(forKey: chatSplitFractionKey)
        }
    }

    static var botScreenOpen: Bool {
        get { UserDefaults.standard.bool(forKey: botScreenOpenKey) }
        set { UserDefaults.standard.set(newValue, forKey: botScreenOpenKey) }
    }

    // CGRect has no direct UserDefaults bridging on this deployment target.
    private static func encode(_ rect: CGRect) throws -> Data {
        var value = rect
        return withUnsafeBytes(of: &value) { Data($0) }
    }

    private static func decode(_ data: Data) -> CGRect? {
        guard data.count == MemoryLayout<CGRect>.size else { return nil }
        return data.withUnsafeBytes { $0.load(as: CGRect.self) }
    }
}
