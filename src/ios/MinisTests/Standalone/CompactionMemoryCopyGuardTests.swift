#!/usr/bin/env swift
// [FIX-261106-06] Source guards: auto-compact can be turned off again
// (Settings > Appearance > Context, minis-config chat.autoCompact) and open
// chats follow it; the Compact Above confirmation no longer says it cannot be
// undone; the /memory command describes what off really does; ContextPolicy's
// manualCompactAllowed says what it is used for. Each new string is in the
// catalog with zh-Hans and zh-Hant.
//
// Run: swift CompactionMemoryCopyGuardTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }

let vm = source("Agent/Chat/AIChatViewModel.swift")
let send = source("Agent/Chat/AIChatViewModel+Send.swift")
let appearance = source("Views/Settings/AppearanceSettingsView.swift")
let builtins = source("Shared/Config/ConfigRegistry+Builtins.swift")
let chatView = source("Views/Chat/AIChatView/AIChatView.swift")
let slash = source("Agent/Chat/AIChatViewModel+SlashCommands.swift")
let policy = source("Agent/Chat/ContextPolicy.swift")

check("global auto-compact settings file owns the master switch",
      vm.contains("static let enabledKey = \"chat.autoCompact.enabled\"")
      && vm.contains("static let tokenLineKey = \"chat.autoCompact.tokenLine\"")
      && vm.contains("static let turnLineKey = \"chat.autoCompact.turnLine\""))
check("send auto-compacts and continues without prompting",
      send.contains("case .needsCompact:") && send.contains("compactAndSend()")
      && !send.contains("showCompactBeforeSendPrompt = true")
      && vm.contains("var autoCompactSetting: Bool { AutoCompactSettings.enabled }"))
check("Settings > Appearance has the switch and thresholds",
      appearance.contains("@AppStorage(AutoCompactSettings.enabledKey) private var autoCompact")
      && appearance.contains("Toggle(AppLocalized(\"Auto-Compact\"), isOn: $autoCompact)")
      && appearance.contains("TextField(\"0\", value: $autoCompactTokenLine, format: .number)")
      && appearance.contains("TextField(\"90\", value: $autoCompactTurnLine, format: .number)"))
check("minis-config chat.autoCompact on the same global key",
      builtins.contains("path: \"chat.autoCompact\"") && builtins.contains("userDefaultsKey: AutoCompactSettings.enabledKey"))
check("Compact Above no longer says it cannot be undone",
      !chatView.contains("compacted into a summary. This cannot be undone.") && chatView.contains("choose Revert Compact."))
check("/memory no longer claims reads are unaffected",
      !slash.contains("reads unaffected") && !slash.contains("Reads are unaffected")
      && slash.contains("Memory off: not read or written in this chat."))
check("manualCompactAllowed documents its real use", policy.contains("the manual compact\n    /// actions (/compact, Compact Above) do not consult it"))

let catalog = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: ios.appendingPathComponent("Localizable.xcstrings")))) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
for k in ["Auto-Compact",
          "When a chat nears its model's context limit, compact older messages into a summary and send without asking. Off by default: Minis asks first. The \"Compact & Enable Auto-Compact\" button turns this on.",
          "Messages above this point will be compacted into a summary. To undo it later, tap the info button on the divider and choose Revert Compact.",
          "Memory on: read and written in this chat. Tap to turn off.",
          "Memory off: not read or written in this chat. Tap to turn on.",
          "Memory on for this chat: memory is read and can be written.",
          "Memory off for this chat: memory is no longer read or written."] {
    let l = (catalog[k] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
    check("localized: \(k.prefix(40))", l["zh-Hans"] != nil && l["zh-Hant"] != nil)
}

if failures == 0 { print("🎉 all checks passed") } else { print("❌ \(failures) FAILED"); exit(1) }
