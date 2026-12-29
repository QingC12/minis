#!/usr/bin/env python3
"""Generate CodexCLIProtocolAssets.swift from a codex-rs source checkout.

All multiline text is base64-encoded so the generated Swift file has zero
string-escaping hazards. Source: openai/codex tag rust-v<version> (Apache-2.0).
Usage: gen_codex_assets.py [CODEX_RS] [OUT] [VERSION]
"""
import base64
import json
import os
import re
import sys

CODEX_RS = sys.argv[1] if len(sys.argv) > 1 else os.environ.get(
    "CODEX_RS", "D:/本地AI工作区/minis/.work/codex-src/codex-rs"
)
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "../../src/ios/Providers/OpenAI/CodexCLIProtocolAssets.swift",
)


def detect_version(codex_rs):
    if len(sys.argv) > 3 and sys.argv[3]:
        return sys.argv[3]
    if os.environ.get("CODEX_VERSION"):
        return os.environ["CODEX_VERSION"]
    cargo = os.path.join(os.path.dirname(codex_rs), "Cargo.toml")
    if os.path.exists(cargo):
        text = open(cargo, encoding="utf-8").read()
        m = re.search(r"\[workspace\.package\][\s\S]*?^version\s*=\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"", text, re.M)
        if m:
            return m.group(1)
    return "0.180.0"


CODEX_VERSION = detect_version(CODEX_RS)


def b64(path):
    with open(os.path.join(CODEX_RS, path), "rb") as f:
        return base64.b64encode(f.read()).decode("ascii")


def b64_text(text):
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def swift_b64(raw_b64):
    """Emit a compile-safe concatenated base64 literal (<= 900 chars per chunk)."""
    chunks = [raw_b64[i:i + 900] for i in range(0, len(raw_b64), 900)]
    return (' +\n        ').join('"' + c + '"' for c in chunks)


PROMPTS = {
    "gpt_5_codex": "core/gpt_5_codex_prompt.md",
    "gpt_5_1_codex_max": "core/gpt-5.1-codex-max_prompt.md",
    "gpt_5_2_codex": "core/gpt-5.2-codex_prompt.md",
    "gpt_5_1": "core/gpt_5_1_prompt.md",
    "gpt_5_2": "core/gpt_5_2_prompt.md",
}
PERMISSIONS = {
    "workspace_write": "prompts/templates/permissions/sandbox_mode/workspace_write.md",
    "read_only": "prompts/templates/permissions/sandbox_mode/read_only.md",
    "danger_full_access": "prompts/templates/permissions/sandbox_mode/danger_full_access.md",
    "on_request": "prompts/templates/permissions/approval_policy/on_request.md",
}

with open(os.path.join(CODEX_RS, "core/assets/tools/apply_patch.lark"), "r", encoding="utf-8") as f:
    apply_patch_grammar = f.read()

# Exact ToolSpec serialization from codex-rs handlers for CODEX_VERSION.
UNIFIED_OUTPUT_SCHEMA = {
    "type": "object",
    "properties": {
        "chunk_id": {"type": "string", "description": "Chunk identifier included when the response reports one."},
        "wall_time_seconds": {"type": "number", "description": "Elapsed wall time spent waiting for output in seconds."},
        "exit_code": {"type": "number", "description": "Process exit code when the command finished during this call."},
        "session_id": {"type": "number", "description": "Session identifier to pass to write_stdin when the process is still running."},
        "original_token_count": {"type": "number", "description": "Approximate token count before output truncation."},
        "output": {"type": "string", "description": "Command output text, possibly truncated."},
    },
    "required": ["output"],
    "additionalProperties": False,
}

TOOLS = [
    {
        "type": "function",
        "name": "exec_command",
        "description": "Runs a command in a PTY, returning output or a session ID for ongoing interaction.",
        "strict": False,
        "parameters": {
            "type": "object",
            "properties": {
                "cmd": {"type": "string", "description": "Shell command to execute."},
                "workdir": {"type": "string", "description": "Working directory for the command. Defaults to the turn cwd."},
                "tty": {"type": "boolean", "description": "True allocates a PTY for the command; false or omitted uses plain pipes."},
                "yield_time_ms": {"type": "number", "description": "Wait before yielding output. Defaults to 10000 ms; effective range is 250-30000 ms."},
                "max_output_tokens": {"type": "number", "description": "Output token budget. Defaults to 10000 tokens; larger requests may be capped by policy."},
                "shell": {"type": "string", "description": "Shell binary to launch. Defaults to the user's default shell."},
                "login": {"type": "boolean", "description": "Request login-shell startup. Omit to inherit."},
            },
            "required": ["cmd"],
            "additionalProperties": False,
        },
        "output_schema": UNIFIED_OUTPUT_SCHEMA,
    },
    {
        "type": "function",
        "name": "write_stdin",
        "description": "Writes characters to an existing unified exec session and returns recent output.",
        "strict": False,
        "parameters": {
            "type": "object",
            "properties": {
                "session_id": {"type": "number", "description": "Identifier of the running unified exec session."},
                "chars": {"type": "string", "description": "Bytes to write to stdin. Defaults to empty, which polls without writing."},
                "yield_time_ms": {"type": "number", "description": "Wait before yielding output. Non-empty writes default to 250 ms and cap at 30000 ms; empty polls wait 5000-300000 ms by default."},
                "max_output_tokens": {"type": "number", "description": "Output token budget. If omitted, return all captured output up to policy limits."},
            },
            "required": ["session_id"],
            "additionalProperties": False,
        },
        "output_schema": UNIFIED_OUTPUT_SCHEMA,
    },
    {
        "type": "custom",
        "name": "apply_patch",
        "description": "The `apply_patch` tool can be used to edit files. This is a FREEFORM tool, so do not wrap the patch in JSON.",
        "format": {"type": "grammar", "syntax": "lark", "definition": apply_patch_grammar},
    },
    {
        "type": "function",
        "name": "update_plan",
        "description": "Updates the task plan.\nProvide an optional explanation and a list of plan items, each with a step and status.\nAt most one step can be in_progress at a time.\n",
        "strict": False,
        "parameters": {
            "type": "object",
            "properties": {
                "explanation": {"type": "string", "description": "Optional explanation for this plan update."},
                "plan": {
                    "type": "array",
                    "description": "The list of steps",
                    "items": {
                        "type": "object",
                        "properties": {
                            "step": {"type": "string", "description": "Task step text."},
                            "status": {"type": "string", "enum": ["pending", "in_progress", "completed"], "description": "Step status."},
                        },
                        "required": ["step", "status"],
                        "additionalProperties": False,
                    },
                },
            },
            "required": ["plan"],
            "additionalProperties": False,
        },
    },
    {
        "type": "function",
        "name": "view_image",
        "description": "View a local image file from the filesystem when visual inspection is needed. Use this for images already available on disk.",
        "strict": False,
        "parameters": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Local filesystem path to an image file."},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
]

tools_json = json.dumps(TOOLS, ensure_ascii=False, separators=(",", ":"))

swift = """// Generated by deps/codex-relay/gen_codex_assets.py from openai/codex rust-v__VERSION__
// (Apache-2.0). Do not edit by hand; regenerate from the tagged source.
import Foundation

enum CodexCLIProtocolAssets {
    static let clientVersion = "__VERSION__"
    static let originator = "codex_cli_rs"
    static let betaFeaturesHeader = "remote_compaction_v2"
    static let excludeHeader = "tools,usage.attribution"
    static let excludeStreamFields = "delta.sequence_number,reasoning.added.encrypted_content"

    static func decode(_ base64: String) -> String {
        guard let data = Data(base64Encoded: base64) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static let baseInstructions: [String: String] = [
"""
for key, path in PROMPTS.items():
    swift += f'        "{key}": decode(\n            {swift_b64(b64(path))}\n        ),\n'
swift += """    ]

    static let defaultInstructions = baseInstructions["gpt_5_codex"] ?? ""

    static let permissionsInstructions: [String: String] = [
"""
for key, path in PERMISSIONS.items():
    swift += f'        "{key}": decode(\n            {swift_b64(b64(path))}\n        ),\n'
swift += """    ]

    static let toolsJSON = decode(\n        """ + swift_b64(b64_text(tools_json)) + """\n    )
}
"""

swift = swift.replace("__VERSION__", CODEX_VERSION)
os.makedirs(os.path.dirname(os.path.abspath(OUT)), exist_ok=True)
with open(OUT, "w", encoding="utf-8") as f:
    f.write(swift)
print("wrote", OUT, len(swift), "bytes;", len(TOOLS), "tools;", len(PROMPTS), "prompts")
