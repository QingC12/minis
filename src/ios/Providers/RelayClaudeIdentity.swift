//
//  RelayClaudeIdentity.swift
//  MinisApp
//
//  [T-relay-claude-identity] Some relays (xingchi) only serve Claude models
//  to the Claude Code client. They check the system prompt identity line
//  (the providers prepend it), the `x-app: cli` header, the Claude Code
//  `anthropic-beta` feature set, and `metadata.user_id` in the body. One
//  switch in Settings > Network turns the whole set off; on by default.
//

import Foundation
import SwiftUI

enum RelayClaudeIdentity {
    /// UserDefaults switch (Settings > Network). Missing = on.
    static let defaultsKey = "relayClaudeIdentityCompat"

    static var isEnabled: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: defaultsKey) == nil { return true }
        return d.bool(forKey: defaultsKey)
    }

    /// Header Claude Code sends to name the client kind.
    static let xAppHeader = "x-app"
    static let xAppValue = "cli"

    /// Beta tokens Claude Code 2.1.x sends on a Messages request; merged
    /// with any value already on the request (order kept, no duplicates).
    static let betaFlags = [
        "claude-code-20250219",
        "oauth-2025-04-20",
        "interleaved-thinking-2025-05-14",
        "context-management-2025-06-27",
        "prompt-caching-scope-2026-01-05",
        "thinking-token-count-2026-05-13",
        "effort-2025-11-24",
        "extended-cache-ttl-2025-04-11",
    ]

    /// Stable per-install device id (64 hex chars), like Claude Code's
    /// `metadata.user_id.device_id`.
    static var deviceID: String {
        let key = "relayClaudeDeviceID"
        let d = UserDefaults.standard
        if let existing = d.string(forKey: key), existing.count == 64 { return existing }
        var rng = SystemRandomNumberGenerator()
        let id = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
        d.set(id, forKey: key)
        return id
    }

    /// Per-launch session id, like Claude Code's `metadata.user_id.session_id`.
    static let sessionID = UUID().uuidString.lowercased()

    /// The JSON string Claude Code sends as `metadata.user_id`:
    /// `{"account_uuid":"","device_id":"...","session_id":"..."}`.
    static var metadataUserID: String {
        let obj: [String: String] = [
            "device_id": deviceID,
            "account_uuid": "",
            "session_id": sessionID,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// Merge the Claude Code beta tokens into an existing `anthropic-beta` value.
    static func mergedBeta(existing: String?) -> String {
        var flags = (existing ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for flag in betaFlags where !flags.contains(flag) { flags.append(flag) }
        return flags.joined(separator: ",")
    }

    /// True for a third-party (relay) host: anything that is not Anthropic's own.
    static func isRelayHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return !(host == "api.anthropic.com" || host.hasSuffix(".anthropic.com"))
    }

    static func applyHeaders(to request: inout URLRequest) {
        guard isEnabled else { return }
        request.setValue(xAppValue, forHTTPHeaderField: xAppHeader)
        request.setValue(mergedBeta(existing: request.value(forHTTPHeaderField: "anthropic-beta")),
                         forHTTPHeaderField: "anthropic-beta")
    }

    static func applyHeaders(to request: NSMutableURLRequest) {
        guard isEnabled else { return }
        request.setValue(xAppValue, forHTTPHeaderField: xAppHeader)
        request.setValue(mergedBeta(existing: request.value(forHTTPHeaderField: "anthropic-beta")),
                         forHTTPHeaderField: "anthropic-beta")
    }

    /// Anthropic Messages path: add the headers and `metadata.user_id` to the
    /// JSON body. Only for relay hosts whose request model is a Claude model.
    static func apply(to request: NSMutableURLRequest) {
        guard isEnabled, isRelayHost(request.url) else { return }
        guard let body = request.httpBody,
              var json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        let model = (json["model"] as? String ?? "").lowercased()
        guard model.contains("claude") else { return }
        applyHeaders(to: request)
        var metadata = (json["metadata"] as? [String: Any]) ?? [:]
        if (metadata["user_id"] as? String ?? "").isEmpty {
            metadata["user_id"] = metadataUserID
            json["metadata"] = metadata
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                request.httpBody = data
            }
        }
    }
}

/// Settings > Network toggle. On by default.
struct RelayClaudeIdentityToggle: View {
    @AppStorage(RelayClaudeIdentity.defaultsKey) private var enabled = true

    var body: some View {
        Toggle(isOn: $enabled) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Relay Claude Identity Compatibility")
                    Text("Sends the Claude Code client identity to custom Claude endpoints: the system prompt identity, x-app, anthropic-beta and metadata.user_id. Turn off if a relay rejects them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                NetworkIcon(symbol: "person.badge.key", color: .purple)
            }
        }
    }
}
