import Foundation

/// [T-global-auto-compact] Global auto-compact policy shared by every provider
/// and model, including providers added in the future. Values are read from
/// `UserDefaults` at send / in-loop time, so editing them in
/// Settings > Appearance > Context takes effect immediately for open chats.
///
/// Priority for a single model:
///   1. Per-model override in Provider Instance Detail (when explicitly set)
///   2. These global defaults
///   3. Built-in ContextPolicy fallbacks
enum AutoCompactSettings {
    static let enabledKey = "chat.autoCompact.enabled"
    static let tokenLineKey = "chat.autoCompact.tokenLine"
    static let turnLineKey = "chat.autoCompact.turnLine"

    static let defaultEnabled = true
    /// 0 = derive the token line from `ContextPolicy` for the active window.
    static let defaultTokenLine = 0
    /// Default round line for relays that cap conversation turns (1.18).
    static let defaultTurnLine = ContextPolicy.agentLoopCompactLine

    static var enabled: Bool {
        get {
            if let value = UserDefaults.standard.object(forKey: enabledKey) as? Bool { return value }
            // Migrate the legacy "Compact & Enable Auto-Compact" opt-in key
            // when present, otherwise auto-compact is ON globally by default.
            if UserDefaults.standard.object(forKey: AIChatViewModel.autoCompactKey) != nil {
                return UserDefaults.standard.bool(forKey: AIChatViewModel.autoCompactKey)
            }
            return defaultEnabled
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var tokenLine: Int {
        get { max(0, UserDefaults.standard.integer(forKey: tokenLineKey)) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: tokenLineKey) }
    }

    static var turnLine: Int {
        get { max(0, UserDefaults.standard.object(forKey: turnLineKey) as? Int ?? defaultTurnLine) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: turnLineKey) }
    }

    /// Token compaction line: explicit per-model override wins; otherwise the
    /// global line when > 0; otherwise `nil` (ContextPolicy derives from window).
    static func effectiveTokenLine(modelOverride: Int?) -> Int? {
        if let line = modelOverride, line > 0 { return line }
        return tokenLine > 0 ? tokenLine : nil
    }

    /// Turn compaction line: explicit per-model override (including 0 = off)
    /// wins; otherwise the global turn line (0 = off).
    static func effectiveTurnLine(modelOverride: Int?) -> Int {
        if let line = modelOverride { return max(0, line) }
        return turnLine
    }
}
