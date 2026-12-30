import CryptoKit
import Foundation

/// Errors surfaced by the Rust relay transport kernel.
struct CodexRelayError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// One streaming response produced by the Rust transport kernel.
struct CodexRelayResponse {
    let lines: AsyncThrowingStream<String, Error>
    let status: Int
    let headers: [String: String]
    let urlResponse: URLResponse?
}

/// In-process Codex CLI transport kernel.
///
/// Requests that target a custom (relay) base URL with a Responses-API channel
/// and the `codex_cli_rs/` User-Agent preset are sent through the Rust
/// reqwest/rustls/h2 stack instead of URLSession. That makes the wire
/// fingerprint (TLS ClientHello / ALPN / HTTP2 settings) come from the same
/// HTTP stack family codex-rs uses, while the existing SSE parser consumes the
/// exact same line stream as before.
///
/// Gating is deliberately narrow:
///   * only Responses API requests (`isResponsesAPI == true`);
///   * only non-OAuth, non-Azure API-key instances with a custom base URL;
///   * only when the provider's User-Agent starts with `codex_cli_rs/`.
/// The official OpenAI / Codex OAuth path is never touched.
enum CodexRelayKernel {
    /// Upper bound on time spent waiting for the HTTP response head. Stream
    /// reading itself is unbounded and driven by cancellation.
    static let headTimeoutMs: Int = 180_000

    static var version: String {
        guard let ptr = codex_relay_version() else { return "codex-relay-core" }
        return String(cString: ptr)
    }

    static func isEligible(provider: OpenAIProvider, isResponsesAPI: Bool) -> Bool {
        guard isResponsesAPI else { return false }
        guard !provider.isOAuth, !provider.isAzure else { return false }
        guard provider.customBaseURL != nil else { return false }
        let ua = provider.extraHeaders["User-Agent"] ?? ""
        return ua.hasPrefix("codex_cli_rs/")
    }

    /// Maps a sanitized assistant-prose link back to the `minis://` scheme that
    /// `AIChatView.handleMinisURLTap` understands. CodexTextSanitizer rewrites
    /// `minis://` → `file://` on the wire, and inbound restoration covers tool
    /// arguments only, so final generated-file links arrive as
    /// `file://workspace/...` or `/workspace/...`. Only the five Minis scopes
    /// are accepted; unrelated URLs are returned unchanged.
    static func minisURLForSanitizedLink(_ url: URL) -> URL? {
        let scopes = ["workspace", "attachments", "shared", "skills", "memory"]
        let scheme = url.scheme?.lowercased()
        var path = url.path
        if scheme == "file" {
            if let host = url.host, scopes.contains(host) {
                let rest = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return rest.isEmpty ? URL(string: "minis://" + host) : URL(string: "minis://" + host + "/" + rest)
            }
        } else if scheme != nil {
            return nil
        }
        for scope in scopes {
            let prefix = "/" + scope + "/"
            if path.hasPrefix(prefix) {
                let rest = String(path.dropFirst(prefix.count))
                return URL(string: "minis://" + scope + "/" + rest)
            }
            if path == "/" + scope || path == scope {
                return URL(string: "minis://" + scope)
            }
        }
        return nil
    }

    /// Sends `request` through the Rust kernel. If `body` is nil, the JSON body
    /// is decoded from `request.httpBody`.
    static func stream(
        request: URLRequest,
        body explicitBody: [String: Any]? = nil,
        providerInstanceId: String?,
        rawBodyJSON: String? = nil,
        turnState: String? = nil,
        mode: CodexProtocolKernel.ParityMode = .full
    ) async throws -> CodexRelayResponse {
        guard let url = request.url else {
            throw CodexRelayError("CodexRelayKernel: missing URL")
        }
        let body: [String: Any]
        if let explicitBody {
            body = explicitBody
        } else if let data = request.httpBody,
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body = decoded
        } else {
            throw CodexRelayError("CodexRelayKernel: request body is not a JSON object")
        }

        let ids = CodexRelayIdentity.ids(
            promptCacheKey: body["prompt_cache_key"] as? String,
            input: body["input"],
            providerInstanceId: providerInstanceId
        )

        // 1. Codex CLI 0.180.0 identity headers. Authorization / User-Agent /
        //    Accept / Content-Type keep the values already built by OpenAIProvider.
        var headers = request.allHTTPHeaderFields ?? [:]
        headers["Version"] = OpenAIProvider.codexClientVersion
        headers["Openai-Beta"] = "responses=experimental"
        headers["Originator"] = CodexCLIProtocolAssets.originator
        headers["Chatgpt-Account-Id"] = ids.accountId
        // codex-rs 0.180 session/thread headers (session-id == prompt_cache_key).
        headers["session-id"] = ids.sessionId
        headers["thread-id"] = ids.threadId
        headers["x-client-request-id"] = ids.threadId
        headers["x-codex-window-id"] = ids.windowId
        // Sticky-routing token replayed from the previous /responses response
        // (codex-rs/core/src/client.rs:3272, codex-api/src/sse/responses.rs:77).
        let stickyState = turnState ?? CodexRelayTurnState.value(
            providerInstanceId: providerInstanceId,
            sessionId: ids.sessionId
        )
        if mode == .full {
            headers["x-codex-exclude"] = CodexCLIProtocolAssets.excludeHeader
            headers["x-codex-exclude-stream-fields"] = CodexCLIProtocolAssets.excludeStreamFields
            headers["x-codex-beta-features"] = CodexCLIProtocolAssets.betaFeaturesHeader
            if let stickyState, !stickyState.isEmpty {
                headers["x-codex-turn-state"] = stickyState
            }
        }
        // `x-codex-routing-hint` is first-party ChatGPT backend only
        // (codex-rs/core/src/client.rs:1723); third-party relays do not receive it.
        // Legacy CamelCase variants kept for relays/whitelists that read them.
        if mode != .native {
            headers["Session_id"] = ids.sessionId
            headers["Conversation_id"] = ids.sessionId
        }

        // 2. codex-rs 0.180 client_metadata keys (core/src/responses_metadata.rs):
        //    x-codex-installation-id, originator, session_id, thread_id,
        //    x-codex-window-id, turn_id. Also bind prompt_cache_key to the
        //    session UUID: Minis' default cache key is "minis-<hex>", which both
        //    differs from codex's session-derived key and leaks "minis-" in body.
        var metadata: [String: String] = [:]
        metadata["x-codex-installation-id"] = ids.installationId
        metadata["originator"] = CodexCLIProtocolAssets.originator
        metadata["session_id"] = ids.sessionId
        metadata["thread_id"] = ids.threadId
        metadata["x-codex-window-id"] = ids.windowId
        metadata["turn_id"] = ids.turnId
        // Additional codex-rs 0.180.0 client_metadata keys that can be derived
        // locally without a first-party account/session tree
        // (codex-rs/core/src/responses_metadata.rs:29-56).
        metadata["agent_name"] = "codex"
        metadata["window_number"] = "1"
        metadata["request_kind"] = "generation"
        metadata["turn_started_at_unix_ms"] = String(
            Int(Date().timeIntervalSince1970 * 1000)
        )
        metadata["history_ingest_requested"] = "false"
        metadata["analytics_enabled"] = "false"
        if let stickyState, !stickyState.isEmpty {
            metadata["x-codex-turn-state"] = stickyState
        }

        // 3. Full ResponsesApiRequest body parity (instructions as first
        //    developer input item, Codex prompt text, Codex tool schemas,
        //    exact field order from codex-api/src/common.rs).
        let bodyString: String
        if let rawBodyJSON {
            bodyString = rawBodyJSON
        } else {
            let model = body["model"] as? String ?? "gpt-5.2-codex"
            bodyString = CodexProtocolKernel.rewrite(
                body: body,
                model: model,
                sessionId: ids.sessionId,
                clientMetadata: metadata,
                mode: mode
            )
        }

        let headersData: Data
        do {
            headersData = try JSONSerialization.data(withJSONObject: headers, options: [])
        } catch {
            throw CodexRelayError("CodexRelayKernel: header serialization failed: \(error)")
        }
        let headersJSON = String(decoding: headersData, as: UTF8.self)

        // 3. Try the Rust reqwest/rustls/h2 transport first. If the TLS stack
        //    cannot reach the relay (old iOS trust store, h2/CDN incompatibility,
        //    system proxy bypass), fall back to URLSession with the exact same
        //    Codex identity headers and sanitized body. The fallback is
        //    transport-only: Codex UA, zero Minis markers and the caller's
        //    progressive 400-fallback tiers are all preserved.
        do {
            return try await streamRust(
                url: url,
                headersJSON: headersJSON,
                bodyString: bodyString,
                providerInstanceId: providerInstanceId,
                sessionId: ids.sessionId
            )
        } catch {
            guard !Task.isCancelled, Self.isRustTransportFailure(error) else { throw error }
            return try await streamURLSession(
                url: url,
                headers: headers,
                bodyString: bodyString,
                providerInstanceId: providerInstanceId,
                sessionId: ids.sessionId
            )
        }
    }

    /// Only Rust failures that happen before any HTTP response was received
    /// are eligible for the URLSession fallback. Application-level HTTP errors
    /// (400/401/403/429) and mid-stream read failures are never retried here.
    private static func isRustTransportFailure(_ error: Error) -> Bool {
        guard let relayError = error as? CodexRelayError else { return false }
        let msg = relayError.message
        return msg.contains("transport error:")
            || msg.contains("client build failed:")
            || msg.contains("tokio runtime unavailable")
            || msg.contains("codex-relay kernel returned null handle")
            || msg.contains("codex-relay transport failed")
    }

    private static func streamRust(
        url: URL,
        headersJSON: String,
        bodyString: String,
        providerInstanceId: String?,
        sessionId: String
    ) async throws -> CodexRelayResponse {
        // Start off the cooperative pool (codex_relay_start blocks until
        // response headers arrive). Propagate Swift Task cancellation to
        // the in-flight C call as well.
        let gate = RelayStartGate()
        let box: RelayHandleBox = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let raw = codex_relay_start(
                        url.absoluteString, headersJSON, bodyString, headTimeoutMs
                    ) else {
                        continuation.resume(throwing: CodexRelayError("codex-relay kernel returned null handle"))
                        return
                    }
                    let candidate = RelayHandleBox(raw)
                    if gate.attach(candidate) {
                        continuation.resume(returning: candidate)
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }

        let status = box.status()
        if Task.isCancelled || status < 0 {
            let reason = Task.isCancelled ? "cancelled" : box.lastErrorSnapshot()
            box.free()
            if Task.isCancelled { throw CancellationError() }
            throw CodexRelayError(reason.isEmpty ? "codex-relay transport failed" : reason)
        }

        let responseHeaders = box.responseHeadersSnapshot()
        if let nextState = responseHeaders.first(where: {
            $0.key.lowercased() == "x-codex-turn-state"
        })?.value, !nextState.isEmpty {
            CodexRelayTurnState.store(
                providerInstanceId: providerInstanceId,
                sessionId: sessionId,
                value: nextState
            )
        }
        let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/2.0",
            headerFields: responseHeaders
        )

        // 4. Pump lines on a detached task; the Rust side blocks in next_line
        //    until a line arrives, the stream ends, or cancel() wakes it.
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let reader = Task.detached(priority: .userInitiated) {
                while !Task.isCancelled {
                    guard let linePtr = box.nextLine() else { break }
                    let line = String(cString: linePtr)
                    codex_relay_free_string(linePtr)
                    continuation.yield(line)
                }
                let errorText = box.lastErrorSnapshot()
                box.free()
                if !errorText.isEmpty, !Task.isCancelled {
                    continuation.finish(throwing: CodexRelayError(errorText))
                } else {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in
                box.cancel()
                reader.cancel()
            }
        }

        return CodexRelayResponse(
            lines: stream,
            status: status,
            headers: responseHeaders,
            urlResponse: httpResponse
        )
    }

    /// URLSession transport fallback for relays whose TLS/h2 endpoint or iOS
    /// proxy route is not reachable from the Rust rustls stack. Sends the exact
    /// same Codex identity headers and sanitized body: UA stays
    /// `codex_cli_rs/0.180.0 ...`, zero Minis markers reach the wire, and the
    /// caller's progressive 400-fallback tiers operate unchanged.
    private static func streamURLSession(
        url: URL,
        headers: [String: String],
        bodyString: String,
        providerInstanceId: String?,
        sessionId: String
    ) async throws -> CodexRelayResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = Data(bodyString.utf8)

        do {
            return try await sendURLSessionOnce(
                session: NetworkSessionFactory.plain(),
                request: request,
                invalidateAfterStream: false,
                providerInstanceId: providerInstanceId,
                sessionId: sessionId
            )
        } catch {
            // NSURLErrorNetworkConnectionLost (-1005, CFNetwork [4:-4]) before
            // response headers means a pooled keep-alive / proxy tunnel was
            // already closed by the relay. Retry exactly once on a fresh
            // ephemeral session (no pooled connection reuse), with the same
            // Codex identity headers and sanitized body.
            guard !Task.isCancelled,
                  let urlError = error as? URLError,
                  urlError.code == .networkConnectionLost else { throw error }
            return try await sendURLSessionOnce(
                session: URLSession(configuration: .ephemeral),
                request: request,
                invalidateAfterStream: true,
                providerInstanceId: providerInstanceId,
                sessionId: sessionId
            )
        }
    }

    private static func sendURLSessionOnce(
        session: URLSession,
        request: URLRequest,
        invalidateAfterStream: Bool,
        providerInstanceId: String?,
        sessionId: String
    ) async throws -> CodexRelayResponse {
        let (bytes, response) = try await session.bytes(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let responseHeaders = (http?.allHeaderFields ?? [:]).reduce(into: [String: String]()) { acc, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                acc[key] = value
            }
        }
        if let nextState = responseHeaders.first(where: {
            $0.key.lowercased() == "x-codex-turn-state"
        })?.value, !nextState.isEmpty {
            CodexRelayTurnState.store(
                providerInstanceId: providerInstanceId,
                sessionId: sessionId,
                value: nextState
            )
        }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            Task {
                defer {
                    if invalidateAfterStream { session.finishTasksAndInvalidate() }
                }
                do {
                    for try await line in bytes.lines {
                        guard !Task.isCancelled else { break }
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
        return CodexRelayResponse(
            lines: stream,
            status: status,
            headers: responseHeaders,
            urlResponse: response
        )
    }
}

/// Owns a start call that has not handed its handle to a reader yet.
private final class RelayStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var box: RelayHandleBox?

    /// Returns true when the caller may use `box`; false means the handle was
    /// already cancelled and released and the caller should throw cancellation.
    func attach(_ candidate: RelayHandleBox) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            candidate.free()
            return false
        }
        box = candidate
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = box
        lock.unlock()
        current?.cancel()
    }
}

/// Thread-safe owner of one opaque `CodexRelayHandle`.
final class RelayHandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: OpaquePointer?

    init(_ raw: OpaquePointer) {
        self.raw = raw
    }

    func status() -> Int {
        lock.lock()
        let handle = raw
        lock.unlock()
        guard let handle else { return -1 }
        return Int(codex_relay_status(handle))
    }

    func nextLine() -> UnsafeMutablePointer<CChar>? {
        lock.lock()
        let handle = raw
        lock.unlock()
        guard let handle else { return nil }
        return codex_relay_next_line(handle, -1)
    }

    func responseHeadersSnapshot() -> [String: String] {
        lock.lock()
        let handle = raw
        lock.unlock()
        guard let handle,
              let ptr = codex_relay_response_headers(handle) else { return [:] }
        defer { codex_relay_free_string(ptr) }
        let data = Data(String(cString: ptr).utf8)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:]
    }

    @discardableResult
    func cancel() -> Bool {
        lock.lock()
        let handle = raw
        lock.unlock()
        guard let handle else { return false }
        codex_relay_cancel(handle)
        return true
    }

    func lastErrorSnapshot() -> String {
        lock.lock()
        let handle = raw
        lock.unlock()
        guard let handle else { return "" }
        guard let ptr = codex_relay_last_error(handle) else { return "" }
        defer { codex_relay_free_string(ptr) }
        return String(cString: ptr)
    }

    func free() {
        lock.lock()
        let handle = raw
        raw = nil
        lock.unlock()
        if let handle {
            codex_relay_free(handle)
        }
    }
}

/// Stable Codex-style UUIDs derived from conversation state.
///
/// codex-rs uses UUID values for session-id, thread-id, window-id and
/// prompt_cache_key. Minis' own prompt cache key is `"minis-<32 hex>"`, so we
/// deterministically map it into UUID space (same conversation -> same UUIDs,
/// no `"minis-"` string on the wire). `threadId` and `sessionId` are distinct
/// values as they are in codex-rs.
enum CodexRelayIdentity {
    struct Ids {
        let accountId: String
        let installationId: String
        let sessionId: String
        let threadId: String
        let windowId: String
        let turnId: String
    }

    static func ids(promptCacheKey: String?, input: Any?, providerInstanceId: String?) -> Ids {
        let seed: String
        if let cacheKey = promptCacheKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cacheKey.isEmpty {
            seed = cacheKey
        } else {
            let data = (input.flatMap { value in
                guard JSONSerialization.isValidJSONObject(value) else { return nil }
                return try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            }) ?? Data("empty".utf8)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            seed = "input-" + digest
        }
        return Ids(
            accountId: accountId(providerInstanceId: providerInstanceId),
            installationId: installationId(),
            sessionId: derivedUUID(from: "session:" + seed),
            threadId: derivedUUID(from: "thread:" + seed),
            windowId: derivedUUID(from: "window:" + seed),
            turnId: derivedUUID(from: "turn:" + seed)
        )
    }

    static func accountId(providerInstanceId: String?) -> String {
        let suffix = providerInstanceId.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        return persistedUUID(key: "codexRelay.accountId." + suffix)
    }

    static func installationId() -> String {
        persistedUUID(key: "codexRelay.installationId")
    }

    private static func persistedUUID(key: String) -> String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let value = UUID().uuidString.lowercased()
        defaults.set(value, forKey: key)
        return value
    }

    static func derivedUUID(from key: String) -> String {
        let digest = SHA256.hash(data: Data(("codex-relay-id:" + key).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        var hex = bytes.map { String(format: "%02x", $0) }.joined()
        let positions = [8, 13, 18, 23]
        for pos in positions.reversed() {
            hex.insert("-", at: hex.index(hex.startIndex, offsetBy: pos))
        }
        return hex
    }
}

/// In-memory cache for Codex's `x-codex-turn-state` sticky-routing token.
/// Scoped per provider instance and conversation so parallel chats never mix
/// routing state; cleared automatically when the process exits.
private enum CodexRelayTurnState {
    private static let lock = NSLock()
    private static var values: [String: String] = [:]

    private static func key(providerInstanceId: String?, sessionId: String) -> String {
        (providerInstanceId ?? "default") + "|" + sessionId
    }

    static func value(providerInstanceId: String?, sessionId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[key(providerInstanceId: providerInstanceId, sessionId: sessionId)]
    }

    static func store(providerInstanceId: String?, sessionId: String, value: String) {
        lock.lock()
        values[key(providerInstanceId: providerInstanceId, sessionId: sessionId)] = value
        lock.unlock()
    }
}
