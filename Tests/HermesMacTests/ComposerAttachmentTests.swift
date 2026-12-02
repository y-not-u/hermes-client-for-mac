import XCTest
import AppKit
@testable import HermesMac

@MainActor final class ComposerAttachmentTests: XCTestCase {
    private func board() -> NSPasteboard { NSPasteboard.withUniqueName() }
    private func image() throws -> ComposerAttachment {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try ComposerAttachment(name: "image.png", data: XCTUnwrap(bitmap.representation(using: .png, properties: [:])), mimeType: "image/png")
    }

    func testPastedImageDoesNotReplaceTextAndDisabledEditorRejectsIt() throws {
        let pasteboard = board(); defer { pasteboard.releaseGlobally() }
        let attachment = try image()
        pasteboard.setData(attachment.data, forType: .png)
        let editor = SubmitTextView()
        editor.string = "文字草稿"
        var received: [ComposerAttachment] = []
        editor.onPasteAttachments = { received += $0 }
        editor.paste(from: pasteboard)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.data, attachment.data)
        XCTAssertEqual(editor.string, "文字草稿")
        XCTAssertTrue(editor.readablePasteboardTypes.contains(.png))
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .png))
        XCTAssertEqual(received.count, 2)
        editor.isEditable = false
        editor.paste(from: pasteboard)
        XCTAssertEqual(received.count, 2)
    }

    func testFinderFilesTakePrecedenceAndFoldersAreRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("含 空格.txt")
        try Data("content".utf8).write(to: file)
        let pasteboard = board(); defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([file as NSURL])
        let attachments = try ComposerAttachment.read(from: pasteboard)
        XCTAssertEqual(attachments.map(\.name), ["含 空格.txt"])
        XCTAssertEqual(attachments.first?.data, Data("content".utf8))
        pasteboard.clearContents(); pasteboard.writeObjects([directory as NSURL])
        XCTAssertThrowsError(try ComposerAttachment.read(from: pasteboard))
    }

    func testFinderDropAddsZIPWithoutInsertingPathAndRejectsFolder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zip = directory.appendingPathComponent("archive.zip")
        let bytes = Data([0x50, 0x4b, 0x03, 0x04])
        try bytes.write(to: zip)
        let pasteboard = board()
        defer { pasteboard.releaseGlobally() }
        // Finder can provide a plain-text representation alongside the file URL.
        let item = NSPasteboardItem()
        item.setString(zip.absoluteString, forType: .fileURL)
        item.setString(zip.path, forType: .string)
        XCTAssertTrue(pasteboard.writeObjects([item]))
        let drag = FileDrag(pasteboard: pasteboard)
        let editor = SubmitTextView()
        editor.isRichText = false
        editor.updateDragTypeRegistration()
        editor.string = "文字草稿"
        var received: [ComposerAttachment] = []
        var error: String?
        editor.onPasteAttachments = { received += $0 }
        editor.onPasteError = { error = $0 }

        XCTAssertTrue(editor.registeredDraggedTypes.contains(.fileURL))
        XCTAssertEqual(editor.draggingEntered(drag), .copy)
        XCTAssertEqual(editor.draggingUpdated(drag), .copy)
        XCTAssertTrue(editor.prepareForDragOperation(drag))
        XCTAssertTrue(editor.performDragOperation(drag))
        XCTAssertEqual(received.map(\.name), ["archive.zip"])
        XCTAssertEqual(received.first?.data, bytes)
        XCTAssertEqual(editor.string, "文字草稿")

        editor.isEditable = false
        XCTAssertEqual(editor.draggingEntered(drag), [])
        XCTAssertFalse(editor.prepareForDragOperation(drag))
        XCTAssertFalse(editor.performDragOperation(drag))
        XCTAssertEqual(received.count, 1)

        editor.isEditable = true
        XCTAssertTrue(editor.registeredDraggedTypes.contains(.fileURL))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([zip as NSURL, directory as NSURL]))
        for language in [ResolvedLanguage.zhHans, .en] {
            L10n.withLanguage(language) {
                error = nil
                XCTAssertFalse(editor.performDragOperation(drag))
                XCTAssertEqual(error, L10n.tr(
                    "暂不支持添加文件夹：\(directory.lastPathComponent)",
                    "Folders cannot be attached: \(directory.lastPathComponent)"
                ))
            }
        }
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(editor.string, "文字草稿")
    }

    func testTextPasteboardIsNotAnAttachmentAndTIFFConvertsToPNG() throws {
        let pasteboard = board(); defer { pasteboard.releaseGlobally() }
        pasteboard.setString("ordinary text", forType: .string)
        XCTAssertTrue(try ComposerAttachment.read(from: pasteboard).isEmpty)
        let source = try image()
        pasteboard.clearContents()
        pasteboard.setData(try XCTUnwrap(NSImage(data: source.data)?.tiffRepresentation), forType: .tiff)
        let pasted = try XCTUnwrap(ComposerAttachment.read(from: pasteboard).first)
        XCTAssertEqual(pasted.mimeType, "image/png")
        XCTAssertNotNil(NSImage(data: pasted.data))
    }

    func testAttachmentSizeLimitAndConversationIsolation() throws {
        XCTAssertThrowsError(try ComposerAttachment(name: "large", data: Data(count: ComposerAttachment.maxBytes + 1), mimeType: "application/octet-stream"))
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppStore(local: LocalState(defaults: defaults))
        store.connected = true; store.selectedProfile = "a"
        store.addAttachments([try image()])
        XCTAssertTrue(store.canSend)
        store.selectedProfile = "b"
        XCTAssertTrue(store.draftAttachments.isEmpty)
        store.selectedProfile = "a"
        XCTAssertEqual(store.draftAttachments.count, 1)
        store.addAttachments(try (0..<8).map { _ in try image() })
        XCTAssertEqual(store.draftAttachments.count, 1)
        store.removeAttachment(try XCTUnwrap(store.draftAttachments.first?.id))
        XCTAssertFalse(store.canSend)
        store.addAttachments([try image()])
        store.address = "https://another-service.fixture"
        XCTAssertTrue(store.draftAttachments.isEmpty)
    }

    func testHistoryAttachmentReferencesBecomeCardsAfterTheMessageText() throws {
        let prompt = "示例 `@file:\"example.txt\"`\n\n[User attached image: 粘贴图片.png]\n\n@file:\"uploads/含 空格.pdf\"\n\n@file:uploads/report.txt\n\n@file:`uploads/含\"引号.csv`\n[image]"
        let message = Message(.object(["role": .string("user"), "content": .string(prompt)]))
        let content = try XCTUnwrap(message.attachmentContent)

        XCTAssertEqual(message.text, prompt)
        XCTAssertEqual(content.text, "示例 `@file:\"example.txt\"`")
        XCTAssertEqual(content.attachments.map(\.name), ["粘贴图片.png", "含 空格.pdf", "report.txt", "含\"引号.csv"])
        XCTAssertEqual(content.attachments.map(\.isImage), [true, false, false, false])
        XCTAssertNil(content.attachments[0].thumbnail)
        XCTAssertNil(SentMessageContent(prompt: "[User attached image: 示例.png]\n\n后续正文"))
    }

    func testSnapshotPreservesThumbnailWhenHistoryReplacesTheLocalID() throws {
        let c = Conversation(key: ConversationKey(service: "test", profile: "test", storedID: "test"))
        let prompt = "[User attached image: image.png]"
        let attachment = try SentAttachment(image())
        XCTAssertNotNil(attachment.thumbnail)
        c.begin(prompt, sentContent: SentMessageContent(text: "", attachments: [attachment]))

        let restored = Message(id: "server-row", role: "user", text: prompt + "\n[image]")
        c.snapshot(.object([:]), history: [restored])
        XCTAssertEqual(c.messages.first?.id, restored.id)
        XCTAssertEqual(c.messages.first?.attachmentContent?.attachments.first?.thumbnail, attachment.thumbnail)

        // Another send with the same prompt must never take the earlier row's thumbnail.
        c.begin(prompt, sentContent: SentMessageContent(text: "", attachments: [attachment]))
        let ambiguous = Message(id: "another-row", role: "user", text: prompt)
        c.snapshot(.object([:]), history: [restored, ambiguous])
        XCTAssertNotNil(c.messages.first?.attachmentContent?.attachments.first?.thumbnail)
        XCTAssertNil(c.messages.last?.attachmentContent?.attachments.first?.thumbnail)
    }

    private func fixture(_ body: [String: JSON], address: String) async throws -> JSON {
        var request = URLRequest(url: try XCTUnwrap(URL(string: address + "/__test")))
        request.httpMethod = "POST"; request.httpBody = try JSONEncoder().encode(JSON.object(body))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(JSON.self, from: data)
    }

    private func connectedStore() async throws -> (AppStore, HermesClient, UserDefaults, String, String) {
        let address = ProcessInfo.processInfo.environment["HERMES_TEST_SERVER"] ?? ""
        guard !address.isEmpty else { throw XCTSkip("Run script/test.sh") }
        _ = try await fixture(["action": .string("reset")], address: address)
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let local = LocalState(defaults: defaults); local.address = address
        let client = try HermesClient(address: address, credentials: Credentials(sessionToken: "fixture-token"))
        let store = AppStore(local: local, makeClient: { _ in client })
        await store.connect()
        XCTAssertTrue(store.connected)
        return (store, client, defaults, name, address)
    }

    func testImageAndFileUploadBeforePromptAndAttachmentOnlySend() async throws {
        let (store, client, defaults, name, address) = try await connectedStore()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        let img = try image()
        let file = try ComposerAttachment(name: "report.txt", data: Data("report".utf8), mimeType: "text/plain")
        store.draft = " \n\t"
        XCTAssertFalse(store.canSend)
        store.addAttachments([img, file])
        XCTAssertTrue(store.canSend)
        await store.send()
        let report = try await fixture(["action": .string("inspect")], address: address)
        let requests = report["requests"].array.filter { ["image.attach_bytes", "file.attach", "prompt.submit"].contains($0["method"].string) }
        XCTAssertEqual(requests.map { $0["method"].string }, ["image.attach_bytes", "file.attach", "prompt.submit"])
        XCTAssertEqual(requests[0]["params"]["content_base64"].string, img.data.base64EncodedString())
        XCTAssertEqual(requests[1]["params"]["data_url"].string, "data:text/plain;base64," + file.data.base64EncodedString())
        XCTAssertEqual(requests[2]["params"]["text"].string, "[User attached image: \(img.name)]\n\n@file:\"uploads/report.txt\"")
        XCTAssertEqual(requests[2]["params"]["attachments"], .null, "Legacy servers consume session-staged images")
        let content = try XCTUnwrap(store.current?.messages.first(where: { $0.role == "user" })?.attachmentContent)
        XCTAssertTrue(content.text.isEmpty)
        XCTAssertEqual(content.attachments.map(\.name), [img.name, file.name])
        XCTAssertNotNil(content.attachments.first?.thumbnail)
        XCTAssertTrue(store.draftAttachments.isEmpty)
        store.addAttachments([img])
        XCTAssertFalse(store.canSend, "Attachments must wait for the active turn to complete")
    }

    func testGatewayStagedImagesAreIncludedInPromptSubmission() async throws {
        let (store, client, defaults, name, address) = try await connectedStore()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "staged_images": .bool(true)], address: address)
        store.draft = "\n比较这两张图\n\n"
        store.addAttachments([try image(), try image()])
        await store.send()
        let report = try await fixture(["action": .string("inspect")], address: address)
        let uploads = report["requests"].array.enumerated().filter { $0.element["method"].string == "image.attach_bytes" }
        let prompt = try XCTUnwrap(report["requests"].array.first { $0["method"].string == "prompt.submit" })
        let images = prompt["params"]["attachments"].array
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(uploads.count, 2)
        for (index, upload) in uploads.enumerated() {
            let ordinal = upload.offset + 1
            XCTAssertEqual(images[index]["path"].string, "/workspace/upload-\(ordinal)")
            XCTAssertEqual(images[index]["mime"].string, "image/png")
            XCTAssertEqual(upload.element["params"]["session_id"], prompt["params"]["session_id"])
        }
        XCTAssertTrue(prompt["params"]["text"].string.hasPrefix("比较这两张图\n\n[User attached image:"))
        XCTAssertEqual(store.current?.messages.first(where: { $0.role == "user" })?.attachmentContent?.text, "比较这两张图")
        XCTAssertTrue(store.draftAttachments.isEmpty)
        XCTAssertNil(store.error)
    }

    func testGatewayStagedImagesNeedNoLegacyDetachOnUploadFailure() async throws {
        let (store, client, defaults, name, address) = try await connectedStore()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "staged_images": .bool(true),
                               "attachment_error": .string("file.attach")], address: address)
        store.draft = "保留草稿"
        store.addAttachments([try image(), try ComposerAttachment(name: "a.txt", data: Data([1]), mimeType: "text/plain")])
        await store.send()
        let report = try await fixture(["action": .string("inspect")], address: address)
        let methods = report["requests"].array.map { $0["method"].string }
        XCTAssertFalse(methods.contains("prompt.submit"))
        XCTAssertFalse(methods.contains("image.detach"))
        XCTAssertEqual(store.draft, "保留草稿")
        XCTAssertEqual(store.draftAttachments.count, 2)
        XCTAssertFalse(store.current?.uncertain ?? true)
    }

    func testPartialUploadFailureRetainsDraftAndDetachesStagedImage() async throws {
        let (store, client, defaults, name, address) = try await connectedStore()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "attachment_error": .string("file.attach")], address: address)
        store.draft = "keep me"
        store.addAttachments([try image(), try ComposerAttachment(name: "a.txt", data: Data([1]), mimeType: "text/plain")])
        await store.send()
        XCTAssertEqual(store.draft, "keep me")
        XCTAssertEqual(store.draftAttachments.count, 2)
        XCTAssertFalse(store.sendingAttachments)
        XCTAssertNotNil(store.error)
        let report = try await fixture(["action": .string("inspect")], address: address)
        let methods = report["requests"].array.map { $0["method"].string }
        XCTAssertTrue(methods.contains("image.detach"))
        XCTAssertFalse(methods.contains("prompt.submit"))
    }
    func testNavigationDuringUploadKeepsNewDraftAndTargetsOriginalSession() async throws {
        let (store, client, defaults, name, address) = try await connectedStore()
        defer { client.disconnect(); defaults.removePersistentDomain(forName: name) }
        _ = try await fixture(["action": .string("configure"), "attachment_delay": .number(0.15)], address: address)
        store.draft = "original"
        store.addAttachments([try image()])
        let send = Task { await store.send() }
        let deadline = Date().addingTimeInterval(3)
        while store.selectedSession == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let originalSession = try XCTUnwrap(store.selectedSession)
        store.newSession()
        store.draft = "new draft"
        let other = try ComposerAttachment(name: "other.txt", data: Data([2]), mimeType: "text/plain")
        store.addAttachments([other])
        await send.value
        XCTAssertNil(store.selectedSession)
        XCTAssertEqual(store.draft, "new draft")
        XCTAssertEqual(store.draftAttachments.map(\.id), [other.id])
        let report = try await fixture(["action": .string("inspect")], address: address)
        let requests = report["requests"].array
        let imageRuntime = try XCTUnwrap(requests.first { $0["method"].string == "image.attach_bytes" })["params"]["session_id"].string
        let prompt = try XCTUnwrap(requests.first { $0["method"].string == "prompt.submit" })
        XCTAssertEqual(prompt["params"]["session_id"].string, imageRuntime)
        XCTAssertTrue(prompt["params"]["text"].string.contains("original"))
        await store.openSession(originalSession)
        XCTAssertTrue(store.draftAttachments.isEmpty)
        XCTAssertTrue(store.draft.isEmpty)
    }

}

@MainActor private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingDestinationWindow: NSWindow? = nil
    let draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    nonisolated var draggedImage: NSImage? { nil }
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 0
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
