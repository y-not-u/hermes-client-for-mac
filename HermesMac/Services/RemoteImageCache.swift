import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Non-image attachments reuse `/api/fs/read-data-url`, so the payload is any
/// `data:<mime>;base64,…`. Nothing is written to disk until the user picks a
/// destination in the save panel.
enum RemoteFileDecoder {
    static let maxBytes = 16 * 1024 * 1024
    static func dataURL(_ value: String) throws -> Data {
        guard let comma = value.firstIndex(of: ","),
              value[..<comma].lowercased().hasPrefix("data:"),
              value[..<comma].lowercased().hasSuffix(";base64") else {
            throw ClientError(message: L10n.tr("文件接口未返回有效的文件内容", "File endpoint did not return valid file content"))
        }
        let encoded = value[value.index(after: comma)...]
        guard encoded.utf8.count <= ((maxBytes + 2) / 3) * 4 else {
            throw ClientError(message: L10n.tr("文件超过 16 MB，无法下载", "File exceeds 16 MB and cannot be downloaded"))
        }
        guard let data = Data(base64Encoded: String(encoded)), data.count <= maxBytes else {
            throw ClientError(message: L10n.tr("文件数据损坏或过大", "File data is corrupted or too large"))
        }
        return data
    }

    /// The save panel refuses an empty name and hidden leading dots confuse it.
    static func suggestedName(for path: String) -> String {
        let trimmed = String(path.reversed().drop(while: { $0 == "/" }).reversed())
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty || name == "/" || name == "~" || name == "." || name == ".." ? "download" : name
    }
}

struct RemoteImageFile: Sendable {
    let url: URL
    let thumbnail: Data
    let thumbnailCGImage: CGImage?
    let pixelWidth: Int
    let pixelHeight: Int

    init(
        url: URL,
        thumbnail: Data,
        thumbnailCGImage: CGImage? = nil,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.url = url
        self.thumbnail = thumbnail
        self.thumbnailCGImage = thumbnailCGImage
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

enum RemoteImageDecoder {
    static let maxBytes = 16 * 1024 * 1024
    // Chat previews are at most 536 pt wide / 340 pt high. Keep enough pixels for 2x
    // displays; the preview sheet and exports still read the untouched original.
    static let thumbnailPixelSize = 1080
    static func dataURL(_ value: String) throws -> Data {
        guard let comma = value.firstIndex(of: ","),
              value[..<comma].lowercased().hasPrefix("data:image/"),
              value[..<comma].lowercased().hasSuffix(";base64") else {
            throw ClientError(message: L10n.tr("图片接口未返回有效的图片内容", "Image endpoint did not return valid image content"))
        }
        let encoded = value[value.index(after: comma)...]
        guard encoded.utf8.count <= ((maxBytes + 2) / 3) * 4 else {
            throw ClientError(message: L10n.tr("图片超过 16 MB，无法预览", "Image exceeds 16 MB and cannot be previewed"))
        }
        guard let data = Data(base64Encoded: String(encoded)), !data.isEmpty, data.count <= maxBytes else {
            throw ClientError(message: L10n.tr("图片数据损坏或过大", "Image data is corrupted or too large"))
        }
        return data
    }

    static func file(_ data: Data, url: URL) throws -> RemoteImageFile {
        guard data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ClientError(message: L10n.tr("无法解码图片，或图片尺寸过大", "Unable to decode image, or image dimensions are too large"))
        }
        return try file(source, url: url)
    }

    static func cachedFile(at url: URL) throws -> RemoteImageFile {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxBytes,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ClientError(message: L10n.tr("无法读取图片缓存", "Unable to read image cache"))
        }
        return try file(source, url: url)
    }

    static func attachmentThumbnail(_ data: Data) -> Data? {
        guard data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return (try? thumbnail(source, maxPixelSize: 256))?.data
    }

    static func loadFullImage(from url: URL, fallbackThumbnail: Data) -> CGImage? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let fullImage = decodeFullImage(from: source) {
            return fullImage
        }
        return cgImage(from: fallbackThumbnail)
    }

    static func cgImage(from data: Data) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private static func decodeFullImage(from source: CGImageSource) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Double(width) * Double(height) <= 40_000_000 else {
            return nil
        }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32
        if let orientation, orientation != 1 {
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private static func file(_ source: CGImageSource, url: URL) throws -> RemoteImageFile {
        let preview = try thumbnail(source, maxPixelSize: thumbnailPixelSize)
        return RemoteImageFile(
            url: url,
            thumbnail: preview.data,
            thumbnailCGImage: preview.cgImage,
            pixelWidth: preview.width,
            pixelHeight: preview.height
        )
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) throws -> (data: Data, cgImage: CGImage, width: Int, height: Int) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Double(width) * Double(height) <= 40_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
              ] as CFDictionary) else {
            throw ClientError(message: L10n.tr("无法解码图片，或图片尺寸过大", "Unable to decode image, or image dimensions are too large"))
        }
        let preview = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(preview, UTType.png.identifier as CFString, 1, nil) else {
            throw ClientError(message: L10n.tr("无法生成图片预览", "Unable to generate image preview"))
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ClientError(message: L10n.tr("无法生成图片预览", "Unable to generate image preview")) }
        return (preview as Data, image, width, height)
    }
}

/// The key includes the service, profile, stored session and message: scratch paths may be reused.
actor RemoteImageCache {
    private let directory: URL
    private let maxDiskBytes: Int
    private let maxConcurrentLoads: Int
    private var activeLoads = 0
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var pending: [String: Task<RemoteImageFile, Error>] = [:]
    init(directory: URL? = nil, maxDiskBytes: Int = 200 * 1024 * 1024, maxConcurrentLoads: Int = 2) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.hermes.mac/Media", isDirectory: true)
        self.maxDiskBytes = maxDiskBytes
        self.maxConcurrentLoads = max(1, maxConcurrentLoads)
    }
    func image(for request: RemoteImageRequest, load: @escaping @Sendable () async throws -> Data) async throws -> RemoteImageFile {
        let keyData = try JSONEncoder().encode([
            request.conversation.service, request.conversation.profile, request.conversation.storedID,
            request.messageID, request.path
        ])
        let key = SHA256.hash(data: keyData).map { String(format: "%02x", $0) }.joined()
        if let task = pending[key] { return try await task.value }
        let target = directory.appendingPathComponent(key).appendingPathExtension((request.path as NSString).pathExtension.lowercased())
        let task = Task {
            // Loading a transcript must not materialize every base64 response and
            // original image at once. Duplicate requests still share this task.
            await acquireLoadSlot()
            defer { releaseLoadSlot() }
            if let cached = try? RemoteImageDecoder.cachedFile(at: target) {
                return cached
            }
            let data = try await load()
            let image = try RemoteImageDecoder.file(data, url: target)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            prune(excluding: target)
            return image
        }
        pending[key] = task
        defer { pending[key] = nil }
        return try await task.value
    }
    private func acquireLoadSlot() async {
        if activeLoads < maxConcurrentLoads { activeLoads += 1; return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }
    private func releaseLoadSlot() {
        if loadWaiters.isEmpty { activeLoads -= 1 }
        else { loadWaiters.removeFirst().resume() }
    }
    private func prune(excluding target: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let entries = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .compactMap { url -> (URL, Int, Date)? in
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
                return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        for (url, size, _) in entries where total > maxDiskBytes && url != target {
            if (try? FileManager.default.removeItem(at: url)) != nil { total -= size }
        }
    }
}
