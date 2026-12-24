import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct RemoteImageView: View {
    let request: RemoteImageRequest
    let store: AppStore
    let preview: (RemoteImageFile, String) -> Void
    @State private var file: RemoteImageFile?
    @State private var thumbnail: NSImage?
    @State private var failure: String?
    @State private var attempt = 0
    @State private var exporting = false
    @State private var exportFailure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let thumbnail {
                Button { showPreview() } label: {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: min(340, max(120, 536 * thumbnail.size.height / thumbnail.size.width)))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("点击查看大图", "Click to view full size"))
                .accessibilityLabel(L10n.tr("查看图片：\(request.filename)", "View image: \(request.filename)"))
            } else {
                HStack(alignment: .top, spacing: 10) {
                    if let failure {
                        Image(systemName: "photo.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(L10n.tr("图片加载失败", "Failed to Load Image")).font(.system(size: 12, weight: .semibold))
                            Text(failure).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
                            Text("MEDIA:" + request.path).font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary).textSelection(.enabled)
                            Button(L10n.tr("重试", "Retry")) { self.failure = nil; attempt += 1 }
                                .controlSize(.small)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                        Text(L10n.tr("正在加载图片…", "Loading image…")).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
            }
            HStack(spacing: 8) {
                Text(request.filename)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if file != nil {
                    Button { showPreview() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .help(L10n.tr("查看大图", "View Full Size")).accessibilityLabel(L10n.tr("查看大图", "View Full Size"))
                    Button { exporting = true } label: { Image(systemName: "square.and.arrow.down") }
                        .help(L10n.tr("保存图片", "Save Image")).accessibilityLabel(L10n.tr("保存图片", "Save Image"))
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.04))
        }
        .frame(maxWidth: 560, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.secondary.opacity(0.18)))
        .contextMenu {
            if file != nil {
                Button(L10n.tr("查看大图", "View Full Size")) { showPreview() }
                Button(L10n.tr("保存图片…", "Save Image…")) { exporting = true }
            }
            Button(L10n.tr("复制远程路径", "Copy Remote Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(request.path, forType: .string)
            }
        }
        .task(id: attempt) {
            do {
                let result = try await store.image(for: request)
                try Task.checkCancellation()
                let cgImage: CGImage
                if let decoded = result.thumbnailCGImage {
                    cgImage = decoded
                } else {
                    let thumbnailData = result.thumbnail
                    let fallback = await Task.detached(priority: .userInitiated) {
                        RemoteImageDecoder.cgImage(from: thumbnailData)
                    }.value
                    try Task.checkCancellation()
                    guard let fallback else { throw ClientError(message: L10n.tr("无法显示图片预览", "Unable to display image preview")) }
                    cgImage = fallback
                }
                file = result
                thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                failure = nil
            } catch is CancellationError {
                // A profile/session switch cancels this view, not the shared cache download.
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .fileExporter(isPresented: $exporting,
                      document: file.map { ImageExportDocument(url: $0.url) },
                      contentType: UTType(filenameExtension: (request.path as NSString).pathExtension) ?? .image,
                      defaultFilename: request.filename) { result in
            if case .failure(let error) = result { exportFailure = error.localizedDescription }
        }
        .alert(L10n.tr("图片保存失败", "Failed to Save Image"), isPresented: Binding(get: { exportFailure != nil }, set: { if !$0 { exportFailure = nil } })) {
            Button(L10n.tr("好", "OK"), role: .cancel) { exportFailure = nil }
        } message: { Text(exportFailure ?? "") }
    }
    private func showPreview() {
        if let file { preview(file, request.filename) }
    }
}

struct ImagePreview: Identifiable {
    var id: URL { file.url }
    let file: RemoteImageFile
    let filename: String
}

struct ImagePreviewView: View {
    let file: RemoteImageFile
    let filename: String
    @Environment(\.dismiss) private var dismiss
    @State private var zoom = 1.0
    @State private var image: NSImage?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(filename).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(file.pixelWidth) × \(file.pixelHeight)").font(.caption).foregroundStyle(.secondary)
                Button(L10n.tr("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            GeometryReader { geometry in
                if let image {
                    let fit = min((geometry.size.width - 24) / image.size.width, (geometry.size.height - 24) / image.size.height)
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image)
                            .resizable()
                            .frame(width: image.size.width * fit * zoom, height: image.size.height * fit * zoom)
                            .padding(12)
                            .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                    }
                    .cleanScrollBars()
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            HStack(spacing: 12) {
                Button(L10n.tr("适合窗口", "Fit to Window")) { zoom = 1 }
                Slider(value: $zoom, in: 1...5).frame(width: 200).accessibilityLabel(L10n.tr("图片缩放", "Image zoom"))
                Text("\(Int(zoom * 100))%").monospacedDigit().frame(width: 50)
                Spacer()
            }
            .padding(12)
        }
        .frame(minWidth: 640, idealWidth: 860, minHeight: 480, idealHeight: 660)
        .task(id: file.url) {
            image = nil
            let url = file.url
            let fallbackThumbnail = file.thumbnail
            let fallbackCGImage = file.thumbnailCGImage
            let decoded = await Task.detached(priority: .userInitiated) {
                RemoteImageDecoder.loadFullImage(from: url, fallbackThumbnail: fallbackThumbnail) ?? fallbackCGImage
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
            }
        }
    }
}

private struct ImageExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.image] }
    let url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url, options: .immediate)
    }
}
