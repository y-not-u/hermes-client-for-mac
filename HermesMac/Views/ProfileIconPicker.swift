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
    @State private var query = ""
    @State private var category: String?
    @State private var groups: [EmojiGroup] = Self.allGroups
    @FocusState private var searchFocused: Bool

    struct EmojiGroup: Identifiable, Equatable {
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
            Text(L10n.tr("为「\(title)」选择图标", "Choose Icon for “\(title)”"))
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)

            HStack(spacing: 4) {
                TextField(
                    L10n.tr("筛选（如：cat、star、rocket）", "Filter (e.g. cat, star, rocket)"),
                    text: $query
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($searchFocused)

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.tr("清除筛选", "Clear filter"))
                }
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 8) {
                    if isQueryEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            sectionHeader(L10n.tr("常用", "Frequent"))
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
                        Text(L10n.tr("没有匹配的 emoji", "No matching emoji"))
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
                                    sectionHeader(EmojiCatalog.localizedCategory(group.category))
                                        .padding(.top, group.id == groups.first?.id ? 0 : 6)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .cleanScrollBars()
            .frame(maxHeight: 330)

            Divider()

            HStack(spacing: 8) {
                Button(L10n.tr("使用默认", "Use Default")) {
                    onApply(nil)
                    dismiss()
                }
                Spacer()
                Button(L10n.tr("取消", "Cancel")) { dismiss() }
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 288)
        .onAppear {
            searchFocused = true
        }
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
                        Text(EmojiCatalog.localizedCategory(name))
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

    static func filteredGroups(query: String, category: String?) -> [EmojiGroup] {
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
}
