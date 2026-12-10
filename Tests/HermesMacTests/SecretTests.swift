import XCTest
@testable import HermesMac

/// Regression coverage for the server→client `secret` bridge (`tui_gateway/agent_callbacks.py::secret_cb`).
@MainActor final class SecretTests: XCTestCase {
    private func frame(id: String = "srq-sec-1", envVar: String = "OPENAI_API_KEY", prompt: String = "Enter your OpenAI API key") -> JSON {
        .object([
            "jsonrpc": .string("2.0"),
            "id": .string(id),
            "method": .string("secret"),
            "params": .object([
                "session_id": .string("runtime"),
                "env_var": .string(envVar),
                "prompt": .string(prompt)
            ])
        ])
    }

    func testDecodesSecretRequestFrame() throws {
        let request = try XCTUnwrap(SecretRequest(frame(envVar: "  GH_TOKEN  ", prompt: "  GitHub PAT  ")))
        XCTAssertEqual(request.id, "srq-sec-1")
        XCTAssertEqual(request.envVar, "GH_TOKEN")
        XCTAssertEqual(request.prompt, "GitHub PAT")
    }

    func testAllowsMissingEnvVarOrPromptButRejectsMissingId() throws {
        let minimal = try XCTUnwrap(SecretRequest(.object(["id": .string("srq-min"), "method": .string("secret"), "params": .object([:])])))
        XCTAssertEqual(minimal.id, "srq-min")
        XCTAssertEqual(minimal.envVar, "")
        XCTAssertEqual(minimal.prompt, "")

        XCTAssertNil(SecretRequest(.object(["method": .string("secret"), "params": .object(["env_var": .string("KEY")])])))
    }

    func testRequestCancelRemovesOnlyMatchingSecret() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.begin("run skill")
        c.secretRequests = [SecretRequest(id: "srq-sec-1", envVar: "API_KEY", prompt: "Provide key")]
        c.approvals = [Approval(id: "approval-1", params: .object([:]))]

        c.apply(type: "request.cancel", payload: .object(["id": .string("srq-sec-1"), "method": .string("secret")]), visible: true)
        XCTAssertTrue(c.secretRequests.isEmpty)
        XCTAssertEqual(c.approvals.map(\.id), ["approval-1"])
    }

    func testSnapshotReplaysAndDropsSecretRequests() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.snapshot(.object([
            "session_id": .string("runtime"),
            "running": .bool(true),
            "messages_omitted": .bool(true),
            "open_requests": .array([frame(id: "srq-sec-1"), frame(id: "srq-sec-1")])
        ]))
        XCTAssertEqual(c.secretRequests.map(\.id), ["srq-sec-1"])

        // A snapshot omitting open_requests is not authoritative and keeps existing secret cards.
        c.snapshot(.object(["session_id": .string("runtime"), "running": .bool(true), "messages_omitted": .bool(true)]))
        XCTAssertEqual(c.secretRequests.map(\.id), ["srq-sec-1"])

        // An authoritative empty open_requests drops answered/withdrawn secret cards.
        c.submittingSecrets.insert("srq-sec-1")
        c.secretErrors["srq-sec-1"] = "old error"
        c.snapshot(.object(["session_id": .string("runtime"), "running": .bool(true), "open_requests": .array([])]))
        XCTAssertTrue(c.secretRequests.isEmpty)
        XCTAssertTrue(c.submittingSecrets.isEmpty)
        XCTAssertTrue(c.secretErrors.isEmpty)
    }

    func testCompletionClearsPendingSecrets() {
        let c = Conversation(key: ConversationKey(service: "fixture", profile: "a", storedID: "stored"))
        c.begin("run skill")
        c.secretRequests = [SecretRequest(id: "srq-sec-1", envVar: "API_KEY", prompt: "Provide key")]
        c.apply(type: "message.complete", payload: .object(["text": .string("done")]), visible: true)
        XCTAssertTrue(c.secretRequests.isEmpty)
    }
}
