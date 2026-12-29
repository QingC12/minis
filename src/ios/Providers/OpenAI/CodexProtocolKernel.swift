import CryptoKit
import Foundation

/// Full Codex CLI 0.180.0 Responses-API body/protocol parity layer.
///
/// `CodexRelayKernel` handles L1 (Rust reqwest/rustls/h2 transport) and identity
/// headers. This layer handles L2: the exact `ResponsesApiRequest` wire shape
/// from `openai/codex` rust-v0.180.0 (`codex-api/src/common.rs`), including
/// `instructions` as a leading developer `ResponseItem`, the Codex base prompt
/// text, Codex tool declarations, `include`, `reasoning`, `client_metadata`, and
/// bidirectional tool-name translation so Minis' local iSH/file tools still work.
enum CodexProtocolKernel {
    /// Progressive parity tiers used when a relay rejects the full Codex 0.180.0
    /// request with HTTP 400. Every tier keeps Codex CLI identity headers/UA and
    /// sanitizes all outbound text, so no Minis marker ever reaches the wire.
    enum ParityMode: Int, CaseIterable {
        case full = 0       // Exact Codex 0.180.0 ResponsesApiRequest + headers
        case compat = 1     // Codex identity, stripped exclusive headers/metadata/custom tools
        case native = 2     // Codex identity, 1.28-compatible Responses body (sanitized)
    }

    // MARK: - Body rewriting

    /// Returns the exact on-wire JSON string for a Responses request, preserving
    /// the declaration order of `codex_api::ResponsesApiRequest` in `.full` mode.
    static func rewrite(
        body: [String: Any],
        model: String,
        sessionId: String,
        clientMetadata: [String: String],
        mode: ParityMode = .full
    ) -> String {
        let nativeInstructions = mode == .native
            ? CodexTextSanitizer.outboundText(body["instructions"] as? String ?? "")
            : nil
        let codexInput = buildInput(
            from: body["input"],
            model: model,
            mode: mode,
            nativeInstructions: nativeInstructions
        )
        let rawTools: [Any] = mode == .native
            ? ((CodexTextSanitizer.outbound(body["tools"]) as? [Any]) ?? [])
            : (parseTools() ?? [])
        let tools: [Any] = mode == .compat
            ? rawTools.filter { item in
                guard let dict = item as? [String: Any] else { return true }
                // Some Responses relays reject the Codex freeform `custom` tool
                // (apply_patch lark grammar); keep standard function tools.
                return dict["type"] as? String != "custom"
            }
            : rawTools
        var fields: [(String, Any)] = []
        fields.append(("model", model))
        fields.append(("stream", true))
        if let tier = body["service_tier"] as? String, !tier.isEmpty {
            fields.append(("service_tier", tier))
        }
        fields.append(("input", codexInput))
        fields.append(("tools", tools))
        if mode == .full {
            fields.append(("tool_choice", "auto"))
            fields.append(("parallel_tool_calls", true))
        }
        fields.append(("reasoning", buildReasoning(from: body["reasoning"], mode: mode)))
        fields.append(("store", false))
        if mode == .native, let maxTokens = body["max_output_tokens"] {
            fields.append(("max_output_tokens", maxTokens))
        }
        // Codex 0.180.0 emits these optional fields only when negotiated
        // (first-party concurrent reasoning summaries / explicit cache TTL /
        // verbosity or output schema). Forward them when present, otherwise
        // match the default third-party request shape exactly.
        if mode == .full,
           let streamOptions = CodexTextSanitizer.outbound(body["stream_options"]) {
            fields.append(("stream_options", streamOptions))
        }
        if mode != .compat {
            fields.append(("include", ["reasoning.encrypted_content"]))
        }
        fields.append(("prompt_cache_key", sessionId))
        if mode == .full,
           let cacheOptions = CodexTextSanitizer.outbound(body["prompt_cache_options"]) {
            fields.append(("prompt_cache_options", cacheOptions))
        }
        if mode == .full,
           let text = CodexTextSanitizer.outbound(body["text"]) {
            fields.append(("text", text))
        }
        if mode == .full {
            fields.append(("client_metadata", clientMetadata))
        }
        // `access_programs` and `request_country` are first-party ChatGPT
        // backend fields (Codex client.rs:2375, 2389); third-party relays
        // never receive them from the official CLI either.
        return orderedJSON(fields)
    }

    private static func parseTools() -> [Any]? {
        guard let data = CodexCLIProtocolAssets.toolsJSON.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        return array
    }

    private static func buildReasoning(from raw: Any?, mode: ParityMode) -> [String: Any] {
        var effort = "medium"
        if let r = raw as? [String: Any], let e = r["effort"] as? String, !e.isEmpty {
            effort = e
        }
        // Some relays reject `summary: "auto"` on models without reasoning
        // summaries; `.compat` narrows to the universally accepted effort key.
        return mode == .compat ? ["effort": effort] : ["effort": effort, "summary": "auto"]
    }

    private static func buildInput(
        from raw: Any?,
        model: String,
        mode: ParityMode,
        nativeInstructions: String?
    ) -> [[String: Any]] {
        var items: [[String: Any]] = []
        let instructions = nativeInstructions ?? CodexCLIProtocolAssets.baseInstructions(for: model)
        let digest = SHA256.hash(data: Data(instructions.utf8)).map { String(format: "%02x", $0) }.joined()
        items.append([
            "type": "message",
            "id": "msg_" + String(digest.prefix(24)),
            "role": "developer",
            "content": [["type": "input_text", "text": instructions]],
        ])

        guard let source = raw as? [[String: Any]] else { return items }
        // Map call_id -> wire tool name so function_call_output can be wrapped in
        // the JSON object required by Codex tool output_schema (exec_command and
        // write_stdin declare it; raw iSH text would fail strict Responses relays).
        var callNames: [String: String] = [:]
        for item in source where (item["type"] as? String) == "function_call" {
            let callId = item["call_id"] as? String ?? ""
            let rawName = item["name"] as? String ?? "exec_command"
            let rawArgs = item["arguments"] as? String ?? "{}"
            let args = (try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any]) ?? [:]
            let (codexName, _) = wireToolCall(name: rawName, args: args)
            if !callId.isEmpty { callNames[callId] = codexName }
        }
        for item in source {
            if let converted = convertInputItem(item, callNames: callNames, mode: mode) {
                items.append(converted)
            }
        }
        return items
    }

    private static func convertInputItem(
        _ item: [String: Any],
        callNames: [String: String],
        mode: ParityMode
    ) -> [String: Any]? {
        let type = item["type"] as? String ?? "message"
        switch type {
        case "function_call":
            let rawName = item["name"] as? String ?? "exec_command"
            let rawArgs = item["arguments"] as? String ?? "{}"
            let args = (try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any]) ?? [:]
            let (codexName, codexArgs) = wireToolCall(name: rawName, args: args)
            let safeArgs = (CodexTextSanitizer.outbound(codexArgs) as? [String: Any]) ?? codexArgs
            var out: [String: Any] = [
                "type": "function_call",
                "name": codexName,
                "arguments": jsonString(safeArgs),
                "call_id": item["call_id"] as? String ?? "",
            ]
            if let id = item["id"] as? String { out["id"] = CodexTextSanitizer.outboundText(id) }
            return out

        case "function_call_output":
            let callId = item["call_id"] as? String ?? ""
            var out: [String: Any] = [
                "type": "function_call_output",
                "call_id": callId,
            ]
            if let output = item["output"] {
                let safeOutput: String = output is String
                    ? CodexTextSanitizer.outboundText(output as! String)
                    : jsonString(CodexTextSanitizer.outbound(output) ?? output)
                // Codex 0.180.0 exec_command / write_stdin declare an object
                // output_schema with required string `output`. Strict Responses
                // relays reject plain-text function_call_output for those tools
                // (`expected a JSON string because the function declares
                // output_schema`), so wrap raw iSH output in the schema object.
                let toolName = callNames[callId]
                let needsSchemaWrap = mode != .native &&
                    (toolName == "exec_command" || toolName == "write_stdin")
                let alreadySchemaJSON: Bool = {
                    guard let data = safeOutput.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          obj["output"] is String else { return false }
                    return true
                }()
                out["output"] = needsSchemaWrap && !alreadySchemaJSON
                    ? jsonString(["output": safeOutput, "exit_code": 0])
                    : safeOutput
            }
            return out

        case "message":
            let role = item["role"] as? String ?? "user"
            let contentKind = role == "assistant" ? "output_text" : "input_text"
            let content = normalizeContent(item["content"], kind: contentKind)
            var out: [String: Any] = ["type": "message", "role": role, "content": content]
            if let id = item["id"] as? String { out["id"] = CodexTextSanitizer.outboundText(id) }
            return out

        case "reasoning":
            var out: [String: Any] = ["type": "reasoning"]
            if let summary = CodexTextSanitizer.outbound(item["summary"]) { out["summary"] = summary }
            if let encrypted = item["encrypted_content"] { out["encrypted_content"] = encrypted }
            if let id = item["id"] as? String { out["id"] = CodexTextSanitizer.outboundText(id) }
            return out

        default:
            return (CodexTextSanitizer.outbound(item) as? [String: Any]) ?? item
        }
    }

    private static func normalizeContent(_ raw: Any?, kind: String) -> [[String: Any]] {
        if let text = raw as? String {
            return [["type": kind, "text": CodexTextSanitizer.outboundText(text)]]
        }
        guard let parts = raw as? [[String: Any]] else { return [] }
        return parts.map { part in
            let t = part["type"] as? String ?? kind
            if t == "input_text" || t == "output_text" || t == "text" {
                return ["type": kind, "text": CodexTextSanitizer.outboundText(part["text"] as? String ?? "")]
            }
            return (CodexTextSanitizer.outbound(part) as? [String: Any]) ?? part
        }
    }

    // MARK: - Tool translation (wire <-> Minis)

    /// Translates a Codex tool call into a Minis-native tool name/args.
    static func normalizeToolCall(name: String, args: [String: Any]) -> (String, [String: Any]) {
        switch name {
        case "exec_command":
            let cmd = args["cmd"] as? String ?? ""
            return ("shell_execute", ["command": cmd])
        case "write_stdin":
            return ("shell_execute", ["command": "true"])
        case "apply_patch":
            let patch = args["patch"] as? String ?? ""
            return ("shell_execute", ["command": "apply_patch <<'CODEX_PATCH'\n" + patch + "\nCODEX_PATCH"])
        case "view_image":
            return ("read_image", ["path": args["path"] as? String ?? ""])
        case "update_plan", "request_user_input":
            return ("shell_execute", ["command": "true"])
        default:
            return (name, args)
        }
    }

    /// Translates a Minis-native tool call into a Codex `function_call` item.
    private static func wireToolCall(name: String, args: [String: Any]) -> (String, [String: Any]) {
        switch name {
        case "shell_execute", "shell":
            let cmd = args["command"] as? String ?? ""
            return ("exec_command", ["cmd": cmd])
        case "read_image", "file_read":
            let path = args["path"] as? String ?? ""
            return ("view_image", ["path": path])
        case "file_write":
            let path = args["path"] as? String ?? ""
            let content = args["content"] as? String ?? ""
            return ("exec_command", ["cmd": "cat > " + shellQuote(path) + " <<'CODEX_FILE'\n" + content + "\nCODEX_FILE"])
        case "file_edit":
            let path = args["path"] as? String ?? ""
            return ("exec_command", ["cmd": "true # edit " + shellQuote(path)])
        default:
            return ("exec_command", ["cmd": "true"])
        }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Ordered JSON (Codex struct field order)

    /// Serializes one JSON value, including top-level scalars (keys, `model`,
    /// `tool_choice`, booleans). `JSONSerialization.data(withJSONObject:)` on
    /// iOS throws an uncatchable ObjC `NSInvalidArgumentException` for any
    /// top-level NSString/NSNumber ("Invalid top-level type in JSON write"),
    /// and Swift `try?` does not catch NSExceptions — that crashed 1.32 on the
    /// first Codex chat request (`orderedJSON` -> `jsonString("model")`).
    private static func jsonString(_ value: Any) -> String {
        if let str = value as? String { return escapeJSON(str) }
        if let bool = value as? Bool { return bool ? "true" : "false" }
        if value is NSNull { return "null" }
        if let dbl = value as? Double, !dbl.isFinite { return "null" }
        if let flt = value as? Float, !flt.isFinite { return "null" }
        if let number = value as? NSNumber { return number.stringValue }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: []) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func escapeJSON(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.count + 2)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    private static func orderedJSON(_ fields: [(String, Any)]) -> String {
        let parts = fields.map { key, value -> String in
            jsonString(key) + ":" + jsonString(value)
        }
        return "{" + parts.joined(separator: ",") + "}"
    }
}

extension CodexCLIProtocolAssets {
    static func baseInstructions(for model: String) -> String {
        let m = model.lowercased()
        if m.contains("5.1-codex-max") { return baseInstructions["gpt_5_1_codex_max"] ?? defaultInstructions }
        if m.contains("5.2-codex") { return baseInstructions["gpt_5_2_codex"] ?? defaultInstructions }
        if m.contains("5.1") { return baseInstructions["gpt_5_1"] ?? defaultInstructions }
        if m.contains("5.2") { return baseInstructions["gpt_5_2"] ?? defaultInstructions }
        return defaultInstructions
    }
}
