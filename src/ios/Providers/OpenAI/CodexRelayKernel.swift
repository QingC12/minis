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
        CodexMinisLinkMapper.minisURL(url)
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

        // [T-codex-session-monotonic] Keep the user's Minis conversation intact
        // while presenting every relay with a strictly monotonic Codex session:
        // the relay session UUID rotates only when the outbound history or
        // prefix actually rewrites (provider switch, compaction, frozen trim,
        // offload, instructions/tools change). Within one generation, input
        // items only append, so the relay's prefix cache stays warm and it
        // never sees a "history regression / sliding-window prefix rewrite".
        let baseKey = CodexRelayIdentity.baseKey(
            promptCacheKey: body["prompt_cache_key"] as? String,
            input: body["input"]
        )
        let generation = CodexRelaySessionGeneration.next(
            providerInstanceId: providerInstanceId,
            baseKey: baseKey,
            mode: mode.rawValue,
            historyCount: (body["input"] as? [Any])?.count ?? 0,
            prefixSignature: CodexRelayIdentity.prefixSignature(body: body)
        )
        let ids = CodexRelayIdentity.ids(
            promptCacheKey: baseKey,
            input: body["input"],
            providerInstanceId: providerInstanceId,
            mode: mode.rawValue,
            generation: generation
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

        // 3. [T-codex-fingerprint-parity] Rust reqwest/rustls/h2 is the SOLE
        //    transport for Codex relay channels. URLSession uses iOS
        //    SecureTransport with an entirely different TLS ClientHello and H2
        //    SETTINGS fingerprint than desktop codex-rs, so the 1.36 fallback
        //    is disabled: any Rust transport failure surfaces to the caller
        //    instead of silently switching to an iOS-fingerprinted stack.
        return try await streamRust(
            url: url,
            headersJSON: headersJSON,
            bodyString: bodyString,
            providerInstanceId: providerInstanceId,
            sessionId: ids.sessionId
        )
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

/// Tracks the monotonic generation of each relay session. A generation starts
/// at 0 and increments only when the same Minis conversation sends a shortened
/// history or a rewritten prefix. Session UUIDs are derived from
/// `(provider, baseKey, mode, generation)`, so within a generation the relay
/// sees pure append-only history and keeps its prefix cache; when history is
/// rewritten the relay sees a fresh session instead of a regression.
private enum CodexRelaySessionGeneration {
    struct State {
        let generation: Int
        let historyCount: Int
        let prefixSignature: String
    }

    private static let lock = NSLock()
    private static var last: [String: State] = [:]

    static func next(
        providerInstanceId: String?,
        baseKey: String,
        mode: Int,
        historyCount: Int,
        prefixSignature: String
    ) -> Int {
        let provider = providerInstanceId ?? "default"
        let key = "\(provider)|\(baseKey)|\(mode)"
        lock.lock()
        defer { lock.unlock() }
        if let prev = last[key],
           historyCount >= prev.historyCount,
           prefixSignature == prev.prefixSignature {
            return prev.generation
        }
        let generation = (last[key]?.generation ?? -1) + 1
        last[key] = State(
            generation: generation,
            historyCount: historyCount,
            prefixSignature: prefixSignature
        )
        return generation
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

    static func baseKey(promptCacheKey: String?, input: Any?) -> String {
        if let cacheKey = promptCacheKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cacheKey.isEmpty {
            return cacheKey
        }
        let data = (input.flatMap { value in
            guard JSONSerialization.isValidJSONObject(value) else { return nil }
            return try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        }) ?? Data("empty".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "input-" + digest
    }

    /// Fingerprint of the part of the request that must stay byte-stable for
    /// the relay's prefix cache: instructions, tool declarations and the first
    /// input item. Any change here means the prefix was rewritten.
    static func prefixSignature(body: [String: Any]) -> String {
        let firstInput: Any = (body["input"] as? [Any])?.first ?? NSNull()
        let seed: [String: Any] = [
            "instructions": body["instructions"] ?? NSNull(),
            "tools": body["tools"] ?? NSNull(),
            "first_input": firstInput,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: seed, options: [.sortedKeys]) else {
            return "unserializable"
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func ids(
        promptCacheKey: String?,
        input: Any?,
        providerInstanceId: String?,
        mode: Int = 0,
        generation: Int = 0
    ) -> Ids {
        let base = baseKey(promptCacheKey: promptCacheKey, input: input)
        let provider = providerInstanceId ?? "default"
        let seed = "\(base)|p\(provider)|m\(mode)|g\(generation)"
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
