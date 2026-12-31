import Foundation

/// Catalogue of coding-client wire identities that a relay / gateway may
/// require before it accepts an otherwise valid API key.
///
/// Some OpenAI-compatible relays answer
/// `403 {"error":{"code":"client_not_allowed", ...}}` for every request whose
/// `User-Agent` does not name a first-party coding client. The app already
/// supports a per-provider override (`ProviderInstance.customUserAgent`), but
/// typing a fingerprint by hand is error-prone: a missing `client/` prefix, a
/// version below the relay's floor, or a stray trailing token is rejected
/// exactly like sending no UA at all. This type is the single source of the
/// values offered by the picker in "Add Provider" and on the provider detail
/// screen.
///
/// Design notes:
///   - `userAgent` is the complete header value, not a template with a
///     placeholder: what the picker shows is byte-for-byte what goes on the
///     wire, so a user can copy it into a bug report and compare it upstream.
///   - `extraHeaders` carries headers that belong to the SAME identity (Codex
///     pairs `codex_cli_rs/...` with `Originator: codex_cli_rs`). Keeping them
///     next to the UA stops a UA-only edit from producing a half-identity that
///     stricter gateways reject.
///   - Selection is resolved by VALUE (`preset(matching:)`), never by a stored
///     id. Instances created before this catalogue existed, or synced from
///     another device, resolve to the same entry without a data-model or
///     sync-schema change; a hand-typed UA simply reads as "Custom".
///   - Version numbers are the ones the upstream clients shipped at the time
///     of writing. Relays that pin a minimum (Codex CLI >= 0.150, for example)
///     are satisfied; a relay that starts pinning a newer build is handled by
///     the "Custom…" branch, and by editing the constant below.
enum ClientUserAgentPreset {

    /// Picker id for "send the app's own UA" (the pre-existing behaviour).
    static let minisDefaultID = "__minis_default__"

    /// Picker id for a hand-typed UA.
    static let customID = "__custom__"

    struct Preset: Identifiable, Hashable {
        /// Stable, persisted-in-nothing identifier (picker tag only).
        let id: String
        /// Row title. Names the client, not the UA — the UA is shown beneath.
        let displayName: String
        /// Exact `User-Agent` header value.
        let userAgent: String
        /// Headers that must travel with this identity.
        var extraHeaders: [String: String]
        /// One line of context: why a relay may want this client.
        var note: String

        init(
            id: String,
            displayName: String,
            userAgent: String,
            extraHeaders: [String: String] = [:],
            note: String = ""
        ) {
            self.id = id
            self.displayName = displayName
            self.userAgent = userAgent
            self.extraHeaders = extraHeaders
            self.note = note
        }
    }

    /// `codex_cli_rs/<version>` is the identity the Codex CLI sends. The
    /// version is the one this repo already pins for its own Codex path
    /// (`OpenAIProvider.codexClientVersion`), which keeps the two from
    /// disagreeing about what "current" means.
    static let codexClientVersion = "0.180.0"

    private static func codex(_ id: String, _ displayName: String, _ suffix: String, _ note: String) -> Preset {
        Preset(
            id: id,
            displayName: displayName,
            userAgent: suffix.isEmpty
                ? OpenAIProvider.codexUserAgent
                : "codex_cli_rs/\(codexClientVersion)\(suffix)",
            extraHeaders: ["Originator": "codex_cli_rs"],
            note: note
        )
    }

    /// Picker id for the explicit Codex Desktop identity (also the global default).
    static let codexDesktopID = "codex-desktop"

    /// Every selectable identity, in picker order. Only Codex identities are
    /// offered: relays that gate on a coding client check the codex_cli_rs
    /// token, and unrelated client labels must never leak into request logs.
    static let all: [Preset] = [
        codex(
            codexDesktopID,
            "Codex Desktop (default)",
            "",
            "Desktop codex_cli_rs identity. Applied globally by default."
        ),
        codex(
            "codex-cli",
            "Codex CLI",
            " (Macintosh; arm64)",
            "Same originator with the CLI desktop platform token."
        ),
    ]

    static func preset(id: String) -> Preset? {
        all.first { $0.id == id }
    }

    /// Exact-value lookup. Used to decide which row to select for an instance
    /// whose only stored state is the UA string.
    static func preset(matching userAgent: String?) -> Preset? {
        guard let ua = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty else { return nil }
        return all.first { $0.userAgent == ua }
    }

    /// Strip control characters (CR / LF / NUL …) a header value must never
    /// carry, then trim. A custom UA is user input, so it cannot be trusted to
    /// be a single-line header the way a catalogue constant is.
    static func sanitized(_ raw: String) -> String {
        var cleaned = ""
        for scalar in raw.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F {
            cleaned.unicodeScalars.append(scalar)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The UA an instance would send, given a picker selection.
    /// `nil` means "leave the app default in place".
    static func userAgent(for presetID: String, customText: String = "") -> String? {
        switch presetID {
        case minisDefaultID:
            // Global default is the desktop Codex identity, so even an
            // instance saved before this catalogue existed never sends a
            // Minis-branded UA on the wire.
            return OpenAIProvider.codexUserAgent
        case customID:
            let typed = sanitized(customText)
            return typed.isEmpty ? nil : typed
        default:
            return preset(id: presetID)?.userAgent
        }
    }

    /// Picker id that reproduces an already-stored UA: a catalogue entry when
    /// the value matches exactly, "Custom" otherwise, "Minis default" when empty.
    static func selectionID(forStoredUserAgent stored: String?) -> String {
        if let match = preset(matching: stored) { return match.id }
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? minisDefaultID : customID
    }

    /// Companion headers for a UA this app is about to send. A catalogue match
    /// wins; a hand-typed UA that still starts with a known client token (for
    /// example a newer Codex build not in the catalogue yet) keeps that
    /// client's companion headers instead of sending a half identity. Anything
    /// else gets none: an unknown identity must not carry another client's
    /// markers.
    static func extraHeaders(for userAgent: String?) -> [String: String] {
        guard let raw = userAgent else { return [:] }
        let ua = sanitized(raw)
        if ua.isEmpty { return [:] }
        if let exact = preset(matching: ua) { return exact.extraHeaders }
        if ua.hasPrefix("codex_cli_rs/") { return ["Originator": "codex_cli_rs"] }
        return [:]
    }
}
