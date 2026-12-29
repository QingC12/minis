#!/usr/bin/env python3
"""Sync the Minis Codex CLI parity layer to a new openai/codex source checkout.

Usage:
    python3 deps/codex-relay/sync_codex_version.py \
        --codex-rs /path/to/codex-rs --version 0.181.0 [--repo /path/to/minis]

What it does (idempotent):
  1. Reads the pinned version from OpenAIProvider.codexClientVersion.
  2. Replaces the pinned version string in all Swift/Rust/Python parity files.
  3. Regenerates CodexCLIProtocolAssets.swift from the new codex-rs assets.
  4. Bumps MARKETING_VERSION in Minis.xcodeproj/project.pbxproj by one patch.
  5. Reports wire-protocol drift (ResponsesApiRequest field order, Codex headers)
     so a release with real schema changes can be reviewed instead of silently
     shipping a version bump alone.
"""
import argparse
import io
import json
import os
import re
import subprocess
import sys

VERSION_FILES = [
    "src/ios/Providers/OpenAI/OpenAIProvider.swift",
    "src/ios/Providers/ClientUserAgentPreset.swift",
    "src/ios/Providers/OpenAI/CodexProtocolKernel.swift",
    "src/ios/Providers/OpenAI/CodexRelayKernel.swift",
    "src/ios/Providers/LLMTypes.swift",
    "src/ios/MinisTests/Standalone/CodexImageDirectRouteTests.swift",
    "src/ios/MinisTests/Standalone/CodexModelDiscoveryTests.swift",
    "deps/codex-relay/src/lib.rs",
    "deps/codex-relay/tests/kernel_sandbox.rs",
]

EXPECTED_REQUEST_FIELDS = [
    "model", "stream", "service_tier", "input", "tools", "tool_choice",
    "parallel_tool_calls", "reasoning", "store", "stream_options", "include",
    "prompt_cache_key", "prompt_cache_options", "text", "client_metadata",
    "access_programs", "request_country",
]

EXPECTED_HEADERS = [
    "x-codex-exclude", "x-codex-exclude-stream-fields", "x-codex-beta-features",
    "x-codex-window-id", "x-codex-turn-state",
]


def read_old_version(repo):
    p = os.path.join(repo, "src/ios/Providers/OpenAI/OpenAIProvider.swift")
    text = io.open(p, encoding="utf-8").read()
    m = re.search(r'static let codexClientVersion = "([0-9]+\.[0-9]+\.[0-9]+)"', text)
    if not m:
        sys.exit("cannot find codexClientVersion in " + p)
    return m.group(1)


def detect_version(codex_rs, override):
    if override:
        return override
    cargo = os.path.join(os.path.dirname(codex_rs), "Cargo.toml")
    if os.path.exists(cargo):
        text = io.open(cargo, encoding="utf-8").read()
        m = re.search(r"\[workspace\.package\][\s\S]*?^version\s*=\s*\"([0-9]+\.[0-9]+\.[0-9]+)\"", text, re.M)
        if m:
            return m.group(1)
    sys.exit("cannot detect version from " + cargo)


def version_tuple(v):
    return tuple(int(x) for x in v.split("."))


def bump_marketing(repo):
    p = os.path.join(repo, "src/ios/Minis.xcodeproj/project.pbxproj")
    text = io.open(p, encoding="utf-8").read()
    versions = set(re.findall(r"MARKETING_VERSION = ([0-9]+(?:\.[0-9]+){1,2});", text))
    if not versions:
        sys.exit("no MARKETING_VERSION found in " + p)
    # Some helper/test targets pin 1.0; the app version is the highest one.
    old = max(versions, key=lambda v: [int(x) for x in v.split(".")])
    print("MARKETING_VERSION values: %s (bumping %s)" % (sorted(versions), old))
    parts = [int(x) for x in old.split(".")]
    if len(parts) == 2:
        parts[1] += 1
    else:
        parts[2] += 1
    new = ".".join(str(x) for x in parts)
    n = text.count("MARKETING_VERSION = %s;" % old)
    text = text.replace("MARKETING_VERSION = %s;" % old, "MARKETING_VERSION = %s;" % new)
    io.open(p, "w", encoding="utf-8", newline="").write(text)
    print("MARKETING_VERSION %s -> %s (%d entries)" % (old, new, n))
    return old, new


def check_drift(codex_rs):
    drift = {"request_fields": [], "headers": [], "missing_files": []}
    common = os.path.join(codex_rs, "codex-api/src/common.rs")
    client = os.path.join(codex_rs, "core/src/client.rs")
    if not os.path.exists(common):
        drift["missing_files"].append("codex-api/src/common.rs")
    else:
        text = io.open(common, encoding="utf-8").read()
        m = re.search(r"pub struct ResponsesApiRequest \{([\s\S]*?)\n\}", text)
        if m:
            fields = re.findall(r"pub ([a-z_]+):", m.group(1))
            drift["request_fields"] = {
                "expected": EXPECTED_REQUEST_FIELDS,
                "actual": fields,
                "changed": fields != EXPECTED_REQUEST_FIELDS,
            }
        else:
            drift["missing_files"].append("ResponsesApiRequest struct")
    if not os.path.exists(client):
        drift["missing_files"].append("core/src/client.rs")
    else:
        text = io.open(client, encoding="utf-8").read()
        found = [h for h in EXPECTED_HEADERS if h in text]
        drift["headers"] = {"expected": EXPECTED_HEADERS, "found": found, "changed": len(found) != len(EXPECTED_HEADERS)}
    return drift


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--codex-rs", required=True)
    ap.add_argument("--version", default="")
    ap.add_argument("--repo", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "../..")))
    ap.add_argument("--report", default="")
    args = ap.parse_args()

    codex_rs = os.path.abspath(args.codex_rs)
    repo = os.path.abspath(args.repo)
    old = read_old_version(repo)
    new = detect_version(codex_rs, args.version)
    print("Codex CLI parity: %s -> %s" % (old, new))
    if version_tuple(new) <= version_tuple(old):
        print("target is not newer than pinned version; nothing to do")
        return 0

    pattern = re.compile(r"(?<![0-9.])" + re.escape(old) + r"(?![0-9.])")
    for rel in VERSION_FILES:
        p = os.path.join(repo, rel)
        text = io.open(p, encoding="utf-8").read()
        text, n = pattern.subn(new, text)
        if n:
            io.open(p, "w", encoding="utf-8", newline="").write(text)
            print("  %-72s %d version reference(s)" % (rel, n))

    gen = os.path.join(repo, "deps/codex-relay/gen_codex_assets.py")
    assets = os.path.join(repo, "src/ios/Providers/OpenAI/CodexCLIProtocolAssets.swift")
    subprocess.run([sys.executable, gen, codex_rs, assets, new], check=True)

    bump_marketing(repo)
    drift = check_drift(codex_rs)
    report = {"old_version": old, "new_version": new, "drift": drift}
    print("DRIFT=" + json.dumps(drift, ensure_ascii=False))
    if args.report:
        io.open(args.report, "w", encoding="utf-8").write(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
