import SwiftUI

/// Emoji picker for a profile. Icons are a local preference, so the caller
/// persists the result through `AppStore.setProfileIcon`.
///
/// The full catalog comes from `EmojiCatalog` (gemoji-derived); the top row is
/// a quick-access strip, below it a searchable, scrollable category grid.
struct ProfileIconPicker: View {
    let title: String
    let current: String?
    let onApply: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var custom = ""
    @State private var query = ""
    @State private var category: String?
    @State private var groups: [EmojiGroup] = Self.allGroups
    @FocusState private var customFocused: Bool

    private struct EmojiGroup: Identifiable, Equatable {
        var id: String { category }
        let category: String
        let emojis: [String]
    }

    private static let recent: [String] = [
        "🤖", "🧠", "🦊", "🐱", "🐶", "🐼", "🚀", "⭐️",
        "🔥", "💡", "🎯", "🧩", "🎨", "🧪", "🪐", "🍄"
    ]

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 2), count: 8)
    private static let categoryOrder = EmojiCatalog.categories
    private static let allGroups: [EmojiGroup] = group(EmojiCatalog.entries, by: categoryOrder)

    private var isQueryEmpty: Bool {
        query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("为「\(title)」选择图标")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)

            TextField("输入任意 emoji", text: $custom)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($customFocused)
                .onSubmit(applyCustom)
                .onChange(of: custom) { _, value in
                    // Keep a single grapheme so the badge never grows.
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.count > 1 || trimmed != value { custom = trimmed.isEmpty ? "" : String(trimmed.prefix(1)) }
                }

            TextField("筛选（如：猫、star、rocket）", text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 8) {
                    if isQueryEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            sectionHeader("常用")
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 2) {
                                ForEach(Self.recent, id: \.self) { emoji in
                                    emojiButton(emoji)
                                }
                            }
                        }
                        Divider()
                    }

                    categoryBar

                    if groups.isEmpty {
                        Text("没有匹配的 emoji，可直接在上方输入框粘贴任意 emoji")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 12)
                    } else {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 2) {
                            ForEach(groups) { group in
                                Section {
                                    ForEach(group.emojis, id: \.self) { emoji in
                                        emojiButton(emoji)
                                    }
                                } header: {
                                    sectionHeader(group.category)
                                        .padding(.top, group.id == groups.first?.id ? 0 : 6)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 330)

            Divider()

            HStack(spacing: 8) {
                Button("使用默认") {
                    onApply(nil)
                    dismiss()
                }
                Spacer()
                Button("应用输入") { applyCustom() }
                    .disabled(custom.first(where: { $0.isEmojiGlyph }) == nil)
                Button("取消") { dismiss() }
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 288)
        .onChange(of: query) { _, _ in
            refreshGroups()
        }
        .onChange(of: category) { _, _ in
            if isQueryEmpty {
                refreshGroups()
            }
        }
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Self.categoryOrder, id: \.self) { name in
                    Button {
                        category = (category == name) ? nil : name
                    } label: {
                        Text(name)
                            .font(.system(size: 11))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                category == name ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 1)
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emojiButton(_ emoji: String) -> some View {
        Button {
            onApply(emoji)
            dismiss()
        } label: {
            Text(emoji)
                .font(.system(size: 17))
                .frame(width: 30, height: 30)
                .background(
                    current == emoji ? Color.accentColor.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .help(emoji)
    }

    private func refreshGroups() {
        groups = Self.filteredGroups(query: query, category: category)
    }

    private static func filteredGroups(query: String, category: String?) -> [EmojiGroup] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            guard let category else { return allGroups }
            return allGroups.filter { $0.category == category }
        }
        return group(EmojiCatalog.search(trimmed), by: categoryOrder)
    }

    /// Group entries by the fixed category order, preserving the catalog order
    /// inside each group.
    private static func group(_ entries: [EmojiCatalog.Entry], by order: [String]) -> [EmojiGroup] {
        var buckets: [String: [String]] = [:]
        for entry in entries {
            buckets[entry.category, default: []].append(entry.emoji)
        }
        return order.compactMap { category in
            guard let emojis = buckets[category], !emojis.isEmpty else { return nil }
            return EmojiGroup(category: category, emojis: emojis)
        }
    }

    private func applyCustom() {
        guard let emoji = custom.first(where: { $0.isEmojiGlyph }) else { return }
        custom = String(emoji)
        onApply(String(emoji))
        dismiss()
    }
}

private extension Character {
    /// ASCII digits and `#`/`*` also report `isEmoji`, so require a symbol or a
    /// variation-selector presentation before accepting a character as an icon.
    var isEmojiGlyph: Bool {
        unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation
                || (scalar.properties.isEmoji && scalar.value > 0x2000)
        }
    }
}
