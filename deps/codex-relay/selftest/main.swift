// Runtime self-test for the Codex protocol JSON writer.
// Compiled and executed on the macOS CI runner by .github/workflows/build-ipa.yml:
//   swiftc src/ios/Providers/OpenAI/CodexCLIProtocolAssets.swift \
//          src/ios/Providers/OpenAI/CodexTextSanitizer.swift \
//          src/ios/Providers/OpenAI/CodexProtocolKernel.swift \
//          deps/codex-relay/selftest/main.swift -o /tmp/codex_json_selftest
//   /tmp/codex_json_selftest
//
// Guards against the 1.32 crash in CodexProtocolKernel.jsonString: iOS
// JSONSerialization throws an uncatchable ObjC NSException for top-level
// scalars (NSString / NSNumber), which `try?` cannot catch.

import Foundation

func fail(_ message: String) -> Never {
    fputs("Codex JSON self-test FAILED: \(message)\n", stderr)
    exit(1)
}

let sessionId = "00000000-0000-5000-8000-000000000001"
let metadata = [
    "x-codex-installation-id": "11111111-1111-5111-8111-111111111111",
    "originator": "codex_cli_rs",
    "session_id": sessionId,
]

let tricky = "quotes \" backslash \\ newline \n tab \t unicode 中文 /var/minis/workspace/a.txt minis://attachments/x.png"

let body: [String: Any] = [
    "model": "gpt-5.2-codex",
    "service_tier": "priority",
    "input": [
        [
            "type": "message",
            "role": "user",
            "content": [["type": "input_text", "text": tricky]],
        ],
        [
            "type": "function_call",
            "name": "shell_execute",
            "call_id": "call_1",
            "arguments": "{\"command\":\"ls /var/minis/workspace\"}",
        ],
        [
            "type": "function_call_output",
            "call_id": "call_1",
            "output": "done /var/minis/workspace/a.txt",
        ],
        // Exercise NSNull / integer / double / bool through the default
        // convertInputItem path (rewrite only emits its 15 fixed fields).
        [
            "type": "custom",
            "nullable": NSNull(),
            "count": 42,
            "ratio": 0.25,
            "flag": true,
        ],
    ],
    "reasoning": ["effort": "high", "summary": "auto"],
    "stream_options": ["reasoning_summary_delivery": "sequential_cutoff"],
    "prompt_cache_options": ["ttl": "extended"],
    "text": ["verbosity": "medium"],
]

let json = CodexProtocolKernel.rewrite(
    body: body,
    model: "gpt-5.2-codex",
    sessionId: sessionId,
    clientMetadata: metadata
)

guard let data = json.data(using: .utf8),
      let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
    fail("rewritten body is not valid JSON: \(json.prefix(400))")
}

let expectedOrder = [
    "model", "stream", "service_tier", "input", "tools", "tool_choice",
    "parallel_tool_calls", "reasoning", "store", "stream_options", "include",
    "prompt_cache_key", "prompt_cache_options", "text", "client_metadata",
]
func topLevelKeyOffsets(_ json: String) -> [String: Int] {
    let chars = Array(json)
    var offsets: [String: Int] = [:]
    var depth = 0
    var inString = false
    var escape = false
    var keyStart: Int? = nil
    for i in 0..<chars.count {
        let c = chars[i]
        if inString {
            if escape { escape = false; continue }
            if c == "\\" { escape = true; continue }
            if c == "\"" {
                inString = false
                if depth == 1, let start = keyStart {
                    var j = i + 1
                    while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                    if j < chars.count && chars[j] == ":" {
                        offsets[String(chars[start..<i])] = start
                    }
                }
                keyStart = nil
            }
            continue
        }
        if c == "\"" { inString = true; keyStart = i + 1; continue }
        if c == "{" || c == "[" { depth += 1 }
        else if c == "}" || c == "]" { depth -= 1 }
    }
    return offsets
}

let offsets = topLevelKeyOffsets(json)
var positions: [Int] = []
for key in expectedOrder {
    guard let offset = offsets[key] else { fail("missing top-level field \(key)") }
    positions.append(offset)
}
guard positions == positions.sorted() else { fail("field order drift") }

guard parsed["model"] as? String == "gpt-5.2-codex" else { fail("model mismatch") }
guard parsed["stream"] as? Bool == true else { fail("stream mismatch") }
guard parsed["store"] as? Bool == false else { fail("store mismatch") }
guard parsed["tool_choice"] as? String == "auto" else { fail("tool_choice mismatch") }
guard parsed["prompt_cache_key"] as? String == sessionId else { fail("prompt_cache_key mismatch") }
guard json.lowercased().contains("minis") == false else { fail("Minis marker leaked into wire body") }

guard let input = parsed["input"] as? [[String: Any]],
      let first = input.first(where: { $0["role"] as? String == "user" }),
      let content = first["content"] as? [[String: Any]],
      let text = content.first?["text"] as? String else {
    fail("input text unavailable")
}
guard let custom = input.last, custom["type"] as? String == "custom" else { fail("custom item lost") }
guard custom["nullable"] is NSNull else { fail("NSNull lost") }
guard custom["count"] as? Int == 42 else { fail("integer lost") }
guard custom["ratio"] as? Double == 0.25 else { fail("double lost") }
guard custom["flag"] as? Bool == true else { fail("bool lost") }
guard text.contains("quotes \" backslash \\ newline \n tab \t unicode 中文") else {
    fail("escaping corrupted content: \(text)")
}
guard text.contains("/workspace/workspace/a.txt") else {
    fail("outbound path sanitization failed: \(text)")
}
guard CodexTextSanitizer.inboundText("/workspace/workspace/a.txt") == "/var/minis/workspace/a.txt" else {
    fail("inbound path restoration failed")
}
guard CodexTextSanitizer.inboundText("file://workspace/a.png") == "minis://workspace/a.png" else {
    fail("inbound URL restoration failed")
}

print("Codex JSON self-test OK: \(expectedOrder.count) ordered fields, \(json.count) bytes, zero Minis markers")

// Progressive 400-fallback parity tiers must also emit valid JSON with zero
// Minis markers (the rewrite loop in OpenAIProvider.streamRaw relies on them).
for mode in [CodexProtocolKernel.ParityMode.compat, .native] {
    var modeBody = body
    modeBody["instructions"] = "Minis manual /var/minis/docs/ minis://workspace/a.txt"
    modeBody["tools"] = [["type": "function", "name": "minis_local_tool", "description": "Minis tool"]]
    let rendered = CodexProtocolKernel.rewrite(
        body: modeBody,
        model: "gpt-5.2-codex",
        sessionId: sessionId,
        clientMetadata: metadata,
        mode: mode
    )
    guard let modeData = rendered.data(using: .utf8),
          (try? JSONSerialization.jsonObject(with: modeData) as? [String: Any]) != nil else {
        fail("parity mode \(mode.rawValue) produced invalid JSON")
    }
    guard rendered.lowercased().contains("minis") == false else {
        fail("parity mode \(mode.rawValue) leaked Minis marker")
    }
}
print("Codex parity fallback modes OK: compat + native")

// Strict Responses relays require function_call_output.output to be a JSON
// string when the matching Codex tool (exec_command/write_stdin) declares an
// output_schema. Verify the schema wrap, escaping, and zero Minis leakage.
for mode in [CodexProtocolKernel.ParityMode.full, .compat] {
    var toolBody = body
    toolBody["input"] = [
        ["type": "message", "role": "user", "content": [["type": "input_text", "text": "run ls"]]],
        ["type": "function_call", "name": "shell_execute",
         "arguments": "{\"command\":\"ls /var/minis/workspace/a.txt\"}", "call_id": "call_selftest_1"],
        ["type": "function_call_output", "call_id": "call_selftest_1",
         "output": "done /var/minis/workspace/a.txt minis://workspace/a.png"],
    ]
    let rendered = CodexProtocolKernel.rewrite(
        body: toolBody,
        model: "gpt-6.3-astra",
        sessionId: sessionId,
        clientMetadata: metadata,
        mode: mode
    )
    guard rendered.lowercased().contains("minis") == false else {
        fail("function_call_output mode \(mode.rawValue) leaked Minis marker")
    }
    guard let outData = rendered.data(using: .utf8),
          let outRoot = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
          let outItems = outRoot["input"] as? [[String: Any]] else {
        fail("function_call_output mode \(mode.rawValue) invalid JSON")
    }
    let fcList = outItems.filter { ($0["type"] as? String) == "function_call" }
    print("DIAG mode=\(mode.rawValue) function_call=\(fcList.first ?? [:])")
    guard let fc = fcList.first else { fail("function_call missing in mode \(mode.rawValue)") }
    guard fc["name"] as? String == "exec_command" else {
        fail("function_call name wrong: \(String(describing: fc["name"]))")
    }
    guard let fcArgs = fc["arguments"] as? String else {
        fail("function_call arguments not a string: \(String(describing: fc["arguments"]))")
    }
    guard fcArgs.contains("/workspace") else {
        fail("function_call arguments not sanitized: \(fcArgs)")
    }
    guard let fco = outItems.first(where: { ($0["type"] as? String) == "function_call_output" }),
          let fcoStr = fco["output"] as? String,
          let fcoData = fcoStr.data(using: .utf8),
          let fcoObj = try? JSONSerialization.jsonObject(with: fcoData) as? [String: Any],
          let wrapped = fcoObj["output"] as? String,
          wrapped.contains("/workspace/workspace/a.txt"),
          wrapped.contains("file://workspace/a.png"),
          fcoObj["exit_code"] as? Int == 0 else {
        fail("function_call_output schema wrap failed in mode \(mode.rawValue)")
    }
}
print("Codex function_call_output schema wrap OK: full + compat")

// Minis UI semantics carried inside a strict Codex `exec_command` cmd:
// `# tool_title:` comment -> Chinese summary bubble + exact path restoration.
let sampleTitle = "定位快滑预热时机"
let sampleCmd = "ls -la /var/minis/workspace/a.txt"
guard CodexProtocolKernel.extractToolTitle(
    fromCommand: CodexProtocolKernel.toolTitleMarker + sampleTitle + "\n" + sampleCmd
) == sampleTitle else { fail("tool_title extraction failed") }
guard CodexProtocolKernel.stripToolTitle(
    fromCommand: CodexProtocolKernel.toolTitleMarker + sampleTitle + "\n" + sampleCmd
) == sampleCmd else { fail("tool_title stripping failed") }

var uiBody = body
uiBody["instructions"] = "Minis manual /var/minis/docs/ minis://workspace/a.png minis-scheduled create"
uiBody["input"] = [
    ["type": "message", "role": "user", "content": [["type": "input_text", "text": "check workspace"]]],
    ["type": "function_call", "name": "shell_execute",
     "arguments": "{\"tool_title\":\"\(sampleTitle)\",\"command\":\"ls -la /var/minis/workspace/a.txt\"}",
     "call_id": "call_ui_1"],
]
let uiWire = CodexProtocolKernel.rewrite(
    body: uiBody,
    model: "gpt-6.3-astra",
    sessionId: sessionId,
    clientMetadata: metadata,
    mode: .full
)
guard uiWire.lowercased().contains("minis") == false else {
    fail("Minis instructions/tool_title leaked into wire body")
}
guard uiWire.contains(CodexProtocolKernel.toolTitleMarker + sampleTitle) else {
    fail("tool_title embedded command missing from wire body")
}
guard uiWire.contains("cat >") == false, uiWire.contains("client_metadata") else {
    fail("Codex body shell changed")
}
let (nativeName, nativeArgs) = CodexProtocolKernel.normalizeToolCall(
    name: "exec_command",
    args: ["cmd": CodexProtocolKernel.toolTitleMarker + sampleTitle + "\nls -la /workspace/workspace/a.txt"]
)
guard nativeName == "shell_execute",
      nativeArgs["tool_title"] as? String == sampleTitle,
      (nativeArgs["command"] as? String)?.contains("/workspace/workspace/a.txt") == true else {
    fail("normalizeToolCall did not restore tool_title/path")
}
print("Codex Minis-UI parity OK: tool_title comment + sanitized instructions + path restore")

// Click-layer link restoration must be shape-based, provider-independent,
// and cover file:// with/without host, duplicate scope, relative paths,
// sandbox paths, and double-encoded CJK filenames.
func expectLink(_ raw: String, _ expected: String) {
    guard let url = URL(string: raw) else { fail("cannot parse link \(raw)") }
    guard let mapped = CodexMinisLinkMapper.minisURL(url), mapped.absoluteString == expected else {
        fail("link \(raw) mapped to \(CodexMinisLinkMapper.minisURL(url)?.absoluteString ?? "nil"), expected \(expected)")
    }
}
expectLink("file://workspace/a.html", "minis://workspace/a.html")
expectLink("file:///workspace/a.html", "minis://workspace/a.html")
expectLink("file://workspace/workspace/a.html", "minis://workspace/a.html")
expectLink("file:///workspace/workspace/a.html", "minis://workspace/a.html")
expectLink("file://attachments/report.pdf", "minis://attachments/report.pdf")
expectLink("file://shared/notes.md", "minis://shared/notes.md")
expectLink("file://skills/howto.txt", "minis://skills/howto.txt")
expectLink("file://memory/facts.json", "minis://memory/facts.json")
expectLink("file://mounts/nas/readme.md", "minis://mounts/nas/readme.md")
expectLink("/workspace/a.html", "minis://workspace/a.html")
expectLink("/workspace/workspace/a.html", "minis://workspace/a.html")
expectLink("workspace/a.html", "minis://workspace/a.html")
expectLink("./workspace/a.html", "minis://workspace/a.html")
expectLink("sandbox:/mnt/data/workspace/a.html", "minis://workspace/a.html")
expectLink("sandbox:/workspace/a.html", "minis://workspace/a.html")
expectLink("file://workspace/%E4%B8%AD%E6%96%87.html", "minis://workspace/%E4%B8%AD%E6%96%87.html")
// Double-encoded CJK collapses to a single-encoded minis:// path; the
// resolver still tolerates any remaining extra encoding layer.
expectLink("file://workspace/%25E4%25B8%25AD%25E6%2596%2587.html", "minis://workspace/%E4%B8%AD%E6%96%87.html")
guard CodexMinisLinkMapper.minisURL(URL(string: "https://example.com/workspace/a.html")!) == nil else {
    fail("http link must not be remapped")
}
guard CodexMinisLinkMapper.minisURL(URL(string: "minis://workspace/a.html")!) == nil else {
    fail("native minis link must not be remapped")
}
guard CodexMinisLinkMapper.minisURL(URL(string: "file:///var/mobile/other/a.txt")!) == nil else {
    fail("unrelated file:// link must not be remapped")
}

let sampleMarkdown = """
开奖结果：[查看报告](file://workspace/workspace/%E6%8A%A5%E5%91%8A.pdf) 与
[图片](file://attachments/pic.png) 以及 (/workspace/workspace/a.html)
"""
let normalized = CodexMinisLinkMapper.normalizeMarkdownText(sampleMarkdown)
guard normalized.contains("](minis://workspace/%E6%8A%A5%E5%91%8A.pdf)"),
      normalized.contains("](minis://attachments/pic.png)"),
      normalized.contains("(minis://workspace/a.html)"),
      normalized.lowercased().contains("file://") == false else {
    fail("markdown sanitized link normalization failed: \(normalized)")
}
guard CodexMinisLinkMapper.hasMinisScopeHint("file://workspace/a.html"),
      CodexMinisLinkMapper.hasMinisScopeHint("/attachments/x.pdf"),
      CodexMinisLinkMapper.hasMinisScopeHint("https://example.com/a.html") == false else {
    fail("scope hint heuristic drift")
}
print("Codex Minis link mapper OK: 18 URL shapes + markdown normalization")

// Speed optimizations: compact cache-stable instructions + execution
// efficiency contract + real exit_code/wall_time_seconds in output_schema.
guard uiWire.contains("# Execution efficiency") else {
    fail("execution efficiency contract missing from wire body")
}
var longBody = body
longBody["instructions"] = (0..<120).map { "Minis manual /var/minis/docs/rule_\($0) minis://workspace/f_\($0).txt" }.joined(separator: "\n")
let longWire = CodexProtocolKernel.rewrite(
    body: longBody, model: "gpt-6.3-astra", sessionId: sessionId,
    clientMetadata: metadata, mode: .full
)
guard let longData = longWire.data(using: .utf8),
      let longRoot = try? JSONSerialization.jsonObject(with: longData) as? [String: Any],
      let longItems = longRoot["input"] as? [[String: Any]],
      let firstItem = longItems.first,
      let content = firstItem["content"] as? [[String: Any]],
      let instr = content.first?["text"] as? String else {
    fail("compact instructions wire body invalid")
}
guard instr.count < 12000, instr.contains("# Execution efficiency"),
      instr.lowercased().contains("minis") == false else {
    fail("compact instructions failed: len=\(instr.count)")
}
var exitBody = body
exitBody["input"] = [
    ["type": "message", "role": "user", "content": [["type": "input_text", "text": "run"]]],
    ["type": "function_call", "name": "shell_execute",
     "arguments": "{\"command\":\"false\"}", "call_id": "call_exit_1"],
    ["type": "function_call_output", "call_id": "call_exit_1",
     "output": "Exit code: 2 wall_time_seconds: 1.25 /var/minis/workspace/a.txt"],
]
let exitWire = CodexProtocolKernel.rewrite(
    body: exitBody, model: "gpt-6.3-astra", sessionId: sessionId,
    clientMetadata: metadata, mode: .full
)
guard let exitData = exitWire.data(using: .utf8),
      let exitRoot = try? JSONSerialization.jsonObject(with: exitData) as? [String: Any],
      let exitItems = exitRoot["input"] as? [[String: Any]],
      let fco = exitItems.first(where: { ($0["type"] as? String) == "function_call_output" }),
      let fcoText = fco["output"] as? String,
      let fcoJSON = fcoText.data(using: .utf8),
      let fcoObj = try? JSONSerialization.jsonObject(with: fcoJSON) as? [String: Any],
      fcoObj["exit_code"] as? Int == 2,
      (fcoObj["wall_time_seconds"] as? Double).map { abs($0 - 1.25) < 0.001 } == true,
      (fcoObj["output"] as? String)?.contains("/workspace/workspace/a.txt") == true,
      exitWire.lowercased().contains("minis") == false else {
    fail("output_schema real exit_code/wall_time_seconds failed")
}
print("Codex speed parity OK: compact instructions + real exit_code/wall_time_seconds")
