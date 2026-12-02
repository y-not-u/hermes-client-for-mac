import XCTest
@testable import HermesMac

@MainActor final class InboxTests: XCTestCase {
    private final class DeferredRPC: HermesRPCExecuting {
        var requests: [HermesRPCRequest] = []
        var pending: [CheckedContinuation<JSON, Error>] = []
        func execute(_ request: HermesRPCRequest) async throws -> JSON {
            requests.append(request)
            return try await withCheckedThrowingContinuation { pending.append($0) }
        }
    }
    private func wait(_ rpc: DeferredRPC, _ count: Int) async {
        for _ in 0..<1000 {
            if rpc.pending.count >= count { return }
            await Task.yield()
        }
        XCTFail("RPC was not started")
    }
    private func list(_ unread: Bool = true, count: Int = 1) -> JSON {
        .object(["items": .array((0..<count).map { i in .object([
            "session_id": .string("s\(i)"), "job_name": .string("Job"), "job_id": .string("job"),
            "delivered_at": .number(123), "preview": .string("Result"), "running": .bool(false), "unread": .bool(unread)
        ]) }), "unread_count": .number(Double(count))])
    }
    private func loaded() async -> (InboxStore, DeferredRPC) {
        let store = InboxStore(); let rpc = DeferredRPC()
        store.configure(service: "one", profile: "a", client: rpc, connected: true)
        let task = Task { await store.refresh() }; await wait(rpc, 1)
        rpc.pending[0].resume(returning: list()); await task.value
        return (store, rpc)
    }

    func testScopeGenerationRejectsProfileServiceAndABAResponses() async {
        let store = InboxStore(); let rpc = DeferredRPC()
        store.configure(service: "one", profile: "a", client: rpc, connected: true)
        let old = Task { await store.refresh() }; await wait(rpc, 1)
        store.configure(service: "one", profile: "b", client: rpc, connected: true)
        let other = Task { await store.refresh() }; await wait(rpc, 2)
        store.configure(service: "two", profile: "a", client: rpc, connected: true)
        store.configure(service: "one", profile: "a", client: rpc, connected: true)
        let latest = Task { await store.refresh() }; await wait(rpc, 3)
        rpc.pending[2].resume(returning: list(false)); await latest.value
        rpc.pending[1].resume(returning: list()); await other.value
        rpc.pending[0].resume(throwing: ClientError(message: "old failure")); await old.value
        XCTAssertEqual(store.unreadCount, 0); XCTAssertNil(store.error)
        XCTAssertEqual(rpc.requests[2].params["profile"], .string("a"))
    }

    func testReadAcknowledgementSurvivesOlderListThenAcceptsOtherClientChanges() async {
        let (store, rpc) = await loaded()
        let oldList = Task { await store.refresh() }; await wait(rpc, 2)
        let write = Task { await store.markRead("s0") }; await wait(rpc, 3)
        XCTAssertEqual(store.unreadCount, 0)
        await store.markRead("s0", read: false)
        XCTAssertEqual(rpc.pending.count, 3, "overlapping writes must be disabled")
        rpc.pending[2].resume(returning: .object(["session_id": .string("s0"), "unread": .bool(false)])); await write.value
        rpc.pending[1].resume(returning: list()); await oldList.value
        XCTAssertEqual(store.unreadCount, 0)
        let fresh = Task { await store.refresh() }; await wait(rpc, 4)
        rpc.pending[3].resume(returning: list()); await fresh.value
        XCTAssertEqual(store.unreadCount, 1, "a later shared watermark must be authoritative")
    }

    func testReadRollbackAndStaleWriteCannotAffectNewScope() async {
        let (store, rpc) = await loaded()
        let failed = Task { await store.markRead("s0") }; await wait(rpc, 2)
        rpc.pending[1].resume(throwing: ClientError(message: "refused")); await failed.value
        XCTAssertEqual(store.unreadCount, 1); XCTAssertEqual(store.error, "refused")
        let stale = Task { await store.markRead("s0") }; await wait(rpc, 3)
        store.configure(service: "two", profile: "a", client: rpc, connected: true)
        rpc.pending[2].resume(returning: .object(["session_id": .string("s0"), "unread": .bool(false)])); await stale.value
        XCTAssertTrue(store.items.isEmpty); XCTAssertTrue(store.writing.isEmpty)
    }

    func testUnavailableAndTransientFailuresAndBoundedResults() async {
        let (store, rpc) = await loaded()
        let transient = Task { await store.refresh() }; await wait(rpc, 2)
        rpc.pending[1].resume(throwing: ClientError(message: "offline")); await transient.value
        XCTAssertTrue(store.available); XCTAssertEqual(store.items.count, 1)
        let unsupported = Task { await store.refresh() }; await wait(rpc, 3)
        rpc.pending[2].resume(throwing: ClientError(message: "unknown method", rpcCode: -32601)); await unsupported.value
        XCTAssertFalse(store.available); XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.error?.contains("inbox.list") == true)
        XCTAssertTrue(store.error?.contains("-32601") == true)
        let recover = Task { await store.refresh() }; await wait(rpc, 4)
        rpc.pending[3].resume(returning: list(count: 500)); await recover.value
        XCTAssertTrue(store.available); XCTAssertEqual(store.items.count, 200)
        XCTAssertEqual(rpc.requests[3].params["limit"], .number(200))
    }

    func testInitialTransientFailureKeepsRetryReachable() async {
        let store = InboxStore(); let rpc = DeferredRPC()
        store.configure(service: "one", profile: "a", client: rpc, connected: true, changeEvents: true)
        let failed = Task { await store.refresh() }; await wait(rpc, 1)
        rpc.pending[0].resume(throwing: ClientError(message: "temporarily unavailable")); await failed.value
        XCTAssertTrue(store.available, "the sidebar must expose the error and Retry even without further change events")
        XCTAssertEqual(store.error, "temporarily unavailable")
        let retry = Task { await store.refresh() }; await wait(rpc, 2)
        rpc.pending[1].resume(returning: list()); await retry.value
        XCTAssertTrue(store.loaded); XCTAssertNil(store.error)
    }

    func testMissingReadRPCPreservesLoadedListAndReportsError() async {
        let (store, rpc) = await loaded()
        let write = Task { await store.markRead("s0") }; await wait(rpc, 2)
        rpc.pending[1].resume(throwing: ClientError(message: "unknown method", rpcCode: -32601)); await write.value
        XCTAssertTrue(store.available); XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.unreadCount, 1); XCTAssertEqual(store.error, "unknown method")
    }

    func testBurstEventsDuringRequestProduceOneFollowup() async throws {
        let (store, rpc) = await loaded()
        let refresh = Task { await store.refresh() }; await wait(rpc, 2)
        for _ in 0..<1000 { store.sessionsChanged() }
        try await Task.sleep(for: .milliseconds(1650))
        XCTAssertEqual(rpc.pending.count, 2)
        rpc.pending[1].resume(returning: list(false)); await wait(rpc, 3)
        rpc.pending[2].resume(returning: list()); await refresh.value
        XCTAssertEqual(rpc.pending.count, 3); XCTAssertEqual(store.unreadCount, 1)
    }
}
