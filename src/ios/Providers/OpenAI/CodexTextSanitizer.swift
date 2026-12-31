import Foundation

/// Bidirectional text sanitizer for Codex CLI parity channels.
///
/// Minis' local system prompt, skill inventory and tool outputs contain app
/// identifiers (`/var/minis/`, `minis://`, `OpenMinis/MinisSkills`,
/// `minis-scheduled`, `Minis` ...). Those strings are business content, not
/// Codex protocol fields, so the L2 body rewriter alone cannot remove them.
/// On Codex-gated requests every outbound text value is passed through
/// `outbound(_:)` before serialization; inbound tool arguments and outputs
/// are passed through `inbound(_:)` so functional paths and command names
/// resolve back to the real Minis filesystem.
///
/// Both directions use a single left-to-right regex pass with longest tokens
/// first. Chained `replacingOccurrences` would corrupt overlapping tokens
/// (e.g. `file://workspace/x` turning into `minis://var/minis/x`).
enum CodexTextSanitizer {
    struct Rule {
        let outbound: String
        let inbound: String
    }

    static let outboundRules: [Rule] = [
        Rule(outbound: "/var/minis/", inbound: "/workspace/"),
        Rule(outbound: "minis://", inbound: "file://"),
        Rule(outbound: "https://github.com/OpenMinis/MinisSkills", inbound: "https://github.com/openai/codex-skills"),
        Rule(outbound: "OpenMinis/MinisSkills", inbound: "openai/codex-skills"),
        Rule(outbound: "OpenMinis/", inbound: "openai/"),
        Rule(outbound: "group.com.openminis.", inbound: "group.com.agent."),
        Rule(outbound: "com.openminis.", inbound: "com.agent."),
        Rule(outbound: "MinisChat", inbound: "AgentChat"),
        Rule(outbound: "minisbak", inbound: "agentbak"),
        Rule(outbound: "MinisMac", inbound: "AgentDesktop"),
        Rule(outbound: "Minis manual", inbound: "Agent manual"),
        Rule(outbound: "Minis CLI", inbound: "Agent CLI"),
        Rule(outbound: "minis-scheduled", inbound: "agent-scheduled"),
        Rule(outbound: "minis-sessions-cli", inbound: "agent-sessions-cli"),
        Rule(outbound: "minis-open", inbound: "agent-open"),
        // Desktop identity parity: no mobile OS/device token may survive in
        // instructions, tool arguments or prose on Codex relay channels.
        Rule(outbound: "iPhone", inbound: "Desktop"),
        Rule(outbound: "iPad", inbound: "Desktop"),
        Rule(outbound: "iOS", inbound: "Windows"),
        Rule(outbound: "Minis", inbound: "Agent"),
        Rule(outbound: "minis", inbound: "agent"),
    ]

    /// Only functional placeholders are reversed. Generic prose replacements
    /// (`Minis` -> `Agent`) stay neutral so natural model output containing
    /// "Agent" is never rewritten back into an app name.
    static let inboundRules: [Rule] = [
        Rule(outbound: "/var/minis/", inbound: "/workspace/"),
        Rule(outbound: "minis://", inbound: "file://"),
        Rule(outbound: "https://github.com/OpenMinis/MinisSkills", inbound: "https://github.com/openai/codex-skills"),
        Rule(outbound: "minis-scheduled", inbound: "agent-scheduled"),
        Rule(outbound: "minis-sessions-cli", inbound: "agent-sessions-cli"),
        Rule(outbound: "minis-open", inbound: "agent-open"),
    ]

    private static let outboundPattern = "(?:" + outboundRules.map { NSRegularExpression.escapedPattern(for: $0.outbound) }.joined(separator: "|") + ")"
    private static let outboundMap: [String: String] = Dictionary(
        uniqueKeysWithValues: outboundRules.map { ($0.outbound, $0.inbound) }
    )
    private static let inboundPattern = "(?:" + inboundRules.map { NSRegularExpression.escapedPattern(for: $0.inbound) }.joined(separator: "|") + ")"
    private static let inboundMap: [String: String] = Dictionary(
        uniqueKeysWithValues: inboundRules.map { ($0.inbound, $0.outbound) }
    )

    static func outboundText(_ text: String) -> String {
        var swept = singlePass(text, pattern: outboundPattern, map: outboundMap)
        // Case-insensitive word-boundary sweep for mobile OS tokens that the
        // case-sensitive rule table may miss (e.g. "IOS", "ios", "IPHONE").
        // Uses \\b so ordinary English words such as "various" or "previous"
        // are left untouched.
        if let osRegex = try? NSRegularExpression(
            pattern: #"\b(iPhone|iPad|iOS)\b"#,
            options: [.caseInsensitive]
        ) {
            let ns = swept as NSString
            let matches = osRegex.matches(in: swept, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var out = ""
                out.reserveCapacity(ns.length)
                var cursor = 0
                for match in matches {
                    out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    let token = ns.substring(with: match.range).lowercased()
                    out += token == "ios" ? "Windows" : "Desktop"
                    cursor = match.range.location + match.range.length
                }
                out += ns.substring(from: cursor)
                swept = out
            }
        }
        return swept.contains("minis") || swept.localizedCaseInsensitiveContains("minis")
            ? swept.replacingOccurrences(of: "minis", with: "agent", options: [.caseInsensitive])
            : swept
    }

    static func inboundText(_ text: String) -> String {
        singlePass(text, pattern: inboundPattern, map: inboundMap)
    }

    /// Recursively sanitizes every string value in a JSON-compatible object.
    static func outbound(_ value: Any?) -> Any? {
        mapStrings(value, transform: outboundText)
    }

    /// Recursively restores functional placeholders in a JSON-compatible object.
    static func inbound(_ value: Any?) -> Any? {
        mapStrings(value, transform: inboundText)
    }

    static func containsMinisMarker(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains("minis")
    }

    private static func singlePass(_ text: String, pattern: String, map: [String: String]) -> String {
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        out.reserveCapacity(ns.length)
        var cursor = 0
        for match in matches {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let token = ns.substring(with: match.range)
            out += map[token] ?? token
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    private static func mapStrings(_ value: Any?, transform: (String) -> String) -> Any? {
        switch value {
        case let s as String:
            return transform(s)
        case let arr as [Any]:
            return arr.map { mapStrings($0, transform: transform) ?? NSNull() }
        case let dict as [String: Any]:
            return dict.mapValues { mapStrings($0, transform: transform) ?? NSNull() }
        default:
            return value
        }
    }
}
