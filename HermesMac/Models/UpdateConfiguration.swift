import Foundation

struct UpdateConfiguration {
    private let bundleVersion: String?
    let build: String
    let supportsUpdates: Bool

    var version: String {
        bundleVersion ?? L10n.tr("开发版", "Dev")
    }

    init(bundleIdentifier: String?, info: [String: Any]) {
        bundleVersion = info["CFBundleShortVersionString"] as? String
        build = info["CFBundleVersion"] as? String ?? ""
        let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:))
        let key = (info["SUPublicEDKey"] as? String).flatMap { Data(base64Encoded: $0) }
        supportsUpdates = bundleIdentifier == "com.hermes.mac"
            && feed?.scheme == "https" && feed?.host != nil
            && key?.count == 32 && !build.isEmpty
    }

    var displayVersion: String { build.isEmpty ? version : "\(version) (\(build))" }
}
