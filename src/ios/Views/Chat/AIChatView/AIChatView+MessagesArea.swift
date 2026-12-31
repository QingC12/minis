//
//  AIChatView+MessagesArea.swift
//  Minis - chat page (AIChatView)
//
//  AIChatView, message area: the message list container with its top inset,
//  scroll-to-top / bottom buttons, the floating tool preview, and the content
//  width cap for regular size classes.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

extension AIChatView {
    // MARK: - Messages

    /// [T-scheduled-banner] On iOS 26 the content runs behind the navigation
    /// bar and the top banners, so the list adds their height to its top
    /// inset; earlier iOS lays the list out below both.
    static func listTopInset(forTopBanners height: CGFloat) -> CGFloat {
        if #available(iOS 26, *) { return height }
        return 0
    }

    var messagesArea: some View {
        // [T-ios-crash-objectdestroy-sendbutton-uaf] The list stores every
        // closure below. Written as `{ vm.retry() }` each one captured the
        // whole AIChatView (`vm` is a property of it), and iOS 16 crashed
        // destroying that stale copy (`destroy for CollectionViewMessageListV3`).
        // Now they capture one class reference each: `vm`, or the channel for
        // the four that need this view's state.
        let vm = vm
        return ZStack {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                onRetryMessage: { [vm] in vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { [vm] in vm.retry(); vm.forceScrollToBottom.send() },
                // [T-ios-assistant-header-open-soul] Routed through the same
                // handler every `minis://` link in the transcript uses, so the
                // identity row and an agent-authored
                // `[Soul](minis://settings/soul)` link land identically —
                // no second navigation path to keep in sync.
                onOpenSoulSettings: { [composerActions] in _ = composerActions.send(.openSoulSettings) },
                onEdit: { [composerActions] msgId in _ = composerActions.send(.editMessage(msgId)) },
                onDeleteFrom: { [vm] in vm.deleteFromMessage($0) },
                onWithdraw: { [vm] in vm.withdrawQueuedMessage($0) },
                onResume: { [vm] in vm.resume(); vm.forceScrollToBottom.send() },
                onStop: { [vm] in vm.stopCurrentCommand() },
                onBrowserTakeover: { [vm] in vm.browserTakeoverActive = true },
                onTakeoverDone: { [vm] in vm.resumeFromBrowserTakeover() },
                onCompact: { [composerActions] msgId in _ = composerActions.send(.compactMessage(msgId)) },
                onRevertCompact: { [vm] in Task { await vm.revertCompact() } },
                onForceSync: { [vm] in
                    guard let sid = vm.sessionId else { return }
                    Task {
                        let count = await ChatStore.shared.forceSyncSession(sid)
                        if #available(iOS 17.0, *), count > 0 {
                            SyncCore.shared.scheduleSend(delay: 1)
                        }
                    }
                },
                onShareMessages: { [composerActions] messageId in _ = composerActions.send(.shareMessage(messageId)) },
                maxContentWidth: maxContentWidth ?? 0,
                floatingBarHeight: floatingBarHeight,
                inputBarHeight: inputBarHeight,
                // [FIX-261025-06] The composer's vertical-bar drop (0 when none).
                composerDrop: verticalBarComposerOffset,
                // [FEAT-261025-03] The trailing thumbnail, in the list's space.
                previewDock: toolPreviewDock?.shifted(byX: -messageListGlobalMinX),
                extraTopInset: Self.listTopInset(forTopBanners: topBannersHeight),
                composerLiveHeight: composerLiveHeight,
                // [PERF-261103-01] Rows are on screen: the loading dots go.
                // No fade: the rows are already drawn under the card, and a
                // 0.28 s fade left the dots over the text (vphone frames).
                onFirstFill: { sid in
                    guard listFilledSessionId != sid else { return }
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) { listFilledSessionId = sid }
                },
                // [FIX-261104-14] The fill starts: a reopen may show its dots
                // if rows are still missing after the grace.
                onFirstFillDue: { sid in armReopenDots(sid) }
            )
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .global).minX
            } action: { minX in
                messageListGlobalMinX = minX
            }
            // Empty/loading overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty || vm.isLoadingSession {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/minis/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0 {
                EmptyChatDirectoryTimeline(onBrowse: { showFileBrowser = true })
                    .padding(.horizontal, 24)
            }
        }
        .overlay(alignment: .bottom) {
            // Open the overlay only when at least one button will actually
            // render — i.e. the gate is the OR of the two buttons' own
            // conditions. Otherwise an in-between state (e.g. far from top but
            // within one screen of the bottom, at rest) would mount an empty
            // VStack.
            // [UI-261025-03] In the vertical bar these are bar items instead.
            if !chatUsesVerticalBar && !vm.messages.isEmpty && !vm.isNearBottom {
                VStack(spacing: 10) {
                    // Up-button: walk back one user turn at a time. Visible when
                    // off the bottom AND there's still an earlier turn to jump to
                    // (isAtFirstTurn == false). Once the user has walked all the
                    // way up to the first turn, it hides — nothing further up.
                    if !vm.isAtFirstTurn {
                        Button {
                            vm.forceScrollToTop.send()
                        } label: {
                            // arrow.up.to.line: "jump to a top anchor" reads truer
                            // for the turn-walk / scroll-to-top action than a plain
                            // chevron, and distinguishes it from the down button's
                            // chevron.down. Available since iOS 16 (both our legacy
                            // and iOS 26 floors).
                            scrollFloatingButtonLabel("arrow.up.to.line")
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    // Scroll to bottom — ORIGINAL behavior: shown whenever not
                    // near the bottom (within the 20pt nearBottom threshold), so
                    // it appears as soon as you leave the bottom.
                    Button {
                        vm.forceScrollToBottom.send()
                    } label: {
                        scrollFloatingButtonLabel("chevron.down")
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // [FEAT-261108-03 G6] The buttons' own frame for the floating
                // bubble (the capsule's "scrollButtons" below spans the width).
                .floatingBubbleObstacle("scrollButtons")
                .padding(.trailing, 4)
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
                .padding(.horizontal, 12)
                .padding(.bottom, inputBarHeight + floatingComposerLift)
                .animation(.easeInOut(duration: 0.2), value: vm.isNearBottom)
                .animation(.easeInOut(duration: 0.2), value: vm.isAtFirstTurn)
                .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
                .animation(.easeInOut(duration: 0.2), value: floatingBarHeight)
                // The capsule must not cover these floating scroll-jump buttons.
                .capsuleProtectedFrame("scrollButtons")
            }
        }
        // [T-browser-download-ux-v2] Floating download button — same visual
        // family as the scroll buttons, stacked ABOVE their slot (the scroll
        // group can show up to two 36pt buttons + spacing, so offset by 92pt)
        // so the two never overlap regardless of scroll state. Hidden while
        // the session has no download records.
        .overlay(alignment: .bottom) {
            BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                showDownloadsPanel = true
            }
            // [FEAT-261108-03 G6] Its own frame for the floating bubble.
            .floatingBubbleObstacle("downloadButton")
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            // [FIX-261025-06] Follows the composer down in the vertical bar.
            .padding(.bottom, max(0, inputBarHeight - verticalBarComposerOffset) + floatingComposerLift + 92)
            .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
            .animation(.easeInOut(duration: 0.2), value: floatingBarHeight)
            .capsuleProtectedFrame("downloadButton")
        }
    }

    /// Shared label style for the floating scroll buttons (up / down).
    /// Surface lives in `FloatingCircleButtonSurface` (glass on iOS 26+).
    private func scrollFloatingButtonLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(FloatingCircleButtonSurface.glyphStyle)
            .frame(width: 36, height: 36)
            .modifier(FloatingCircleButtonSurface())
    }

    // MARK: - Floating Tool Preview

    @ViewBuilder
    var floatingToolPreview: some View {
        let allToolBlocks = vm.messages
            .filter { $0.role == .assistant && !$0.isCompactedHistory }
            .flatMap { $0.blocks.filter { $0.toolStatus != nil } }
        if !allToolBlocks.isEmpty {
            // [T-ios-crash-objectdestroy-composer-uaf] Capture `vm` itself, not
            // `self`: these closures are stored in FloatingToolBar, and a
            // captured AIChatView copy crashed in `destroy for FloatingToolBar`
            // (build 25, iOS 16.6).
            let vm = self.vm
            FloatingToolBar(toolBlocks: allToolBlocks, toolSnapshots: vm.toolSnapshots, browserPool: vm.browserTabPool, onBrowserTakeover: { [vm] in
                vm.browserTakeoverActive = true
            }, onTakeoverDone: { [vm] in
                vm.resumeFromBrowserTakeover()
            })
                // [FEAT-261025-03] Where the thumbnail rests, when trailing.
                .onPreferenceChange(ToolPreviewDockKey.self) { dock in
                    toolPreviewDock = dock
                }
        }
    }

    /// [T-token-info-strip] Tool status bar + token info strip, stacked above
    /// the composer and measured as ONE floating block: `floatingBarHeight`
    /// includes the strip, so the message list's bottom inset and the
    /// composer's max height follow it with no extra bookkeeping, and the
    /// strip sits between the tool bar and the input field.
    @ViewBuilder
    var composerFloatingStack: some View {
        let hasTools = hasAnyToolBlocks
        // [T-token-info-strip] Hidden in a new / emptied chat even if a stale
        // summary survived a message deletion.
        let summary = vm.messages.isEmpty ? nil : vm.tokenInfoSummary
        VStack(spacing: 0) {
            if hasTools {
                floatingToolPreview
            }
            if let summary {
                TokenInfoStrip(summary: summary, style: tokenInfoStripStyle)
                    .padding(.top, hasTools ? 6 : 0)
                    // [T-token-info-strip] Minis' composer transition: 0.2s
                    // ease-in-out fade + rise, the same timing the tool bar
                    // uses when it leaves/returns.
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: maxContentWidth)
        .padding(.horizontal, 12)
        // [T-ios-geometry-observer-crash] onGeometryChange replaces the
        // GeometryReader+onAppear+onChange scaffold (see the old note on
        // floatingToolPreview). Reports 0 when nothing is shown.
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newH in
            if abs(floatingBarHeight - newH) > 0.5 { floatingBarHeight = newH }
        }
        .onDisappear {
            floatingBarHeight = 0
            toolPreviewDock = nil
        }
        .animation(.easeInOut(duration: 0.2), value: summary != nil)
        .animation(.easeInOut(duration: 0.2), value: hasTools)
    }

    /// Bottom lift for the floating scroll / download buttons: clears the tool
    /// bar and the token info strip when either is shown.
    var floatingComposerLift: CGFloat {
        let base: CGFloat = hasFloatingPreview ? 80 : 12
        return floatingBarHeight > 0 ? max(base, floatingBarHeight + 12) : base
    }

    /// Whether the floating tool preview is visible.
    private var hasAnyToolBlocks: Bool {
        vm.messages.contains(where: {
            $0.role == .assistant && !$0.isCompactedHistory && $0.blocks.contains { $0.toolStatus != nil }
        })
    }

    // MARK: - Floating Speech Button

    /// Floating read-replies player control (compact ↔ expanded capsule), shown
    /// only when read-replies is enabled.
    @ViewBuilder
    // The read-replies speech capsule is now a SINGLE app-root instance (mounted
    // in MinisApp beside AudioPiPCapsule) so it persists across chat → home. No
    // per-session copy is rendered here anymore.
    var floatingSpeechButton: some View { EmptyView() }

    /// Height the floating scroll-jump button stack occupies right now (0 when
    /// hidden), used to lift the speech control so the two never overlap. Mirrors
    /// the visibility conditions of the jump-button overlay above.
    private var scrollJumpButtonsHeight: CGFloat {
        guard !vm.messages.isEmpty else { return 0 }
        // Up and down buttons now share one condition (!isNearBottom): both are
        // present together or both hidden.
        guard !vm.isNearBottom else { return 0 }
        // Sized for the TALLEST case (both buttons: 2×36 + 10 spacing = 82pt). The
        // control already rests +48pt above the buttons' baseline, so lift the
        // excess over that head start, plus a 10pt gap.
        let maxStack: CGFloat = 2 * 36 + 10
        return max(0, maxStack + 10 - 48)
    }

    /// Whether the floating tool preview is visible.
    private var hasFloatingPreview: Bool {
        hasAnyToolBlocks
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }

    /// [PERF-261103-01] The loading dots wait for the list's first fill
    /// (`listFilledSessionId`). Should that report never come - a session
    /// whose messages all filter out of the list, say - the dots go 3 s after
    /// the messages arrived instead of covering the page for good. A list
    /// busy filling holds the main thread, so this cannot fire in the middle
    /// of a fill.
    func armListFillFallback() {
        guard sessionId != nil, !vm.messages.isEmpty else { return }
        let sid = vm.sessionId ?? "nil-session"
        guard listFilledSessionId != sid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [vm] in
            guard !vm.messages.isEmpty, (vm.sessionId ?? "nil-session") == sid,
                  listFilledSessionId != sid else { return }
            AppLogger(category: "MessageList").warning("[FirstFill] no fill report 3 s after messages arrived sid=\(sid.prefix(8)) msgs=\(vm.messages.count) - dots off")
            listFilledSessionId = sid
        }
    }

    /// [FIX-261104-14] A reopened chat (`CachedViewModel.openedWithMessagesSid`)
    /// keeps its dots back while its first fill waits for the push; they show
    /// only if the list still has no rows `SessionLoadingDots.reopenGrace`
    /// after the fill started (or a reload began). A fill holds the main
    /// thread, so the check is queued one more turn: a report queued during
    /// the fill runs first and the dots never flash before the rows. Called
    /// from inside the list's apply: it only schedules.
    func armReopenDots(_ sid: String) {
        guard cached.openedWithMessagesSid == sid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionLoadingDots.reopenGrace) {
            DispatchQueue.main.async {
                guard listFilledSessionId != sid, reopenDotsDueSessionId != sid,
                      (vm.sessionId ?? "nil-session") == sid else { return }
                AppLogger(category: "MessageList").info("[FirstFill] reopen still has no rows \(Int(SessionLoadingDots.reopenGrace * 1000)) ms after its fill started sid=\(sid.prefix(8)) loading=\(vm.isLoadingSession) - dots on")
                reopenDotsDueSessionId = sid
            }
        }
    }
}

// BEGIN SessionLoadingDots
/// [FIX-261104-14] When a chat that has messages, but no rows on screen yet,
/// may show the loading dots. A first open (messages just loaded) shows them
/// at once and keeps them until the rows are drawn (PERF-261103-01). A reopen
/// from the view model cache does not: its fill only waits for the push, and
/// dots there read as a reload of a chat that was already loaded. It shows
/// them only once the fill has gone `reopenGrace` without rows, or a reload
/// began; from then on they stay until the rows are drawn, like a first open.
enum SessionLoadingDots {
    static let reopenGrace: TimeInterval = 0.3

    static func reopenMayShow(sid: String, openedWithMessagesSid: String?, dueSid: String?) -> Bool {
        openedWithMessagesSid != sid || dueSid == sid
    }
}
// END SessionLoadingDots

// BEGIN TokenInfoStrip
/// [T-token-info-strip-modules] Live token figures shown between the floating
/// tool bar and the composer. Appears only once the conversation has messages
/// and has used tokens (`vm.tokenInfoSummary != nil`), so a new chat stays clean.
///
/// Reference-matched native module grid:
/// - 44x44 leading icon tile with a context-fraction progress bar + hairline
///   separator;
/// - top row: context / uncompressed rounds / speed (1.55 : 0.7 : 1.1);
/// - bottom row: four equal token counters (input / output / cache R / cache W).
///
/// All surfaces use iOS system semantic colors (`ChatColors`), so light and
/// dark appearance adapt automatically. Each figure uses `minimumScaleFactor`
/// + `allowsTightening` inside a fixed-height module so long values (k→M carry,
/// 3290.0k / 1.05M) shrink to fit and are never truncated or hidden.
/// Two looks, picked in Settings > Appearance: `.toolbar` (default) and
/// `.progress` (adds a 2pt context progress line along the bottom).
struct TokenInfoStrip: View {
    let summary: TokenInfoSummary
    var style: TokenInfoStripStyle = .toolbar
    @Environment(\.colorScheme) private var colorScheme

    private let outerCorner: CGFloat = 11
    private let tileCorner: CGFloat = 9
    private let moduleCorner: CGFloat = 7
    private let tileSize: CGFloat = 44
    private let rowGap: CGFloat = 3
    private let columnGap: CGFloat = 4
    private let moduleHeight: CGFloat = 24

    /// [T-token-strip-composer-material] In light mode the strip uses the
    /// exact same surface and shadow as `ComposerSurface`, and its tiles use
    /// `ChatColors.inputIconBg` (the same fill as the composer's +/compress/
    /// thinking/slash buttons) with no hairline outline. Dark mode keeps the
    /// subtle hairlines that already read well against the dark composer.
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        HStack(spacing: 7) {
            iconTile
            Rectangle()
                .fill(ChatColors.inputBorder.opacity(isDark ? 0.8 : 0.45))
                .frame(width: 0.5, height: 30)
            VStack(spacing: rowGap) {
                GeometryReader { geo in
                    let total = max(0, geo.size.width - self.columnGap * 2)
                    HStack(spacing: self.columnGap) {
                        moduleCell(label: self.summary.contextLabel, value: self.summary.contextValue)
                            .frame(width: total * 1.55 / 3.35, height: self.moduleHeight)
                        moduleCell(label: self.summary.roundsLabel, value: self.summary.roundsValue)
                            .frame(width: total * 0.70 / 3.35, height: self.moduleHeight)
                        moduleCell(label: self.summary.speedLabel, value: self.summary.speedValue)
                            .frame(width: total * 1.10 / 3.35, height: self.moduleHeight)
                    }
                }
                .frame(height: moduleHeight)
                HStack(spacing: columnGap) {
                    ForEach(summary.counterFields) { field in
                        moduleCell(label: field.label, value: field.value)
                            .frame(maxWidth: .infinity, minHeight: moduleHeight, maxHeight: moduleHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(2)
        .frame(maxWidth: .infinity, minHeight: 55)
        .background(
            RoundedRectangle(cornerRadius: outerCorner, style: .continuous)
                .fill(ChatColors.inputBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: outerCorner, style: .continuous)
                .stroke(isDark ? ChatColors.inputBorder : Color.clear, lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 2)
        .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.5) : UIColor(white: 0, alpha: 0) }), radius: 8, x: 0, y: -4)
        .overlay(alignment: .bottom) {
            if style == .progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(ChatColors.inputBorder.opacity(0.5))
                        Rectangle()
                            .fill(ChatColors.secondaryText)
                            .frame(width: geo.size.width * summary.contextFraction)
                    }
                }
                .frame(height: 2)
                .padding(.horizontal, 3)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tokenInfoStrip")
    }

    /// Leading 44x44 tile: system bar glyph + 2.5pt context fraction bar.
    private var iconTile: some View {
        VStack(spacing: 5) {
            Image(systemName: "chart.bar.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(ChatColors.inputBorder)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * self.summary.contextFraction))
                }
            }
            .frame(width: 20, height: 2.5)
        }
        .frame(width: tileSize, height: tileSize)
        .background(
            RoundedRectangle(cornerRadius: tileCorner, style: .continuous)
                .fill(ChatColors.inputIconBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: tileCorner, style: .continuous)
                .stroke(isDark ? ChatColors.inputIconBorder : Color.clear, lineWidth: 0.5)
        )
    }

    /// One self-contained module: fixed label + auto-shrinking tabular value.
    private func moduleCell(label: String, value: String) -> some View {
        VStack(spacing: 0) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(ChatColors.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .allowsTightening(true)
            Text(value)
                .font(.system(size: 9, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(ChatColors.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .allowsTightening(true)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 1)
        .padding(.vertical, 1)
        .background(
            RoundedRectangle(cornerRadius: moduleCorner, style: .continuous)
                .fill(ChatColors.inputIconBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: moduleCorner, style: .continuous)
                .stroke(isDark ? ChatColors.inputIconBorder : Color.clear, lineWidth: 0.5)
        )
    }
}

extension TokenInfoSummary {
    /// "上下文 42k/200k · 输入 12k · 输出 3.4k · 缓存读 8k · 速度 45.0 token/秒"
    /// (localized; zero-valued parts are left out).
    var stripText: String {
        var parts: [String] = []
        if contextUsed > 0 {
            if contextWindow > 0 {
                parts.append(String(format: AppLocalized("Context %@/%@"),
                                    TokenCountFormatter.short(contextUsed),
                                    TokenCountFormatter.short(contextWindow)))
            } else {
                parts.append(String(format: AppLocalized("Context %@"),
                                    TokenCountFormatter.short(contextUsed)))
            }
        }
        if input > 0 {
            parts.append(String(format: AppLocalized("Input %@"), TokenCountFormatter.short(input)))
        }
        if output > 0 {
            parts.append(String(format: AppLocalized("Output %@"), TokenCountFormatter.short(output)))
        }
        if cacheRead > 0 {
            parts.append(String(format: AppLocalized("Cache Read %@"), TokenCountFormatter.short(cacheRead)))
        }
        if cacheWrite > 0 {
            parts.append(String(format: AppLocalized("Cache Write %@"), TokenCountFormatter.short(cacheWrite)))
        }
        if tokensPerSecond > 0 {
            parts.append(String(format: AppLocalized("Speed %@ tok/s"),
                                String(format: "%.1f", tokensPerSecond)))
        }
        return parts.joined(separator: " · ")
    }
}
// END TokenInfoStrip
