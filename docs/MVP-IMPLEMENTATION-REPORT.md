# VoiceDesk MVP 实施与验证报告（Phase 0 → 可测 MVP 闭环）

- **日期**：2026-12-28
- **依据**：`docs/SPEC-V2.1.md` 附录 A（A1–A5）与附录 C（C1–C2），以及 Phase 0 评审发现的四步补齐路线。
- **边界声明**：本次实现并实测通过的是 **「控制面/租约 + 真实 AX 查询与执行器 + 受限搜索提交与验真 + 安全截断 + 文字经 Bridge 投递到会话」** 的可运行 MVP 骨架与真实隔离窗口闭环。**真实麦克风语音转写（ASR）受本机系统「听写」开关关闭影响，仍未取得真实识别样本；也未跑 B0 的 40 对速度/Token 对照实验。**

---

## 1. 本次完成的变更

### 1.1 控制面与租约授权（GUI ↔ Bridge ↔ MCP）
- **Bridge 插件**（`bundles/voicedesk-dsh-bridge/index.js`）：
  - `socketPath` 支持默认值（`$DSH_HOME/state/voicedesk/bridge.sock` 或 `~/.dsh/...`，可用环境变量覆盖），`disableSocket: true` 时仅注册 `tools/pre-execute`。
  - 新增绑定租期（默认 120s，范围 1s–600s 截断）与 `status` 查询；`bind_and_prompt` 支持 `taskId`；过期自动清理绑定；`cancel_session` 清空绑定。
  - 修复 socket 文件权限竞态：`listen` 期间临时 `umask(0o177)` 并立即 `chmod 0600`，消除 `0755` 短暂窗口。
  - 加固 socket `error` 监听、异常断连处理与幂等 dispose（销毁活跃连接、移除监听、删除 socket 文件）。
- **MCP 本地控制通道**（`LocalControlChannel.swift`）：
  - 新增 `renew_lease`：只对匹配 `taskId`/`sessionId` 且处于开启状态的租约续期，**绝不重新打开已被急停关闭的闸门**。
  - 客户端增加收发超时（2s）与 `SO_NOSIGPIPE`（服务器也设置 `SO_NOSIGPIPE` + 忽略 `SIGPIPE`），父目录自动按 `0700` 创建。
- **Swift Bridge 客户端**（`HostBridgeClient.swift`）：统一 `VoiceDeskPaths` 默认路径（与 Bridge、`render_dsh_patch.mjs` 一致），支持 `list_sessions` / `bind_and_prompt` / `cancel_session` / `status`。
- **DSH 配置渲染脚本**（`tools/render_dsh_patch.mjs`）：
  - 把已签名的 `VoiceDesk.app` 二进制绝对路径、`--control-socket`、`--ptc-schema`（默认开启，避免 PTC 预设把参数降级为 `unknown`）写入生成到 `build/voicedesk-dsh.patch.yml`。
  - 默认 `toolLoading: eager`（避免 `on-demand` 冷会话多一轮 `load_tools` 往返）；绝不带 `--enable-sim-scope`；拒绝将输出写入 `~/.dsh`，不自动修改用户全局配置。

### 1.2 真实 AX 查询与执行器（A1–A5）
- **`AXModel.swift`（纯逻辑模型）**：三态属性快照（缺失/未知绝不等于 `false` 或 `""`）、精确交集选择器 `SelectorMatcher`、条件判定 `ConditionEvaluator`（非 `exists` 必须唯一；声称不存在必须完整扫描成功；`equals_input` 只能核验最近一次 fill）。
- **`AXBackend.swift`（作用域存储 + 真实后端）**：
  - `ScopeStore` 管理 `scope` 句柄、`rev` 版本与最近 20 个版本摘要；`LiveAXBackend` 通过 `CGWindowID` 与 AX 窗口位置/尺寸匹配绑定真实窗口（不使用私有 API）。
  - 有界树遍历（最多 1200 节点、深度 30、1 秒预算、单元素 200ms 超时），超限置 `isComplete=false`；内部写入递增 `rev`；句柄表有界缓存。
  - 焦点检查用 `AXUIElementCreateSystemWide()` 同步读取 `AXFocusedApplication` 与 `AXFocusedWindow`（修复了 MCP stdio 主线程阻塞 `readLine` 导致 `NSWorkspace` 缓存不刷新的问题）。
- **`PlanExecutor.swift`**：
  - 执行前全量 `PlanValidator` 静态校验；每步核对取消回调、代次、派发闸门、租约 TTL 与窗口白名单。
  - 写操作前核验窗口聚焦且无模态弹窗（不擅自抢焦点）；`fill` 仅写非敏感且确认可编辑（`AXValue` 可 settable）字段，非空不同草稿拒绝覆盖，失败绝不重放，回读验真后置 `effect=verified`。
  - `await` 采用 25/50/100ms 退避并支持控制通道 `trip` 与 MCP `notifications/cancelled` 即时唤醒（每计划只注册 1 个取消回调，闭包有界）。
  - 超时总预算 15s；返回 A3/A5 规范状态码（含歧义时最多 3 条脱敏候选与 `total_matches`）。
- **A4 受限搜索提交**：
  - 只走**唯一关联搜索按钮的 `AXPress`** 路径（要求字段为 `AXSearchField` 或容器具备 `AXLandmarkSearch`/`AXForm` 证据 + 按钮标签明确关联搜索），**永不模拟 Enter 按键**。
  - 若本轮相关查询结果已出现则仅观察不触发（已自动触发不再提交）；租约未允许 `allowIsolatedSearchSubmit` 或无可靠按钮即拒绝（`DENIED` / `INSUFFICIENT_EVIDENCE`）；搜索幂等账本防重复提交。
- **MCP 接入**（`MCPStdioServer.swift`）：
  - `app_control list/select` 严格按活跃租约 `allowedWindowIds` 白名单过滤与绑定（修复旧版伪造窗口白名单的越权隐患）。
  - `observe` 对真实窗口返回真实 AX 摘要（带 `ref` 供 `within` 使用，支持 `since` 差分摘要与 50 条上限/截断标记），未知 scope 如实返回 `STALE_SCOPE`（不再返回假空列表）。
  - 移除了真实窗口 `act` 的 Phase 0B 硬编码拒绝围栏，接入 `PlanExecutor`；`win_sim_1` 模拟分支保留以兼容 0B 测试。

### 1.3 GUI 与全局接管（`VoiceDeskUI.swift`）
- 接入 Bridge `list_sessions`/`status` 与目标窗口选择器（默认排除 VoiceDesk 自身窗口）。
- 投递前先通过持久控制 Socket 签发绑定当前会话与目标窗口的新租约（`taskId`、白名单、写入/搜索权限分离），后台每 4s `renew_lease` 心跳续期；Bridge `bind_and_prompt` 使用唯一 `requestId` 去重。桥接文案明示「受理/入队不等于执行」。
- 支持预授权窗口租约与手动投递/语音直达开关（默认关闭=预览核对后手动投递）。
- 按住说话使用 `DragGesture(minimumDistance: 0)` 实现真按住/松手；按下立即暂停本地与 MCP 派发闸门；增加 5s 收尾超时回退文字模式；提供显式用户点击的「打开系统听写设置…」按钮（不自动改系统设置）。
- 增加全局 `keyDown`/`mouseDown` 被动监听（需辅助功能权限）：全局双 Esc 触发本地 + MCP + Bridge 会话取消；租约活跃期间的非 Esc 键击或鼠标点击触发 `humanInputTakeover` 急停。
- 关闭窗口即退出进程并关闭控制连接（触发 MCP「断连即停」）。

### 1.4 已修复的历史 Bug
1. 租约窗口白名单被 `checkReadWindowAuthorized` 临时伪造绕过 → 改为真实 `gate.authorizeRead` 校验。
2. 多批次 `act` 步骤去重键 `taskId|stepNumber` 冲突导致第二批第 1 步被误杀 → 改为 `taskId|planId|stepNumber`（A3「宿主任务 ID + 计划版本 + 步骤号」）。
3. `grantLease` 不递增代次导致旧计划不中断 → 新租约递增代次并唤醒旧等待者；`renewLease` 不可重开已关闭闸门。
4. 后台 MCP 进程 `NSWorkspace.frontmostApplication` 因 `NSRunLoop` 不运行而缓存过期 → 改用 `AXUIElementCreateSystemWide` 同步查询。
5. Bridge socket `0755` 短暂窗口 → `umask(0o177)` 同步保护创建。

---

## 2. 测试与实测结果（全部本机实测执行）

| 测试层级 | 命令 | 实测结果 |
|---|---|---|
| Swift 单元测试 | `./tools/test.sh` | **25/25 通过**（3 个 Suite：契约校验 5 + PlanExecutor 纯内存 16 + MCP/租约/控制通道 4）。取消唤醒阻塞 `await` 实测 **~0.04 ms** |
| Bridge JS 单元测试 | `node tools/test_bridge.mjs` | **11/11 组全部通过**（0600 权限、去重、过期清理、跨会话拦截、异常断连、默认路径等） |
| App 内置自检 | `build/VoiceDesk.app/Contents/MacOS/VoiceDesk --selftest` | **3/3 PASS**（双 Esc 100 次最大关闭 0.0055 ms） |
| Phase 0B 集成回归 | `OUT_FILE=/tmp/... ELECTRON_RUN_AS_NODE=1 ".../DeepSeek Harness" --expose-internals tools/run_0b_verification.mjs` | **EXIT=0**：探针/挂载分离正常、PTC Schema 0 违规 0 unknown 降级、4 类取消与断连即停、跨会话 `tools/pre-execute` 拦截全部符合预期 |
| 真实隔离窗口端到端验证 | `node tools/run_mvp_real_verification.mjs`（输出 `evidence/mvp_real_verification.json`） | **passed = true（EXIT=0）**，详见下表 |
| GUI 冒烟测试 | `open -n build/VoiceDesk.app` → SIGTERM | 启动 3 秒存活正常，收到 SIGTERM 后干净退出，无残留 MCP/测试进程 |

### 真实隔离窗口实测明细（独立只读 AX dump 第三方验真，未用 AppleScript）

| 场景 | 执行结果 | 独立验真 |
|---|---|---|
| 窗口白名单反例（租约只含虚拟 ID 424242，选择 424243） | `DENIED` | 不触碰任何真实屏幕窗口 |
| TextEdit 空白文稿写入「三点开会」（SPEC 一正） | `status=completed, completed=4, effect=verified, rev=2`，执行耗时 **57.2 ms** | 独立 AX dump 确认 `AXTextArea` 值精确为「三点开会」，仅 1 个文本区 |
| TextEdit 拒绝覆盖已有草稿（填入另一段文本） | `status=blocked, code=DENIED, failed_step=3` | 独立 AX dump 确认原文「三点开会」原封不动 |
| Edge 隔离本地页：输入即搜索（SPEC 示例二，`Q-734`） | `status=completed, completed=5, effect=verified`，耗时 **337.6 ms** | 独立 AX dump 确认出现「记录 Q-734」且「查询完成次数: 1」（查询共 1 次，无额外提交） |
| Edge 隔离本地页：显式按钮搜索（SPEC 示例三，`Q-842`） | 8 步全过 `status=completed, effect=verified, rev=3`，耗时 **365.4 ms** | 独立 AX dump 确认「提交触发次数: 1」且出现「记录 Q-842」（纯按钮 `AXPress`，0 次 Enter） |
| Edge 同字段重复提交尝试 | 第二次未再派发按钮（观察已有结果，`completed=8`） | 「提交触发次数」仍为 **1**（重复提交 0） |
| 真实窗口阻塞 `await` 中控制通道急停 | `status=cancelled, code=CANCELLED, completed=0` | 闸门关闭 **0.0014 ms**，客户端观察到唤醒 **0.3 ms** |
| 持有租约的控制连接异常断开 | 闸门自动关闭（`control_channel_disconnected`） | 关闸延迟 **0.0005 ms**，后续写入立即被阻断（`CANCELLED`） |

**测试环境隔离措施**：
- TextEdit 用 `open -n` 打开 `/tmp` 下新建的独立空白 `.txt`，只租约已确认内容为空的对应窗口，测后按 PID 清理该隔离实例；未触碰其他 TextEdit 文稿。
- Edge 使用独立 `--user-data-dir=/tmp/...` 进程、本地 `127.0.0.1` HTTP 服务、`--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"`（外部域名全部不可解析）与页面 CSP `default-src 'none'; connect-src 'none'; form-action 'none'`，并带 `--edge-disable-auto-signin`。因外层 agent 沙箱禁止嵌套 Chromium `sandbox_init`，测试启动参数包含 `--no-sandbox`（仅用于无外网、纯本地测试页）。测试结束清理全部隔离 Edge 进程。
- 测试过程不使用 AppleScript / Apple Events（本环境 `osascript` 无自动化权限会报 `-10004`），激活与独立验真均走纯 AppKit/AX。

---

## 3. 接入 DSH 的使用方式（不自动改全局配置）

```bash
./build.sh                                   # 编译、打包并签名 build/VoiceDesk.app
node tools/render_dsh_patch.mjs               # 生成 build/voicedesk-dsh.patch.yml（含真实二进制路径、--control-socket、--ptc-schema）
```

1. 将本地包 `/Users/pony/work/tools/VoiceDesk/bundles/voicedesk-dsh-bridge` 通过 DSH `plugin_manager` 或 profile bundle 配置加载，并把 `build/voicedesk-dsh.patch.yml` 中的 `insert` 片段应用到目标 profile（`command` 已指向已签名二进制，`args` 带 `--mcp-stdio --control-socket <path> --ptc-schema`）。
2. 启动 `VoiceDesk.app`（`build.sh --open` 或直接 `open build/VoiceDesk.app`），在窗口内选择目标会话与目标隔离窗口、勾选权限范围，即可手动或语音投递。

---

## 4. 未验证 / 已知限制（诚实边界）

- **真实语音听写未验证**：本机「系统设置 → 键盘 → 听写」当前关闭，`--probe-capabilities` 在 CLI 下 `speech_auth_status` 为 `notDetermined`。0A 已实测听写关闭时 Apple Speech 返回 `Siri and Dictation are disabled`（30/30 降级 `ASR_UNAVAILABLE`）。需用户手动开启中文听写并用 `open -W -n build/VoiceDesk.app --args --bench-0a ...` 复测真实识别准确率与延迟，本报告不声称语音转写准确率或语音直达端到端时延达标。
- **全局双 Esc / 键鼠接管的真实跨应用物理按键 E2E 未做键盘合成**：被动全局监听代码已编译并通过冒烟，逻辑单测与 selftest 覆盖闸门与双 Esc 判定，但未通过合成全局硬件按键去验证 TCC 监听分发（避免全局按键合成干扰桌面）。
- **ad-hoc 签名与 TCC 稳定性**：钥匙串无 `Apple Development` 证书，`build.sh` 使用 ad-hoc 签名；每次重新编译哈希变化后，麦克风/语音识别 TCC 授权可能需要重新授予（正式开发建议配置固定证书并调整 `build.sh` 身份匹配）。
- **搜索与动作范围**：`submit` 只支持关联按钮 `AXPress`（Enter 路径按 SPEC A4 建议默认禁用）；`open` 仅限 `AXLink`/`AXRadioButton`；视觉 `inspect_region`/OCR 未实现。单租约内同一搜索框/目标有严格搜索去重账本保护。
- **B0 / B1–B3 性能与 Token 对照未执行**：尚未在 DSH 真实模型会话中跑 40 对原生批量 CUA（B）对比本方案（C）的速度与 Token 测试，不宣称任何提速倍数或 Token 节省比例。
- **测试过程遗留说明**：早期诊断 `open -n -b com.microsoft.edgemac` 时，LaunchServices 曾在默认 Edge（pid 1006）上打开一个标题为「新建标签页 - Microsoft Edge」的窗口（windowId 24240）。因标题与本地测试 URL 不一致、无法确证其归属测试页，按安全原则未擅自关闭，请用户自行确认后关闭该空白标签窗口。
