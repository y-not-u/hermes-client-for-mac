import Foundation
import OSLog

@MainActor final class HermesClient: HermesRPCExecuting {
    private(set) var createSource = "dashboard"
    private(set) var createCloseOnDisconnect: Bool? = false
    private(set) var usesDurableAdmission = false
    private let mutationLogger = Logger(subsystem: "com.hermes.mac", category: "SessionMutation")
    private let connectionLogger = Logger(subsystem: "com.hermes.mac", category: "Inbox")
    let baseURL: URL
    let service: String
    private var credentials: Credentials
    private var credentialsLoaded: Bool
    private let ownsSession: Bool
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var pending: [String: CheckedContinuation<JSON, Error>] = [:]
    private var timeouts: [String: Task<Void, Never>] = [:]
    private var ordinal: Double = 0
    private var refreshTask: Task<Void, Error>?
    var onFrame: ((JSON) -> Void)?
    var onDisconnect: ((Error) -> Void)?
    var isConnected: Bool { socket != nil }
    var receivedOrdinal: Double { ordinal }

    init(address: String, credentials: Credentials? = nil, session: URLSession? = nil) throws {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host != nil, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            throw ClientError(message: L10n.tr("请输入完整的 http:// 或 https:// 服务地址", "Enter a complete http:// or https:// server address"))
        }
        parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !parts.path.isEmpty { parts.path = "/" + parts.path }
        guard let url = parts.url else { throw ClientError(message: L10n.tr("无效服务地址", "Invalid server address")) }
        baseURL = url; service = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.credentials = credentials ?? Credentials(); self.credentialsLoaded = credentials != nil
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 30
        ownsSession = session == nil
        self.session = session ?? URLSession(configuration: config)
    }
    deinit {
        reader?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        refreshTask?.cancel()
        timeouts.values.forEach { $0.cancel() }
        pending.values.forEach { $0.resume(throwing: CancellationError()) }
        if ownsSession { session.invalidateAndCancel() }
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        c.path = baseURL.path + path; c.queryItems = query.isEmpty ? nil : query
        return c.url!
    }
    private func loadCredentials() async throws {
        guard !credentialsLoaded else { return }
        let account = service
        let loaded = try await Task.detached { try Keychain.load(service: account) }.value
        guard !credentialsLoaded else { return }
        credentials = loaded; credentialsLoaded = true
    }
    private func saveCredentials() async throws {
        let value = credentials; let account = service
        try await Task.detached { try Keychain.save(value, service: account) }.value
    }
    func setNativeCredentials(_ json: JSON) async throws {
        guard !json["access_token"].string.isEmpty, !json["refresh_token"].string.isEmpty else { throw ClientError(message: L10n.tr("服务未返回原生登录令牌，请升级 Hermes", "Server did not return a native login token. Please upgrade Hermes.")) }
        credentials = Credentials(accessToken: json["access_token"].string, refreshToken: json["refresh_token"].string, provider: json["provider"].string, expiresAt: json["expires_at"].number)
        credentialsLoaded = true; try await saveCredentials()
    }
    func rest(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: JSON? = nil, authenticated: Bool = true, retry: Bool = true) async throws -> JSON {
        if authenticated { try await loadCredentials(); try Task.checkCancellation() }
        if authenticated && !credentials.refreshToken.isEmpty && credentials.expiresAt <= Date().timeIntervalSince1970 + 30 { try await refresh() }
        var req = URLRequest(url: url(path, query: query)); req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated {
            if !credentials.accessToken.isEmpty { req.setValue("Bearer " + credentials.accessToken, forHTTPHeaderField: "Authorization") }
            else { req.setValue(credentials.sessionToken, forHTTPHeaderField: "X-Hermes-Session-Token") }
        }
        if let body { req.httpBody = try JSONEncoder().encode(body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw ClientError(message: L10n.tr("无效 HTTP 响应", "Invalid HTTP response")) }
        if http.statusCode == 401 && authenticated && retry && !credentials.refreshToken.isEmpty {
            try await refresh(); return try await rest(path, method: method, query: query, body: body, authenticated: authenticated, retry: false)
        }
        guard (200..<300).contains(http.statusCode) else {
            let bodyPreview = String(decoding: data.prefix(800), as: UTF8.self)
            throw ClientError(message: http.statusCode == 401
                ? L10n.tr("认证已失效，请在设置中重新登录", "Authentication expired. Sign in again in Settings.")
                : L10n.tr("HTTP \(http.statusCode)：\(bodyPreview)", "HTTP \(http.statusCode): \(bodyPreview)"), httpStatus: http.statusCode)
        }
        return try await Self.decodeResponse(data)
    }
    /// New backends fence session edits with a snapshot and an idempotency identity.
    /// Only an unavailable snapshot route permits the legacy request shape.
    func mutateSession(_ id: String, profile: String, changes: [String: JSON]? = nil) async throws {
        let path = "/api/sessions/\(id)"
        var identity: [String: JSON] = [:]
        let snapshot: JSON?
        do {
            snapshot = try await rest(path + "/mutation-snapshot", query: [URLQueryItem(name: "profile", value: profile)])
        } catch let error as ClientError where [404, 405].contains(error.httpStatus ?? 0) {
            mutationLogger.info("Session snapshot route unavailable: HTTP \(error.httpStatus ?? 0)")
            snapshot = nil
        }
        if let snapshot {
            guard snapshot["session_id"].string == id,
                  case .bool(let exists) = snapshot["exists"],
                  case .number(let revision) = snapshot["runtime_revision"],
                  revision.isFinite, revision >= 0, revision.rounded() == revision else {
                throw ClientError(message: L10n.tr("会话版本快照无效，请检查 Hermes 后端版本", "Invalid session version snapshot. Check your Hermes server version."))
            }
            mutationLogger.info("Session snapshot read: exists=\(exists), revision=\(revision)")
            guard exists else { throw ClientError(message: L10n.tr("会话已不存在，请刷新列表", "Session no longer exists. Refresh the list."), httpStatus: 404) }
            identity = ["request_id": .string(UUID().uuidString), "expected_revision": .number(revision)]
            if snapshot["runtime_generation"] != .null {
                guard case .number(let generation) = snapshot["runtime_generation"],
                      generation.isFinite, generation >= 0, generation.rounded() == generation else {
                    throw ClientError(message: L10n.tr("会话版本快照无效，请检查 Hermes 后端版本", "Invalid session version snapshot. Check your Hermes server version."))
                }
                identity["expected_generation"] = .number(generation)
            }
        }
        try Task.checkCancellation()
        do {
            if let changes {
                var body = changes
                body["profile"] = .string(profile)
                body.merge(identity) { _, value in value }
                _ = try await rest(path, method: "PATCH", body: .object(body))
            } else {
                var query = [URLQueryItem(name: "profile", value: profile)]
                for key in identity.keys.sorted() {
                    let value = identity[key]!
                    let encoded = value.string.isEmpty ? String(format: "%.0f", value.number) : value.string
                    query.append(URLQueryItem(name: key, value: encoded))
                }
                _ = try await rest(path, method: "DELETE", query: query)
            }
        } catch let error as ClientError {
            mutationLogger.error("Session mutation failed: method=\(changes == nil ? "DELETE" : "PATCH", privacy: .public), HTTP \(error.httpStatus ?? 0), snapshot=\(snapshot != nil)")
            guard error.httpStatus == 409 else { throw error }
            throw ClientError(message: L10n.tr("会话修改被拒绝，可能已发生变化或正在使用中；请刷新后重试。\(error.message)", "Session update was rejected because it may have changed or is currently in use. Refresh and try again. \(error.message)"), httpStatus: 409)
        }
    }
    // Nonisolated async work runs on the generic executor, outside the UI actor.
    // History and image responses can contain megabytes of JSON/base64 text.
    nonisolated private static func decodeResponse(_ data: Data) async throws -> JSON {
        try Task.checkCancellation()
        guard let value = try? JSONDecoder().decode(JSON.self, from: data) else {
            throw ClientError(message: L10n.tr("服务接口未返回 JSON，请检查地址或升级 Hermes", "Server endpoint did not return JSON. Check the address or upgrade Hermes."))
        }
        try Task.checkCancellation()
        return value
    }
    nonisolated private static func decodeImageData(_ value: String) async throws -> Data {
        try Task.checkCancellation()
        let data = try RemoteImageDecoder.dataURL(value)
        try Task.checkCancellation()
        return data
    }
    nonisolated private static func decodeFileData(_ value: String) async throws -> Data {
        try Task.checkCancellation()
        let data = try RemoteFileDecoder.dataURL(value)
        try Task.checkCancellation()
        return data
    }
    nonisolated private static func decodeWebSocketFrames(_ message: URLSessionWebSocketTask.Message) async -> [JSON] {
        guard !Task.isCancelled else { return [] }
        let text: String
        switch message {
        case .string(let value): text = value
        case .data(let data): text = String(decoding: data, as: UTF8.self)
        @unknown default: return []
        }
        let decoder = JSONDecoder()
        var frames: [JSON] = []
        for line in text.split(separator: "\n") {
            guard !Task.isCancelled else { return [] }
            if let frame = try? decoder.decode(JSON.self, from: Data(line.utf8)) {
                frames.append(frame)
            }
        }
        return frames
    }
    nonisolated private static func encodeAttachFrame(
        id: String,
        method: String,
        profile: String,
        runtimeID: String,
        filename: String,
        mimeType: String,
        isImage: Bool,
        data: Data
    ) async throws -> String {
        let params = HermesRPCRequest.attachParams(
            profile: profile,
            runtimeID: runtimeID,
            filename: filename,
            mimeType: mimeType,
            isImage: isImage,
            data: data
        )
        return try await encodeRPCFrame(id: id, method: method, params: params)
    }
    nonisolated private static func encodeRPCFrame(id: String, method: String, params: [String: JSON]) async throws -> String {
        try Task.checkCancellation()
        let frame = JSON.object(["jsonrpc": .string("2.0"), "id": .string(id), "method": .string(method), "params": .object(params)])
        let data = try JSONEncoder().encode(frame)
        try Task.checkCancellation()
        return String(decoding: data, as: UTF8.self)
    }
    private func refresh() async throws {
        if let refreshTask { return try await refreshTask.value }
        let token = credentials.refreshToken; let provider = credentials.provider
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            let result = try await self.rest("/auth/native/refresh", method: "POST", body: .object(["refresh_token": .string(token), "provider": .string(provider)]), authenticated: false)
            try await self.setNativeCredentials(result)
        }
        refreshTask = task; defer { refreshTask = nil }; try await task.value
    }
    static func isTransientConnectionError(_ error: Error) -> Bool {
        if let error = error as? ClientError { return error.retryable }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable,
                .internationalRoamingOff, .dataNotAllowed, .callIsActive].contains(error.code)
    }
    func testConnection() async throws -> JSON { try await rest("/api/status") }
    func imageData(for request: RemoteImageRequest) async throws -> Data {
        guard request.conversation.service == service else { throw ClientError(message: L10n.tr("图片所属服务已切换", "The server for this image has changed")) }
        do {
            let result = try await rest("/api/fs/read-data-url", query: [
                URLQueryItem(name: "path", value: request.path),
                URLQueryItem(name: "profile", value: request.conversation.profile),
                URLQueryItem(name: "session_id", value: request.conversation.storedID)
            ])
            return try await Self.decodeImageData(result["dataUrl"].string)
        } catch let error as ClientError {
            switch error.httpStatus {
            case 403: throw ClientError(message: L10n.tr("服务端不允许读取这张图片（HTTP 403）", "Server denied access to this image (HTTP 403)"), httpStatus: 403)
            case 404: throw ClientError(message: L10n.tr("图片已被清理、会话不存在，或此服务尚未提供图片读取接口（HTTP 404）", "Image was removed, session does not exist, or this server does not support image reading (HTTP 404)"), httpStatus: 404)
            case 413: throw ClientError(message: L10n.tr("图片超过服务端预览大小限制（HTTP 413）", "Image exceeds the server preview size limit (HTTP 413)"), httpStatus: 413)
            default: throw error
            }
        }
    }
    /// Same authenticated read as images, but any extension is allowed and the
    /// bytes are returned untouched for the save panel.
    func fileData(for request: RemoteFileRequest) async throws -> Data {
        guard request.conversation.service == service else { throw ClientError(message: L10n.tr("文件所属服务已切换", "The server for this file has changed")) }
        do {
            let result = try await rest("/api/fs/read-data-url", query: [
                URLQueryItem(name: "path", value: request.path),
                URLQueryItem(name: "profile", value: request.conversation.profile),
                URLQueryItem(name: "session_id", value: request.conversation.storedID)
            ])
            return try await Self.decodeFileData(result["dataUrl"].string)
        } catch let error as ClientError {
            switch error.httpStatus {
            case 403: throw ClientError(message: L10n.tr("服务端不允许读取这个文件（HTTP 403）", "Server denied access to this file (HTTP 403)"), httpStatus: 403)
            case 404: throw ClientError(message: L10n.tr("文件已被清理、会话不存在，或此服务尚未提供文件读取接口（HTTP 404）", "File was removed, session does not exist, or this server does not support file reading (HTTP 404)"), httpStatus: 404)
            case 413: throw ClientError(message: L10n.tr("文件超过服务端读取大小限制（HTTP 413）", "File exceeds the server read size limit (HTTP 413)"), httpStatus: 413)
            default: throw error
            }
        }
    }
    func connect() async throws {
        disconnect()
        let status = try await testConnection()
        try Task.checkCancellation()
        var auth: URLQueryItem
        if status["auth_required"].bool {
            guard !credentials.accessToken.isEmpty else { throw ClientError(message: L10n.tr("此服务需要原生登录，请在设置中登录", "This server requires native login. Sign in from Settings.")) }
            let ticket = try await rest("/api/auth/ws-ticket", method: "POST")
            try Task.checkCancellation()
            guard !ticket["ticket"].string.isEmpty else { throw ClientError(message: L10n.tr("缺少 WebSocket 票据，请升级 Hermes", "Missing WebSocket ticket. Please upgrade Hermes.")) }
            auth = URLQueryItem(name: "ticket", value: ticket["ticket"].string)
        } else {
            guard !credentials.sessionToken.isEmpty else { throw ClientError(message: L10n.tr("缺少登录凭据，请在设置中通过浏览器登录", "Missing login credentials. Sign in via browser in Settings.")) }
            auth = URLQueryItem(name: "token", value: credentials.sessionToken)
        }
        try Task.checkCancellation()
        var components = URLComponents(url: url("/api/ws", query: [auth]), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        let ws = session.webSocketTask(with: components.url!); socket = ws; ws.resume()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await ws.receive()
                    guard !Task.isCancelled else { return }
                    let frames = await Self.decodeWebSocketFrames(message)
                    guard let self, !Task.isCancelled, self.socket === ws else { return }
                    for frame in frames {
                        guard !Task.isCancelled, self.socket === ws else { return }
                        self.receive(frame)
                    }
                }
            } catch {
                guard let self, self.socket === ws else { return }
                self.disconnect(); self.onDisconnect?(error)
            }
        }
        do {
            _ = try await execute(.capabilities)
            // Older services do not advertise creation surfaces or parameter schemas; retain legacy defaults.
            createSource = "dashboard"
            createCloseOnDisconnect = false
            usesDurableAdmission = false
            if let contract = try? await execute(.describeRuntime) {
                applyRuntimeContract(contract, omitCloseOnDisconnectIfParametersMissing: true)
            } else if let contract = try? await execute(.describeSession) {
                applyRuntimeContract(contract, omitCloseOnDisconnectIfParametersMissing: false)
            }
        }
        catch { disconnect(); throw ClientError(message: L10n.tr("WebSocket/协议连接失败：\(error.localizedDescription)。请核对 Hermes revision 与认证配置", "WebSocket/protocol connection failed: \(error.localizedDescription). Check your Hermes revision and authentication settings."), retryable: Self.isTransientConnectionError(error)) }
    }
    private func applyRuntimeContract(_ contract: JSON, omitCloseOnDisconnectIfParametersMissing: Bool) {
        if contract["capabilities"].array.contains(.string("durable-admission-v1")) {
            usesDurableAdmission = true
        }
        let create = contract["session_create"]
        if create["sources"].array.contains(.string("gui")) {
            createSource = "gui"
        }
        switch create["parameters"] {
        case .object(let dict) where !dict.isEmpty:
            createCloseOnDisconnect = dict["close_on_disconnect"] != nil ? false : nil
        case .array(let items) where !items.isEmpty:
            createCloseOnDisconnect = items.contains(.string("close_on_disconnect")) ? false : nil
        default:
            createCloseOnDisconnect = omitCloseOnDisconnectIfParametersMissing ? nil : false
        }
    }
    func disconnect() {
        reader?.cancel(); reader = nil; socket?.cancel(with: .goingAway, reason: nil); socket = nil
        let calls = pending; pending.removeAll()
        timeouts.values.forEach { $0.cancel() }; timeouts.removeAll()
        calls.values.forEach { $0.resume(throwing: ClientError(message: L10n.tr("连接中断；发送结果可能未知，请查询历史后再决定是否重发", "Connection interrupted; delivery result may be unknown. Check history before resending."))) }
    }
    func execute(_ request: HermesRPCRequest) async throws -> JSON {
        if case .attach(let profile, let runtimeID, let attachment) = request {
            guard let expectedSocket = socket else { throw ClientError(message: L10n.tr("服务未连接", "Server not connected")) }
            let id = "mac-" + UUID().uuidString
            let method = request.method
            let filename = attachment.name
            let mimeType = attachment.mimeType
            let isImage = attachment.isImage
            let data = attachment.data
            let payload = try await Self.encodeAttachFrame(
                id: id,
                method: method,
                profile: profile,
                runtimeID: runtimeID,
                filename: filename,
                mimeType: mimeType,
                isImage: isImage,
                data: data
            )
            return try await sendEncodedFrame(id: id, payload: payload, expectedSocket: expectedSocket)
        }
        return try await self.request(request.method, request.params)
    }

    func request(_ method: String, _ params: [String: JSON] = [:]) async throws -> JSON {
        guard let expectedSocket = socket else { throw ClientError(message: L10n.tr("服务未连接", "Server not connected")) }
        let id = "mac-" + UUID().uuidString
        let payload = try await Self.encodeRPCFrame(id: id, method: method, params: params)
        return try await sendEncodedFrame(id: id, payload: payload, expectedSocket: expectedSocket)
    }

    private func sendEncodedFrame(id: String, payload: String, expectedSocket: URLSessionWebSocketTask) async throws -> JSON {
        try Task.checkCancellation()
        guard let currentSocket = socket else { throw ClientError(message: L10n.tr("服务未连接", "Server not connected")) }
        guard currentSocket === expectedSocket else {
            throw ClientError(message: L10n.tr("连接中断；发送结果可能未知，请查询历史后再决定是否重发", "Connection interrupted; delivery result may be unknown. Check history before resending."))
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                pending[id] = continuation
                timeouts[id] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(90))
                    guard !Task.isCancelled else { return }
                    self?.finish(id, .failure(ClientError(message: L10n.tr("请求超时，结果未知；不会自动重发", "Request timed out; result unknown and will not resend automatically."))))
                }
                Task { [weak self] in
                    do { try await currentSocket.send(.string(payload)) }
                    catch { self?.finish(id, .failure(error)) }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.finish(id, .failure(CancellationError()))
            }
        }
    }
    func respond(id: String, result: JSON? = nil) async throws {
        guard let socket else { throw ClientError(message: L10n.tr("连接中断，审批尚未提交", "Connection interrupted; approval was not submitted.")) }
        var frame: [String: JSON] = ["jsonrpc": .string("2.0"), "id": .string(id)]
        if let result { frame["result"] = result }
        else { frame["error"] = .object(["code": .number(-32601), "message": .string("HermesMac does not support this server request")]) }
        try await socket.send(.string(String(decoding: JSONEncoder().encode(JSON.object(frame)), as: UTF8.self)))
    }
    private func receive(_ raw: JSON) {
        ordinal += 1
        guard case .object(var fields) = raw else { return }
        fields["_receivedOrdinal"] = .number(ordinal)
        let frame = JSON.object(fields)
        if frame["method"].string == "event", frame["params"]["type"].string == "gateway.ready" {
            let payload = frame["params"]["payload"]
            connectionLogger.notice("gateway.ready: session_authority=\(payload["session_authority"].bool), change_events=\(payload["change_events"].bool)")
        }
        let id = frame["id"].string
        if !id.isEmpty && frame["method"].string.isEmpty {
            if frame["error"] != .null {
                let code = Int(frame["error"]["code"].number)
                if code == -32601 {
                    let authorityUnknown = frame["error"]["data"]["reason"].string == "unknown_method"
                    connectionLogger.notice("RPC -32601: authority_unknown_method_reason=\(authorityUnknown)")
                }
                let reason = frame["error"]["data"]["reason"].string
                finish(id, .failure(ClientError(
                    message: frame["error"]["message"].string,
                    rpcCode: code,
                    rpcReason: reason.isEmpty ? nil : reason
                )))
            }
            else {
                var result = frame["result"]
                if case .object(var object) = result { object["_responseOrdinal"] = .number(ordinal); result = .object(object) }
                finish(id, .success(result))
            }
        } else { onFrame?(frame) }
    }
    private func finish(_ id: String, _ result: Result<JSON, Error>) {
        timeouts.removeValue(forKey: id)?.cancel(); pending.removeValue(forKey: id)?.resume(with: result)
    }
}
