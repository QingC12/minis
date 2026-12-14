# iOS-only 裁剪 + 白名单客户端 UA 伪装

本副本基于 [OpenMinis/OpenMinis](https://github.com/OpenMinis/OpenMinis) 的
`master`（浅克隆，commit 见 `git log -1`），做了两件事：只保留 iOS 源码，
以及在「添加供应商」界面加入白名单客户端 User-Agent 的**列表选择**。

---

## 1. 改动清单（逐文件）

### 1.1 裁剪掉的 Android 部分

| 路径 | 内容 | 处理 |
|---|---|---|
| `src/android/` | Android 应用全部源码（Kotlin/Compose，57 MB） | 删除 |
| `deps/proot/` | PRoot 子模块（Android 沙箱），`BUILDING.md` 表格标注 "Android sandbox" | 删除（同时从 `.gitmodules` 移除） |
| `deps/build_proot.sh` | 用 NDK 交叉编译 proot + libproot-loader.so / libproot-loader32.so | 删除 |
| `deps/build_rclone_android.sh` | gomobile 打 `rclone.aar` | 删除 |
| `scripts/prepare_android_sandbox.sh` | 下载 Alpine minirootfs 供 Android 使用 | 删除 |
| `scripts/gen_debug_skill_android.sh` | Android 调试技能生成 | 删除 |
| `scripts/check_android_locale.py` | Android 本地化检查 | 删除 |

同步修改：

- `BUILDING.md`：删除整个 `## Android` 章节；删掉 proot 子模块表行、Android
  customization 复制步骤、Android 故障排查条目；介绍段与故障排查里的
  "iOS / Android / PRoot" 表述收敛为 iOS。
- `scripts/update_models_dev.sh`：删掉 `ANDROID_DEST` 与复制到 Android assets 的两行。
- `README.md`：顶部加 iOS-only 说明。

**保留**（iOS 构建需要，勿删）：`deps/ish`（iSH ARM64 子模块、iOS 沙箱内核）、
`deps/aot`（AOJIT 镜像与录制工具）、`deps/lame-3.100`、`deps/ffmpeg-patch`、
`deps/rclone-mobile`、`deps/talloc`、全部 `deps/build_*.sh` 中除 proot 外的脚本、
`src/shared`（跨端规格与测试向量，iOS 单测会读）。

### 1.2 新增：白名单客户端 UA 目录

`src/ios/Providers/ClientUserAgentPreset.swift`（新增文件）

- `Preset`：`id` / `displayName` / `userAgent`（完整头值）/ `extraHeaders` / `note`。
- `all`：可选客户端清单。当前包含
  Codex CLI、Codex Desktop/TUI/VS Code、OpenCode 1.x、OpenCode 2.x、Claude Code、
  DeepSeek Harness、ZCode、pi、omp、Cursor、Cline、Roo Code、Kilo Code、Trae。
- `codexClientVersion = "0.159.0"`：与 `OpenAIProvider.codexClientVersion` 同值，
  满足中转站 "Codex CLI >= 0.150" 的下限。
- `extraHeaders`：Codex 预设带 `Originator: codex_cli_rs`，避免只有 UA 没有
  originator 的半身份。
- 选择**按 UA 字符串反查**（`selectionID(forStoredUserAgent:)`），不新增持久化字段，
  因此配置库 / 同步 / 备份格式完全不变；手输值自动落到 "Custom…"。

### 1.3 修改：新增供应商页面

`src/ios/Views/Providers/AddProviderView.swift`

- 新增 `@State selectedUserAgentPresetID`（默认 `minisDefaultID`）与
  `@State customUserAgentInput`。
- 新增 `clientUserAgentSection`：Picker 列出 "Minis default" + 全部预设 + "Custom…"；
  选中后以等宽字体显示将发送的完整 UA 与一行说明；选 "Custom…" 时出现输入框。
- 插入位置：`customBaseURLSection` 之后、API Format 之前，仅当
  `offersClientUserAgent` 为真（API-key 模式、非语音模板、已填 Custom API Base、
  类型属于 OpenAI/Responses/OpenRouter/xAI/Kimi/Anthropic —— 与
  `ProviderInstance.supportsCustomUserAgent` 一致）时出现。
- `saveApiKeyInstance()`：写入 `customUserAgent: resolvedUserAgent`。默认档仍写
  `nil`，未动过的表单产出的配置与改造前逐字节一致。
- `hasUnsavedInput`：选了客户端身份也算"有未保存输入"，退出确认会拦一下。

### 1.4 修改：供应商详情页

`src/ios/Views/Providers/ProviderInstanceDetailView.swift`

- `customUserAgentSection`：原来的自由文本 `SettingsFormField` 换成
  `Picker`（Minis default / 预设 / Custom…）；仅 Custom 分支显示原输入框。
- 新增 `@State userAgentIsCustom`，让 "Custom…" 选中后不会因存储值未变而弹回预设行。
- 新增 `applyUserAgentSelection(_:instance:)`：选预设立即写盘，选 Custom 只展开输入框
  （空值不能覆盖掉原本可用的 UA）。
- `saveCustomUserAgent`：加 `guard userAgentIsCustom`，防止切到预设后输入框的
  `onDisappear` 把旧文本写回去盖掉刚选的预设。

### 1.5 修改：请求头注入

`src/ios/Providers/LLMProviderFactory.swift` → `applyCustomUserAgent`

```swift
provider.extraHeaders["User-Agent"] = ua
for (name, value) in ClientUserAgentPreset.extraHeaders(for: ua)
where provider.extraHeaders[name] == nil {
    provider.extraHeaders[name] = value
}
```

只对 `supportsCustomUserAgent`（自定义 base 的非 OAuth 实例）生效；OAuth 分支在函数
开头就 return，Codex OAuth 自己的 `codex_cli_rs` / `claude-cli` 身份不受影响。

### 1.6 修改：Xcode 工程

`src/ios/Minis.xcodeproj/project.pbxproj`，四处登记新文件（objectVersion 70，Providers
是显式文件组，不是 automatic sync）：

- `PBXBuildFile`：`E5CUA0002 /* ClientUserAgentPreset.swift in Sources */`
- `PBXFileReference`：`E5CUA0001 /* ClientUserAgentPreset.swift */`
- `PBXGroup`（Providers children）：`E5CUA0001`
- `Sources` build phase：`E5CUA0002`

---

## 2. 为什么这样能解决 `client_not_allowed`

请求链路：`ProviderInstance.customUserAgent` →（`applyCustomUserAgent`）→
`OpenAIProvider.extraHeaders["User-Agent"]` → 每个 chat / models / responses / image
请求构造器。原实现只允许手打字符串，中转站按 UA 判定客户端时，一个拼写错误就等于没设。

现在下发的是各客户端真实格式的完整头值，例如：

| 选择 | 实际发送的 `User-Agent` |
|---|---|
| OpenCode (1.x) | `opencode/1.0.0` |
| Codex CLI | `codex_cli_rs/0.159.0` + `Originator: codex_cli_rs` |
| Claude Code | `claude-cli/2.1.321 (external, cli)` |
| Cursor | `Cursor/1.7.3` |
| Cline | `Cline/4.1.16` |

多数中转站只比对斜杠前的 token、版本号不参与校验（`opencode/任意版本` 都过）；
Codex 分支会看版本下限，所以预设取 0.159.0。若某站点另加限制，选 "Custom…" 直接改版本号。

注意：百度/字节这类站点对 UA 的判定实现各不相同，`codex_cli_rs` 在部分网关反而被拒
（只放行 `opencode`、`claude-cli`、`cline`、`cursor`、`trae`、`kilo-code`、`roo-code`、
`zcode`、`pi`、`omp`、`deepseek-harness`）。被拒就换一行预设，不用改代码。

---

## 2.1 已知影响（裁剪的副作用）

上游有 5 个 **standalone** 跨端一致性脚本会把 Android 源码当文本读（`read()` 读不到
返回空串，`check()` 判失败）：

- `MinisTests/Standalone/BackupPortabilityTests.swift`
- `MinisTests/Standalone/CodexModelDiscoveryTests.swift`
- `MinisTests/Standalone/ManualContentTests.swift`
- `MinisTests/Standalone/OpenRouterVoiceCatalogTests.swift`
- `MinisTests/Standalone/TurnLifecycleWireEdgeTests.swift`

它们不是 XCTest，也不会被 `scripts/ios-unit-tests.sh` 默认执行（需显式
`--standalone '<名字>'`）。app 构建与 XCTest 均不受影响。若需要这些断言，
临时恢复单个目录即可：`git checkout HEAD -- src/android`，跑完再删。

其余所有 `src/ios` 源码、资源、`.xcstrings`、iSH/AOJIT 依赖均保持上游原样。

---

## 3. 怎么退回去（还原）

仓库是 git 浅克隆，所有删除都在工作区完成，HEAD 仍保留全部 Android 文件：

```bash
cd D:/本地AI工作区/minis/src

# 3.1 还原 Android 源码与脚本
git checkout HEAD -- src/android
git checkout HEAD -- deps/build_proot.sh deps/build_rclone_android.sh
git checkout HEAD -- scripts/prepare_android_sandbox.sh scripts/gen_debug_skill_android.sh scripts/check_android_locale.py
git checkout HEAD -- .gitmodules

# 3.2 还原 proot 子模块（gitlink 已从索引移除）
git submodule update --init deps/proot

# 3.3 还原文档
git checkout HEAD -- BUILDING.md README.md scripts/update_models_dev.sh

# 3.4 撤销 UA 功能（保留 Android 裁剪）
git checkout HEAD -- src/ios/Views/Providers/AddProviderView.swift \
                     src/ios/Views/Providers/ProviderInstanceDetailView.swift \
                     src/ios/Providers/LLMProviderFactory.swift \
                     src/ios/Minis.xcodeproj/project.pbxproj
rm -f src/ios/Providers/ClientUserAgentPreset.swift

# 3.5 全量回滚到上游状态
git reset --hard HEAD && git clean -fd
```

单文件级别的 UA 改动也可只回退其中一项，其余互不依赖。

---

## 4. 验证

本机是 Windows，没有 Xcode / Swift 工具链，**编译未执行**。在有 Xcode 的机器上：

```bash
cd src/ios
xcodebuild -project Minis.xcodeproj -scheme Minis \
  -destination 'generic/platform=iOS' -configuration Debug build 2>&1 | tail -40
```

预期：`** BUILD SUCCEEDED **`；若报 `cannot find 'ClientUserAgentPreset' in scope`，
说明 `project.pbxproj` 的四处登记没生效（用 Xcode 打开工程重新添加文件即可）。

功能验证（模拟器 + 抓包）：

1. 添加供应商 → 选 OpenAI → 填 API Key → 填中转站 Base URL。
2. 出现 "Client identity (User-Agent)"，选 `OpenCode (1.x)`，下方等宽行显示 `opencode/1.0.0`。
3. 保存后进详情页，该section 的 Picker 应停在 "OpenCode (1.x)"（不是 Custom）。
4. 抓包确认请求头 `User-Agent: opencode/1.0.0`；选 Codex 时应同时出现
   `Originator: codex_cli_rs`。
5. 切回 "Minis default"，请求头回到 `Minis/<version> (iOS <ver>; iPhone)`。

curl 对照（确认中转站是否只认 UA）：

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://<RELAY_HOST>/v1/models \
  -H 'Authorization: Bearer <KEY>' \
  -H 'User-Agent: opencode/1.0.0'
# 200 → 该 UA 被放行；403 client_not_allowed → 换一个 token 再试
```

---

## iOS 27 SDK 依赖与 `MINIS_IOS27_SDK`

上游 `main` 用到了 iOS 27 SDK 才有的符号，Xcode 26.x（SDK 26.5）编不过：

| 文件 | 符号 |
|---|---|
| `Views/ContentView/Support/FoldAvoidance.swift` | `GeometryProxy.reservedRegions(kind:)`（27.1） |
| `Views/Chat/AIChatView/Floating/FloatingWindowChrome.swift` | 同上 |
| `Views/ContentView/Support/ToolbarVisibilityPriority.swift` | `ToolbarItemVisibilityPriority`、`ToolbarContent.visibilityPriority(_:)`（27.0） |
| `Views/ContentView/Support/VerticalBarProbe.swift` | `UITraitCollection.verticalBarEdge`、`systemTraitsAffectingVerticalBarEdge`（27.1） |
| `Views/Chat/AIChatView/Toolbar/ChatToolbarHost.swift` | `UIBarButtonItem.visibilityPriority`、`UIBarButtonItemVisibilityPriority`（27.0） |

这些代码块现在都在 `#if MINIS_IOS27_SDK` 里：默认不定义 → 编成降级实现
（折叠避让不偏移、垂直条探测恒为 false、工具栏优先级用系统默认）。用 Xcode 27
构建时加上这个条件即可恢复原行为：

```bash
xcodebuild ... SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) MINIS_IOS27_SDK'
```

受影响的只是 iPhone Duo 折叠/垂直工具条适配，与 API Key、供应商、User-Agent 伪装无关。

---

## Responses API 中转站：必须流式（`stream: true`）

上游把"非官方 OpenAI 的 Responses 端点"当作可以用 `stream: false`，实测不成立。
两个 sub2api 系中转站的真实回显：

| 站点 | `stream: false` | `stream: true` |
|---|---|---|
| `api.keyruo.com` | `403 {"code":"batch_processing_not_allowed","message":"本站仅支持流式交互编程（stream=true），不支持非流式同步调用与批处理脚本"}` | `200`，SSE 正常 |
| `api.xingchiapi.com` | 无响应，60s 超时 | `200`，SSE 正常 |

Minis 里只有 `sendMessage`（Quick Test、标题生成、model-use 桥接）写死 `stream: false`，
所以这几条路径在两家站上必然失败；`streamMessage`（正常对话）本来就是流式，不受影响。

改动（`src/ios/Providers/OpenAI/OpenAIProvider.swift`）：

```swift
// 原
let isCodexOAuthBackend = !useChat && !forceResponsesAPI && isOAuth && customBaseURL == nil
// 新
let responsesNeedsStream = !useChat && (isOAuth || customBaseURL != nil)
```

即：除"`api.openai.com` + API Key + 无自定义 base"这一种官方场景外，所有 Responses
调用都走 `sendMessageViaStream`（内部用 `streamMessage` 收完 SSE 再拼成单条响应）。

配套两处（顺带修掉官方端点同款 400）：

1. `parallel_tool_calls` 只在 `tools` 非空时写入。OpenAI 的校验是
   `'parallel_tool_calls' is only allowed when 'tools' are specified`，而 Quick Test 不传 tools。
   Codex 后端例外，它的 body 形状属于 `codex_cli` 指纹，保持无条件写入。
2. 流式请求补 `Accept: text/event-stream`（`streamRaw` 与 `buildResponsesAPIRequest`
   的非 Codex 分支），部分网关靠这个头决定回 SSE 还是回一次性 JSON。

### 配置这两家站

```
类型      : Responses API (v3)
Base URL  : https://api.keyruo.com        （自动追加 /v1 保持开）
            https://api.xingchiapi.com
模型      : gpt-6.3-astra / gpt-6.1-sol   （手填，内置列表没有）
            xingchiapi 只有 gpt-6.3-astra，gpt-6.1-sol 会 404
User-Agent: Codex CLI                     （xingchiapi 的 /v1/models 不带白名单 UA 直接 500）
```

`/v1` 重复不会出现：`resolvedAPIBase` 在 `appendV1` 打开时会先剥掉 base 尾部的 `/v1`。

### 验证脚本

```bash
BASE=https://api.keyruo.com; KEY=<KEY>
curl -sS -N "$BASE/v1/responses" \
  -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
  -H 'User-Agent: codex_cli_rs/0.159.0' -H 'Accept: text/event-stream' \
  -d '{"model":"gpt-6.3-astra","stream":true,"store":false,
       "input":[{"role":"user","content":[{"type":"input_text","text":"Reply with exactly: OK"}]}],
       "max_output_tokens":128}'
# 预期：event: response.created …  "delta":"OK" … response.completed
```
