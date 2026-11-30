import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// A non-image `MEDIA:` path from an assistant reply. The bytes stay on the
/// service until the user clicks 下载; nothing is cached or written implicitly.
struct RemoteFileView: View {
    private static let maxCachedIcons = 64
    @MainActor private static var iconCache: [String: NSImage] = [:]
    @MainActor private static var iconCacheOrder: [String] = []

    let request: RemoteFileRequest
    let store: AppStore
    @State private var downloading = false
    @State private var saving = false
    @State private var failure: String?
    @State private var savedURL: URL?
    @State private var savedBytes = 0

    private var isBusy: Bool { downloading || saving }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.filename)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(request.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                if isBusy {
                    ProgressView().controlSize(.small)
                }
                Button(downloading ? L10n.tr("下载中…", "Downloading…") : (saving ? L10n.tr("保存中…", "Saving…") : L10n.tr("下载", "Download"))) { download() }
                    .controlSize(.small)
                    .disabled(isBusy)
                    .help(L10n.tr("从服务读取到本机", "Download from server to this Mac"))
                    .accessibilityLabel(L10n.tr("下载文件：\(request.filename)", "Download file: \(request.filename)"))
            }
            .padding(12)

            if let failure {
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Text(failure)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button(L10n.tr("重试", "Retry")) { download() }
                        .controlSize(.small)
                        .disabled(isBusy)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else if let savedURL {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    let formattedBytes = ByteCountFormatter.string(fromByteCount: Int64(savedBytes), countStyle: .file)
                    Text(L10n.tr("已保存 \(formattedBytes)：\(savedURL.lastPathComponent)", "Saved \(formattedBytes): \(savedURL.lastPathComponent)"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button(L10n.tr("在 Finder 中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.secondary.opacity(0.18)))
        .contextMenu {
            Button(L10n.tr("下载…", "Download…")) { download() }
                .disabled(isBusy)
            Button(L10n.tr("复制远程路径", "Copy Remote Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(request.path, forType: .string)
            }
        }
    }

    @MainActor
    private var icon: NSImage {
        let ext = (request.path as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "public.data" : ext
        if let cached = Self.iconCache[key] {
            return cached
        }
        let contentType = ext.isEmpty ? UTType.data : (UTType(filenameExtension: ext) ?? .data)
        let image = NSWorkspace.shared.icon(for: contentType)
        if Self.iconCache.count >= Self.maxCachedIcons, let oldest = Self.iconCacheOrder.first {
            Self.iconCacheOrder.removeFirst()
            Self.iconCache.removeValue(forKey: oldest)
        }
        Self.iconCache[key] = image
        Self.iconCacheOrder.append(key)
        return image
    }

    private func download() {
        guard !isBusy else { return }
        downloading = true
        failure = nil
        Task { @MainActor in
            do {
                let data = try await store.file(for: request)
                try Task.checkCancellation()
                downloading = false
                save(data)
            } catch is CancellationError {
                downloading = false
            } catch {
                downloading = false
                failure = error.localizedDescription
            }
        }
    }

    /// Saving only encodes a destination the user picked; the panel is modal so a
    /// closed conversation cannot leave a half-written file behind.
    @MainActor
    private func save(_ data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = RemoteFileDecoder.suggestedName(for: request.path)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = L10n.tr("保存 \(request.filename)", "Save \(request.filename)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saving = true
        failure = nil
        let byteCount = data.count
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try data.write(to: url, options: .atomic)
                }.value
                saving = false
                savedURL = url
                savedBytes = byteCount
            } catch {
                saving = false
                failure = L10n.tr("无法写入文件：\(error.localizedDescription)", "Could not write file: \(error.localizedDescription)")
            }
        }
    }
}
