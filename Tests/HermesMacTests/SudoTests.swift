import XCTest
@testable import HermesMac

/// Regression coverage for the server→client `sudo` bridge (`tui_gateway/agent_callbacks.py`).
@MainActor final class SudoTests: XCTestCase {
    private func frame(id: String = "srq-sudo-1", command: String = "sudo apt update", description: String = "Update package index") -> JSON {
        .object([
            "jsonrpc": .string("2.0"),
            "id": .string(id),
            "method": .string("sudo"),
            "params": .object([
                "session_id": .string("runtime"),
                "command": .string(command),
                "description": .string(description)
            ])
        ])
    }

    func testDecodesSudoRequestFrame() throws {
        let request = try XCTUnwrap(SudoRequest(frame(command: "  sudo systemctl restart nginx  ", description: "  Restart nginx  ")))
        XCTAssertEqual(request.id, "srq-sudo-1")
        XCTAssertEqual(request.command, "sudo systemctl restart nginx")
        XCTAssertEqual(request.description, "Restart nginx")
    }

    func testAllowsMissingCommandOrDescriptionButRejectsMissingId() throws {
        let minimal = try XCTUnwrap(SudoRequest(.object(["id": .string("srq-min"), "method": .string("sudo"), "params": .object([:])])))
        XCTAssertEqual(minimal.id, "srq-min")
        XCTAssertEqual(minimal.command, "")
        XCTAssertEqual(minimal.description, "")

        XCTAssertNil(SudoRequest(.object(["method": .string("sudo"), "params": .object(["command": .string("sudo ls")])])))
    }

    func testRequestCancelRemovesOnlyMatchingSudo() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.begin("run command")
        c.sudoRequests = [SudoRequest(id: "srq-sudo-1", command: "sudo ls")]
        c.secretRequests = [SecretRequest(id: "srq-sec-1", envVar: "KEY")]

        c.apply(type: "request.cancel", payload: .object(["id": .string("srq-sudo-1"), "method": .string("sudo")]), visible: true)
        XCTAssertTrue(c.sudoRequests.isEmpty)
        XCTAssertEqual(c.secretRequests.map(\.id), ["srq-sec-1"])
    }

    func testSnapshotReplaysAndDropsSudoRequests() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.snapshot(.object([
            "session_id": .string("runtime"),
            "running": .bool(true),
            "messages_omitted": .bool(true),
            "open_requests": .array([frame(id: "srq-sudo-1"), frame(id: "srq-sudo-1")])
        ]))
        XCTAssertEqual(c.sudoRequests.map(\.id), ["srq-sudo-1"])

        // A snapshot omitting open_requests is not authoritative and keeps existing sudo cards.
        c.snapshot(.object(["session_id": .string("runtime"), "running": .bool(true), "messages_omitted": .bool(true)]))
        XCTAssertEqual(c.sudoRequests.map(\.id), ["srq-sudo-1"])

        // An authoritative empty open_requests drops answered/withdrawn sudo cards.
        c.submittingSudo.insert("srq-sudo-1")
        c.sudoErrors["srq-sudo-1"] = "old error"
        c.snapshot(.object(["session_id": .string("runtime"), "running": .bool(true), "open_requests": .array([])]))
        XCTAssertTrue(c.sudoRequests.isEmpty)
        XCTAssertTrue(c.submittingSudo.isEmpty)
        XCTAssertTrue(c.sudoErrors.isEmpty)
    }

    func testCompletionClearsPendingSudo() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.begin("run command")
        c.sudoRequests = [SudoRequest(id: "srq-sudo-1", command: "sudo ls")]
        c.apply(type: "message.complete", payload: .object(["text": .string("done")]), visible: true)
        XCTAssertTrue(c.sudoRequests.isEmpty)
    }
}
