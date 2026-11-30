import XCTest
import SwiftUI
import AppKit
@testable import HermesMac

@MainActor
final class LocalizationTests: XCTestCase {
    func testAppLanguageResolvesSystemPreferencesAndExplicitChoices() {
        XCTAssertEqual(AppLanguage.zhHans.resolve(preferredLanguages: ["en-US"]), .zhHans)
        XCTAssertEqual(AppLanguage.en.resolve(preferredLanguages: ["zh-Hans-CN"]), .en)
        XCTAssertEqual(AppLanguage.system.resolve(preferredLanguages: ["zh-Hans-CN", "en-US"]), .zhHans)
        XCTAssertEqual(AppLanguage.system.resolve(preferredLanguages: ["zh-Hant-TW"]), .zhHans)
        XCTAssertEqual(AppLanguage.system.resolve(preferredLanguages: ["en-US", "zh-Hans-CN"]), .en)
        XCTAssertEqual(AppLanguage.system.resolve(preferredLanguages: ["ja-JP"]), .en)
        XCTAssertEqual(AppLanguage.system.resolve(preferredLanguages: []), .en)
    }

    func testLanguageStorePersistsSelectionAndUpdatesResolvedLanguage() {
        let suiteName = "HermesMac-LanguageTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppLanguageStore(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertEqual(store.selection, .system)
        XCTAssertEqual(store.resolved, .en)
        XCTAssertEqual(store.locale.identifier, "en")

        store.selection = .zhHans
        XCTAssertEqual(store.resolved, .zhHans)
        XCTAssertEqual(store.locale.identifier, "zh-Hans")
        XCTAssertEqual(defaults.string(forKey: AppLanguage.storageKey), "zh-Hans")

        let restored = AppLanguageStore(defaults: defaults, preferredLanguages: ["en-US"])
        XCTAssertEqual(restored.selection, .zhHans)
        XCTAssertEqual(restored.resolved, .zhHans)

        restored.selection = .en
        XCTAssertEqual(restored.resolved, .en)
        XCTAssertEqual(defaults.string(forKey: AppLanguage.storageKey), "en")

        restored.selection = .system
        restored.refreshFromSystem(preferredLanguages: ["zh-Hans"])
        XCTAssertEqual(restored.resolved, .zhHans)
    }

    func testCoreViewsAndModelsSwitchBilingually() {
        L10n.withLanguage(.zhHans) {
            XCTAssertEqual(AppLanguage.system.displayName, "跟随系统")
            XCTAssertEqual(AppLanguage.zhHans.displayName, "简体中文")
            XCTAssertEqual(AppLanguage.en.displayName, "English")

            XCTAssertEqual(SettingsTab.connection.title, "服务连接")
            XCTAssertEqual(SettingsTab.model.title, "模型设置")
            XCTAssertEqual(SettingsTab.appearance.title, "偏好与显示")

            XCTAssertEqual(UpdateConfiguration(bundleIdentifier: nil, info: [:]).displayVersion, "开发版")
            XCTAssertEqual(SessionReplyStatus.answering.accessibilityValue, "回答中")
            XCTAssertEqual(SessionReplyStatus.awaitingApproval.accessibilityValue, "等待审批")

            XCTAssertEqual(EmojiCatalog.localizedCategory("表情"), "表情")
            XCTAssertEqual(EmojiCatalog.localizedCategory("动物与自然"), "动物与自然")
            XCTAssertEqual(EmojiCatalog.localizedCategory("符号"), "符号")
        }

        L10n.withLanguage(.en) {
            XCTAssertEqual(AppLanguage.system.displayName, "Follow System")
            XCTAssertEqual(AppLanguage.zhHans.displayName, "简体中文")
            XCTAssertEqual(AppLanguage.en.displayName, "English")

            XCTAssertEqual(SettingsTab.connection.title, "Connection")
            XCTAssertEqual(SettingsTab.model.title, "Models")
            XCTAssertEqual(SettingsTab.appearance.title, "Preferences")

            XCTAssertEqual(UpdateConfiguration(bundleIdentifier: nil, info: [:]).displayVersion, "Dev")
            XCTAssertEqual(SessionReplyStatus.answering.accessibilityValue, "Replying")
            XCTAssertEqual(SessionReplyStatus.awaitingApproval.accessibilityValue, "Awaiting Approval")

            XCTAssertEqual(EmojiCatalog.localizedCategory("表情"), "Smileys")
            XCTAssertEqual(EmojiCatalog.localizedCategory("人物"), "People")
            XCTAssertEqual(EmojiCatalog.localizedCategory("动物与自然"), "Animals & Nature")
            XCTAssertEqual(EmojiCatalog.localizedCategory("食物"), "Food & Drink")
            XCTAssertEqual(EmojiCatalog.localizedCategory("活动"), "Activities")
            XCTAssertEqual(EmojiCatalog.localizedCategory("旅行"), "Travel & Places")
            XCTAssertEqual(EmojiCatalog.localizedCategory("物品"), "Objects")
            XCTAssertEqual(EmojiCatalog.localizedCategory("符号"), "Symbols")
        }
    }

    func testStatefulStoreAndConversationStringsUpdateLiveAcrossLanguages() {
        let suiteName = "HermesMac-StoreLangTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppStore(local: LocalState(defaults: defaults))
        let conversation = Conversation(key: ConversationKey(service: "http://127.0.0.1:9119", profile: "a", storedID: "s1"))
        conversation.readOnlyState = .profileDeleted
        let msgID = conversation.appendFollowUp("test guidance", splitReply: false)
        conversation.setDelivery(msgID, .steerSubmitted)

        L10n.withLanguage(.zhHans) {
            XCTAssertEqual(store.connection, "未连接")
            XCTAssertEqual(conversation.readOnlyReason, "此角色已被删除")
            XCTAssertEqual(conversation.messages.last?.deliveryStatus, "已提交补充，等待执行边界")
            if case .message(let msg) = conversation.entries.last {
                XCTAssertEqual(msg.deliveryStatus, "已提交补充，等待执行边界")
            } else {
                XCTFail("Expected message entry")
            }
        }

        L10n.withLanguage(.en) {
            XCTAssertEqual(store.connection, "Disconnected")
            XCTAssertEqual(conversation.readOnlyReason, "This profile has been deleted")
            XCTAssertEqual(conversation.messages.last?.deliveryStatus, "Guidance submitted, waiting for next step")
            if case .message(let msg) = conversation.entries.last {
                XCTAssertEqual(msg.deliveryStatus, "Guidance submitted, waiting for next step")
            } else {
                XCTFail("Expected message entry")
            }
        }
    }

    func testProfileIconPickerHasSingleFilterFieldAndFiltersCatalog() {
        let all = ProfileIconPicker.filteredGroups(query: "", category: nil)
        XCTAssertEqual(all.map(\.category), EmojiCatalog.categories)

        let animalsOnly = ProfileIconPicker.filteredGroups(query: "", category: "动物与自然")
        XCTAssertEqual(animalsOnly.map(\.category), ["动物与自然"])

        let rocketMatches = ProfileIconPicker.filteredGroups(query: "rocket", category: nil)
        XCTAssertTrue(rocketMatches.flatMap(\.emojis).contains("🚀"))

        let emojiMatches = ProfileIconPicker.filteredGroups(query: "🚀", category: nil)
        XCTAssertEqual(emojiMatches.flatMap(\.emojis), ["🚀"])

        L10n.withLanguage(.en) {
            let categoryMatches = ProfileIconPicker.filteredGroups(query: "smileys", category: nil)
            XCTAssertTrue(categoryMatches.contains { $0.category == "表情" })
        }

        let noMatches = ProfileIconPicker.filteredGroups(query: "definitely-not-an-emoji-xyz", category: nil)
        XCTAssertTrue(noMatches.isEmpty)

        // Verify the rendered ProfileIconPicker contains exactly one text field (filter only).
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: ProfileIconPicker(title: "Hermes", current: "🤖", onApply: { _ in }))
        hosting.frame = NSRect(x: 0, y: 0, width: 288, height: 420)
        hosting.layoutSubtreeIfNeeded()

        func collectTextFields(in view: NSView) -> [NSTextField] {
            var fields: [NSTextField] = []
            if let tf = view as? NSTextField, tf.isEditable {
                fields.append(tf)
            }
            for subview in view.subviews {
                fields.append(contentsOf: collectTextFields(in: subview))
            }
            return fields
        }

        let editableFields = collectTextFields(in: hosting)
        XCTAssertEqual(editableFields.count, 1, "ProfileIconPicker should only contain a single filter input field")
    }
}
