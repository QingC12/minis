import Foundation

/// Maps sanitized Codex-side file references back to native `minis://` links.
///
/// `CodexTextSanitizer` rewrites `/var/minis/` → `/workspace/` and `minis://` →
/// `file://` on the wire so relay logs never contain Minis identifiers. The
/// model then quotes those sanitized paths in its replies. This mapper is the
/// single shared, pure-Foundation source of truth used by:
///   - tap handling (`AIChatView+LinkAndDrop.swift`),
///   - markdown rendering (`prepareMarkdownForRender`), and
///   - inline-image source canonicalization (`ImageAttachment`).
///
/// It is intentionally shape-based rather than provider-gated: a `file://`
/// URL whose path starts with a Minis scope (`workspace`, `attachments`,
/// `shared`, `skills`, `memory`, `mounts`) is never produced by an unsanitized
/// session, and the downstream `resolveMinisFileURL` still verifies the
/// target file exists in the owning session before anything is presented.
enum CodexMinisLinkMapper {
    static let scopes = ["workspace", "attachments", "shared", "skills", "memory", "mounts"]

    /// Returns `true` when a string looks like a sanitized Minis file link.
    /// Used to surface a dismissible "File Not Found" alert instead of a
    /// silent tap failure when the target file no longer exists.
    static func hasMinisScopeHint(_ text: String) -> Bool {
        let lower = text.lowercased()
        for scope in scopes {
            if lower.contains("\(scope)/") || lower.contains("/\(scope)") || lower.hasPrefix("\(scope)/") {
                return true
            }
        }
        return false
    }

    /// Map one sanitized URL to `minis://<scope>/<rest>`, or `nil` when the
    /// URL is unrelated (http/https, native `minis://`, arbitrary `file://`).
    static func minisURL(_ url: URL) -> URL? {
        let scheme = url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" || scheme == "minis" { return nil }
        if let scheme, scheme != "file" && scheme != "sandbox" { return nil }

        var path = url.path
        if let host = url.host?.lowercased(), scopes.contains(host) {
            // file://workspace/a.png  or  file:///workspace/a.png (host nil,
            // latter is handled by the path branch below).
            path = "/" + host + path
        } else if scheme == "sandbox", let range = path.range(of: "/mnt/data/") {
            // sandbox:/mnt/data/workspace/a.png → /workspace/a.png
            path = "/" + path[range.upperBound...]
        }

        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }

        // Collapse duplicated scope prefixes produced by `/var/minis/` →
        // `/workspace/` chaining: `/workspace/workspace/a.png` → `workspace/a.png`.
        while true {
            let segs = path.split(separator: "/", omittingEmptySubsequences: true)
            guard segs.count >= 2 else { break }
            let first = segs[0].lowercased()
            guard first == segs[1].lowercased(), scopes.contains(first) else { break }
            path = segs.dropFirst().joined(separator: "/")
        }

        let segs = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let scope = segs.first?.lowercased(), scopes.contains(scope) else { return nil }
        let rest = segs.dropFirst().map { raw -> String in
            // `url.path` has already been decoded once by URL(string:). Decode
            // then re-encode so:
            //   - single-encoded CJK stays single-encoded (idempotent),
            //   - double-encoded CJK keeps its extra layer for
            //     MinisURLPathDecoding.subPathCandidates(for:),
            //   - raw non-ASCII/space segments become parseable.
            let s = String(raw)
            let decoded = s.removingPercentEncoding ?? s
            return decoded.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decoded
        }.joined(separator: "/")
        let candidate = rest.isEmpty ? "minis://\(scope)" : "minis://\(scope)/\(rest)"
        guard let out = URL(string: candidate) else { return nil }
        // Use the same candidate decoding logic as every minis:// resolver;
        // resolveMinisFileURL expands subPathCandidates(for:) on `out` so
        // double-encoded CJK names still resolve to the real on-disk file.
        _ = MinisURLPathDecoding.subPathCandidates(for: out)
        return out
    }

    /// Restore sanitized links inside assistant markdown before rendering.
    /// Both `file://<scope>/...` and markdown targets `(/workspace/...)` are
    /// rewritten to `minis://<scope>/...` so the stored/live link is native
    /// and no longer depends on the currently selected provider.
    static func normalizeMarkdownText(_ text: String) -> String {
        guard text.localizedCaseInsensitiveContains("file://") || text.contains("/workspace/")
                || text.contains("/attachments/") || text.contains("/shared/")
                || text.contains("/skills/") || text.contains("/memory/")
                || text.contains("/mounts/") else { return text }

        var out = replaceMatches(in: text, pattern: #"file://[^\s)\]"'>]+"#) { match in
            guard let url = URL(string: match), let mapped = minisURL(url) else { return match }
            return mapped.absoluteString
        }
        let scopeAlternation = scopes.joined(separator: "|")
        // Bare sanitized paths appear in three shapes in model prose:
        //   (/workspace/a.html), （/workspace/a.html）, `/workspace/a.html`
        // Preserve the original delimiters so markdown syntax stays valid.
        let barePath = #"(?:/(?:"# + scopeAlternation + #")/)[^\s)\]）`"'>，。]+"#
        func restoreBare(_ inner: String) -> String? {
            let decoded = inner.removingPercentEncoding ?? inner
            let safe = decoded.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decoded
            for url in [URL(string: "file:///" + safe), URL(string: "file://" + safe)].compactMap({ $0 }) {
                if let mapped = minisURL(url) { return mapped.absoluteString }
            }
            return nil
        }
        out = replaceMatches(in: out, pattern: #"[\(（]"# + barePath + #"[\)）]"#) { match in
            let chars = Array(match)
            guard chars.count >= 2, let mapped = restoreBare(String(chars.dropFirst().dropLast())) else { return match }
            return String(chars[0]) + mapped + String(chars[chars.count - 1])
        }
        out = replaceMatches(in: out, pattern: #"`"# + barePath + #"`"#) { match in
            guard let mapped = restoreBare(String(match.dropFirst().dropLast())) else { return match }
            return "`" + mapped + "`"
        }
        return out
    }

    private static func replaceMatches(
        in text: String,
        pattern: String,
        transform: (String) -> String
    ) -> String {
        guard !text.isEmpty, let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(ns.length)
        var cursor = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += transform(ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }
}
