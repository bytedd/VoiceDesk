# VoiceDesk 本地大脑 10× 场景跃升完整落地技术方案

> [!IMPORTANT]
> **刚性约束（全阶段严格遵守）**
> 1. **零新模型**：仅复用现有 `Qwen3.5-4B-MLX-4bit`（262K 线性注意力 + 原生多图视觉 + 开关式 Thinking）、`Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit`（9 音色 / 12 语种方言 / `instruct` 风格）以及 macOS 系统内置 `Apple Speech` / `Apple Vision OCR`。
> 2. **零外部组件**：不引入第三方 CLI、数据库服务、MCP 插件或新 Python 依赖包；仅使用 macOS 15 原生 Framework、系统自带工具与现有 `mlx-voice-brain` Python 3.12 运行时。
> 3. **零核心体验回退**：保持 `Swift 6.2` 严格并发、`PrivacyGuard` Fail-Closed 隐私护栏、`< 80 ms` 硬件 VPIO AEC 全双工打断，以及固定证书签名复用权限机制。

---

## 一、目标架构总览

将本地大脑从「单轮 8 原语路由器」升级为「**分层感知 → 意图门控 → 多专家 KV-Cache 推理 → 2~3 步微闭环执行 → 事件主动守望**」的本地多模态 OS 大脑：

```mermaid
flowchart TD
    Voice["Apple Speech 离线流式 ASR + VPIO AEC 全双工打断"] --> Tier0["Tier-0 确定性路由 (<40ms)<br/>VoiceActionRouter + 个人别名记忆"]
    Tier0 -- 命中 --> Exec["LocalOSSkillExecutor"]
    Tier0 -- 未命中 --> Gate["Tier-0.5 意图门控 & 动态上下文装配 (<15ms)<br/>Context Bus 2.0 (选区/按需剪贴板/窗口Tab/菜单/轨迹)"]

    Gate --> Loop["Tier-1 / 1.5 本地微闭环控制器 (LocalBrainMicroLoop)<br/>预算: <=3步 / <=2.5s / 严格 turnId 隔离"]

    subgraph LocalMLX["本地 MLX 推理内核 (127.0.0.1:11435)"]
        Cache["LRU 多槽位 Prefix KV-Cache 池<br/>路由 / 视觉 / 写作 / 规划 / 口语 / 文档会话"]
        Qwen["Qwen3.5-4B-MLX-4bit<br/>动态 enable_thinking + 多图 ROI"]
        PyEval["/v1/eval 安全确定性计算沙箱"]
        TTS["Qwen3-TTS-0.6B-CustomVoice<br/>9音色 × 12语种 × instruct × 长文分段"]
    end

    Loop <--> Cache
    Cache --> Qwen
    Loop -- "OBSERVE (静默只读)" --> Obs["本地观察器<br/>选区 / 剪贴板 / Retina OCR / ROI放大<br/>Spotlight / EventKit / Git与端口探针 / PyEval"]
    Obs -- "结构化 Observation (<=600 tok)" --> Loop

    Loop -- "ACT / MACRO (1~5步)" --> Safety{"是否命中高危写护栏?"}
    Safety -- 否 --> Exec
    Safety -- 是 --> Confirm["复用独立琥珀色确认卡<br/>SideEffectConfirmationLedger"]
    Confirm -- 用户确认 --> Exec

    Exec --> Keys["macOS 原生执行面<br/>AX控件 -> OCR vref -> SoM网格<br/>AXMenuBar全菜单 / 原位写入 / Shortcuts / CoreAudio"]
    Loop -- "需跨仓库深度改码或超预算" --> DSH["Tier-2 后台 DSH (自动携带已采集上下文)"]

    subgraph Background["后台事件与记忆层 (零 GPU 空闲)"]
        Watch["AXEventWatcher 盯屏守望器"]
        Mem["SQLite3 本机记忆库 (0600)<br/>别名自学习 / 闪念速记 / 场景宏"]
    end
    Watch -- "构建/下载完成或报错" --> TTS
    Loop --> TTS
```

---

## 二、核心协议与 4B 小模型防翻车设计

### 1. 4B 模型稳定承接 10× 场景的三条工程铁律
1. **绝不把 30+ 工具塞进同一个 System Prompt**：通过 **Tier-0.5 意图门控** 按需注入上下文，并通过 **多槽位专家 Prefix KV-Cache** 将不同能力拆成独立小专家（每个专家 Prompt ≤ 550 tokens，可见动作 ≤ 10 个），彻底避免 4B 幻觉与 KV-Cache 穿透。
2. **确定性计算与检索 100% 外包给代码**：数学/汇率/时间/正则/JSON、全盘文件检索、日历冲突、Git/端口查询均由 Swift 原生 API 或 Python 安全沙箱执行，4B 只负责意图翻译与一句话口语总结。
3. **严格有界闭环 + 秒级回退 DSH**：`LocalBrainMicroLoop` 强限制 `maxSteps = 3`、`maxElapsedMs = 2500`，连续两次相同观察自动熔断；一旦超出本地能力边界，携带已采集的清晰 OCR/选区/Git 摘要无缝移交 DSH。

### 2. 扩展本地动作协议（向后兼容现有 `<<<ACTION:{...}>>>`）

保持「先流式吐口语正文，末尾再附控制块」的设计，确保首字朗读零额外延迟；扩展三类控制块：

- **静默观察（驱动微闭环，本轮不朗读过渡废话）**：
  ```text
  <<<OBSERVE:{"tool":"ocr_screen","args":{"include_image":true}}>>>
  ```
- **单步动作（向后兼容所有现有动作，新增原语）**：
  ```text
  <<<ACTION:{"type":"menu_action","query":"导出为 PDF"}>>>
  ```
- **本地原子宏链（单轮最多 5 步，每步可带轻量等待）**：
  ```text
  <<<ACTION:{"type":"macro","steps":[{"type":"open_target","target":"Visual Studio Code"},{"type":"window_layout","layout":"left_half"},{"type":"open_target","target":"Google Chrome"},{"type":"window_layout","layout":"right_half"}]}>>>
  ```

### 3. `server.py` 本地推理接口升级（完全向后兼容）

文件：[server.py](file:///Users/pony/work/tools/VoiceDesk/services/mlx-voice-brain/server.py)

| 接口 | 新增字段 / 能力 | 说明 |
| :--- | :--- | :--- |
| `POST /v1/chat/completions` | `cache_slot: str \| None`<br>`enable_thinking: bool = False`<br>`thinking_budget: int = 128`<br>`document_cache_key: str \| None` | • **多槽位 LRU Prefix Cache（默认 6 槽位）**：按 `(slot, sha256(system_prompt))` 命中，文本/视觉/写作/规划/口语专家互不驱逐。<br>• **文档会话缓存**：传入 `document_cache_key` 时缓存 `[system + 长文档]` 前缀，连续追问 10 轮均百毫秒首字。<br>• **动态 Thinking**：`enable_thinking=True` 时放开思考，超过 `thinking_budget` token 时自动注入 `</think>\n` 强制收敛到答案，防止 4B 陷入无限思考。 |
| `POST /v1/eval` | `expression: str`<br>`mode: "math" \| "datetime" \| "json" \| "regex" \| "unit"` | 纯 Python AST 白名单沙箱（无 `import` / 无文件 / 无网络 / 100ms 超时），彻底消灭 4B 算术、时间戳与 JSON 格式化幻觉。 |
| `POST /v1/audio/speech/stream` | `voice`（9 音色）<br>`language`（12 语种/方言）<br>`instruct`（情绪/语速）<br>`long_form: bool = False` | 解除 `max_audio_tokens <= 220` 单句硬上限（长文模式按子句切块流式生成，保留毫秒级 `/v1/audio/speech/cancel` 抢占）。 |
| `GET /health` | 新增 `cache_slots`、`available_voices`、`supported_languages` | 供 Swift 端与诊断窗口展示实时缓存命中率与可用音色。 |

---

## 三、分阶段详细落地设计

### Phase A：感知升维 + 混合视觉 + 推理内核升级（预计 2 天，核心体验 3× 跃升）

> [!NOTE]
> **零新增系统权限**：Phase A 100% 复用现有麦克风、离线语音、辅助功能与屏幕录制权限。

#### A1. `server.py` 推理内核升级
- **改动文件**：
  - [server.py](file:///Users/pony/work/tools/VoiceDesk/services/mlx-voice-brain/server.py)
  - [FastBrainClient.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/FastBrainClient.swift)
- **关键实现**：
  1. 将 `MLXVoiceBrainEngine` 的单个 `_sys_cache_text / _sys_base_cache` 升级为 `OrderedDict[str, CachedPrefixEntry]`（LRU 上限 6 槽位，单槽位估算显存安全裁剪，切换专家槽位零重算）。
  2. 为 `mlx_vlm` 和 `mlx_lm` 两条链路统一打通 `enable_thinking` + `thinking_budget`（在流式生成中监控 `<think>` 后的 token 计数，超预算立即无缝闭合思考并继续生成最终回答）。
  3. 新增 `POST /v1/eval` AST 安全沙箱计算端点，并在 `FastBrainClient` 增加 `evaluateDeterministic(...)` 异步方法。
  4. `FastBrainClient.streamChat` 支持传 `cacheSlot`、`enableThinking`、`thinkingBudget`、`documentCacheKey`；新增 `streamMultiImageVisionChat(images: [String], ...)` 支持多图输入。

#### A2. Context Bus 2.0：划词直读、按需剪贴板与短期桌面轨迹
- **改动 / 新增文件**：
  - 修改 [DesktopContextBus.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/DesktopContextBus.swift)
  - 新增 `Sources/VoiceDeskCore/LocalClipboardAndSelection.swift`
- **关键实现**：
  1. **零剪贴板污染划词读取 (`AXSelectionReader`)**：
     - 读取 `kAXFocusedUIElementAttribute` → `kAXSelectedTextAttribute`（超时 15ms，自动跳过 `AXSecureTextField` 与 `PrivacyGuard` 黑名单应用）。
     - 同时读取聚焦控件的角色（`AXTextArea` / `AXTextField`）、是否可写（`AXUIElementIsAttributeSettable(..., kAXSelectedTextAttribute / kAXValueAttribute)`）及光标前后局部上下文（≤ 600 字）。
  2. **原位文本写入与替换 (`AXTextWriter`)**：
     - 优先通过 `AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute, newText)` 实现**无剪贴板破坏的原位替换/插入**；
     - 若目标应用（如部分 Electron 编辑器）不支持 `kAXSelectedTextAttribute` 写入，退化为「临时保存剪贴板 → 写入 → `⌘V` → 150ms 后恢复原剪贴板」。
     - **安全护栏**：对非空草稿整框覆盖 (`replace_all`) 默认触发确认卡；仅替换用户明确划选的片段或向空白处插入可直接执行。
  3. **剪贴板按需感知 + 纯内存 10 条环形历史 (`ClipboardRingBuffer`)**：
     - 监听 `NSPasteboard.general.changeCount`（轻量 1s 轮询，仅存内存，App 暂停/退出即清空；自动跳过 `org.nspasteboard.ConcealedType` / `TransientType` 密码管理器标记）。
     - 支持文本、URL、文件路径与图片（`PNG/TIFF` 自动缩放编码为 data URI，供本地 VLM 直接看“我刚截的图”）。
     - **绝不默认注入 Prompt**，仅在 Tier-0.5 检测到「剪贴板 / 复制的 / 刚截的图 / 上一条复制」等意图时才按需读取。
  4. **10 分钟短期桌面轨迹环 (`DesktopTrailBuffer`)**：
     - 在 `NSWorkspace.didActivateApplicationNotification` 时记录 `(appName, bundleId, windowTitle, activeURL, timestamp)` 最近 20 条，支持“切回刚才那个文档 / 刚看的网页”。

#### A3. 混合视觉引擎（Retina OCR + VLM + ROI 放大 + 双图对比）与本地视觉点击
- **改动文件**：
  - [VisionInspector.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/VisionInspector.swift)
  - [LocalOSSkillExecutor.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/LocalOSSkillExecutor.swift)
  - [VoiceDeskViewModel+ContinuousVoice.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/VoiceDeskViewModel+ContinuousVoice.swift)
- **关键实现**：
  1. **Retina OCR + 低分图双路看屏**：
     - `captureFrontmostWindowForLocalVision` 同时返回原分辨率 `CGImage`（用于本地 `VisionInspector.recognizeText` 提取清晰代码/报错/表格文字，按 Y→X 排序压缩到 ≤ 1200 字）和 `896px` PNG base64（用于 4B 理解排版、图标、颜色和图表）。
     - 缓存最近 1 帧窗口截图（纯内存，30s 过期）用于「双图对比（刚才 vs 现在）」。
  2. **两阶段 ROI 局部高清放大（Coarse-to-Fine Crop）**：
     - 允许视觉专家在看不清小字时输出 `<<<OBSERVE:{"tool":"crop_zoom","args":{"box":[x,y,w,h]}}>>>`，从缓存的原分辨率 `CGImage` 裁出 1:1 高清局部（≤ 896px）再送入 4B 第二轮精读。
  3. **本地三段点击与标注降级（彻底激活闲置视觉代码）**：
     - 升级 `LocalOSSkillExecutor.executeClickVisibleElement` 与 `executeAnnotateVisibleElement`：
       - **第 1 段（~15ms）**：现有 `AXUIElement` 控件树匹配；
       - **第 2 段（~100ms）**：若 AX `.notFound` 且有屏幕录制权限（且通过 `PrivacyGuard`），自动抓当前窗口跑 `VisionInspector.recognizeText` → 用 `AXVisibleCandidateScorer` 匹配文字行 → 通过 `VisionCoordinateMapper` 映射精准点击或绘制箭头标注；
       - **第 3 段（~700ms，仅用户明确要求点图标/无字元素）**：调用 `VisionInspector.drawSoMGrid(cols:4, rows:4)` 生成带 `g1..g16` 编号图送本地 Qwen3.5-4B 选格号 → 点击/标注（高危词一律拦截走确认卡）。

---

### Phase B：本地微闭环 + macOS 四把万能钥匙 + 本地确认卡复用（预计 3~4 天，场景再翻 3×）

#### B1. 本地微闭环执行器 (`LocalBrainMicroLoop`)
- **新增 / 改动文件**：
  - 新增 `Sources/VoiceDeskCore/LocalBrainMicroLoop.swift`
  - 修改 [FastBrainClient.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/FastBrainClient.swift)
  - 修改 [VoiceDeskViewModel+ContinuousVoice.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/VoiceDeskViewModel+ContinuousVoice.swift)
- **关键实现**：
  1. **Tier-0.5 意图门控 (`LocalIntentGate`)**：在进 4B 前 5ms 内根据语音文本 + 前台 App 选择专家槽位（`router` / `vision` / `writing` / `planner` / `tutor`）并预装配 1~2 块精准上下文（例如检测到“翻译/改写/润色/解释这段”自动预读 `AXSelectionReader`）。
  2. **有界 ReAct 循环**：
     - `maxSteps = 3`，总墙钟预算 `2500ms`（视觉/复杂思考放宽到 `4500ms`）。
     - 每一步检查 `Task.isCancelled` 与 `sessionFSM.isCurrentTurn(turnId)`，用户一插话毫秒级终止。
     - 当模型输出 `<<<OBSERVE:{...}>>>` 时，静默执行本地观察器并将 `<observation>...</observation>`（硬截断 ≤ 600 tokens）追加到临时消息队列，发起下一轮推理（命中同一专家 KV-Cache 槽位）。
  3. **本地宏链 (`LocalMacroAction`)**：
     - 支持最多 5 步 `LocalOSAction` 顺序执行，步骤间复用 `AXEventWatcher` 或自适应短延迟（如 `open_target` 后等前台窗口切换成功再执行 `window_layout`）。
     - 任一步触发 `.escalateToDSH` 或 `.blocked` 立即停止后续步骤并清晰反馈。

#### B2. 全应用 `AXMenuBar` 动态操控引擎
- **新增文件**：`Sources/VoiceDeskCore/AXMenuBarNavigator.swift`
- **关键实现**：
  1. 遍历前台应用 `kAXMenuBarAttribute` → 顶层 `AXMenuBarItem` → 2~3 层子 `AXMenuItem`（严格 25ms 时间预算，按 `(pid, appVersion)` 内存缓存 30 秒，跳过禁用项 `kAXEnabledAttribute == false`）。
  2. 提取每个菜单项的路径（如 `文件 > 导出为 PDF…`）、快捷键提示及 `AXUIElement` 句柄。
  3. 在 Tier-0.5 检测到应用操作动词或由 4B 发出 `menu_action(query)` 时，先用本地打分器匹配唯一高置信度菜单项；若有歧义则把 Top-12 候选注入 4B 二选一。
  4. **高危护栏**：复用 `HighRiskActionClassifier`，对「退出 / 删除 / 清空废纸篓 / 抹掉 / 重置 / 发送 / 注销」等菜单项强制弹出确认卡。

#### B3. macOS 原生 OS 技能集
- **新增文件**：`Sources/VoiceDeskCore/LocalOSBridges.swift`
- **改动文件**：
  - [LocalOSAction.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/LocalOSAction.swift)
  - [LocalOSSkillExecutor.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/LocalOSSkillExecutor.swift)
  - [FullDuplexAudioEngine.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/FullDuplexAudioEngine.swift)
  - [Info.plist](file:///Users/pony/work/tools/VoiceDesk/Info.plist)
- **模块清单（全部零外部依赖）**：
  1. **Spotlight 全盘文件检索 (`SpotlightFileBridge`)**：
     - 封装 `NSMetadataQuery` / `/usr/bin/mdfind`（超时 400ms，返回 Top-8 路径与修改时间），支持「打开我昨天改的那个 PPT」「找叫发票的 PDF」「打开最新截图」。
  2. **Apple Shortcuts 动态接入 (`ShortcutsBridge`)**：
     - 启动后异步缓存 `/usr/bin/shortcuts list`（刷新周期 5 分钟），将用户的快捷指令名动态加入 `asrContextualStrings`；支持 `run_shortcut(name, input)`（写/外部副作用类走确认卡）。
  3. **原生系统日历、提醒与计时器 (`CalendarAndReminderBridge`)**：
     - 使用 macOS `EventKit`（`EKEventStore`）：只读查询今日/明日日程、查找空闲时段；写操作创建日程/提醒事项（通过语音简述确认或在胶囊展示创建卡片）。
     - 内置轻量本地计时器 / 番茄钟（`Task.sleep` + 胶囊倒计时角标 + 到点 `Qwen3-TTS` 语音播报 + 系统通知）。
  4. **系统硬件与多屏窗口增强**：
     - **`CoreAudio` 输出设备切换**：在 `AudioOutputRouteInspector` 增加列出所有输出设备并调用 `AudioObjectSetPropertyData(..., kAudioHardwarePropertyDefaultOutputDevice, ...)`，支持「切到 AirPods / 切到外放」。
     - **窗口与标签增强**：新增 `move_next_screen`（移到副屏）、`split_pair(appA, appB)`（双应用左右分屏）、`switch_window(query)`（按标题/App 切到指定窗口）、`switch_tab(query)`（扫描浏览器 `AXTabButton` 切换标签页）、`toggle_dark_mode`（深浅色切换）。
     - **Finder 选中项读取**：通过 `NSAppleScript` 获取 Finder 当前选中的文件路径列表（仅在用户提到「选中的文件」时触发）。
  5. **开发者安全只读本机探针 (`DevReadOnlyProbe`)**：
     - 使用 `Foundation.Process` 直接传参数组（**严禁 `/bin/sh -c` 拼接，零命令注入风险**），超时 800ms，严格只读白名单：
       - `git_status`：`git -C <projectDir> status -sb` + `diff --stat` + `log -n 5 --oneline`（项目目录自动从当前窗口标题/URL/工作区映射）；
       - `port_probe`：`/usr/sbin/lsof -nP -iTCP:<port> -sTCP:LISTEN`；
       - `system_vitals`：电池（`pmset -g batt`）、磁盘（`df -h /`）、Top-5 CPU/内存进程（`ps -Arcwwwxo pid,%cpu,%mem,comm`）。
  6. **`Info.plist` 隐私说明补全**：
     - 增加 `NSCalendarsFullAccessUsageDescription`、`NSRemindersFullAccessUsageDescription`、`NSAppleEventsUsageDescription`（仅当用户触发对应技能时系统才会弹窗授权）。

#### B4. 本地大脑复用独立琥珀色高危确认卡
- **改动文件**：
  - [VoiceDeskViewModel.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/VoiceDeskViewModel.swift)
  - [VoiceDeskViewModel+ContinuousVoice.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/VoiceDeskViewModel+ContinuousVoice.swift)
- **关键实现**：
  - 在 `VoiceDeskViewModel` 中实例化一个本进程共用的 `localConfirmationLedger = SideEffectConfirmationLedger()`（直接复用 [SideEffectConfirmation.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/SideEffectConfirmation.swift) 的完整一次性审批、SHA-256 `planHash` 绑定、高亮框绘制与过期作废逻辑）。
  - 现有确认卡 UI 的「允许 / 拒绝」按钮同时支持分发到 MCP 通道或 `localConfirmationLedger`，无需再写第二套确认卡片 UI。

---

### Phase C：事件驱动主动守望 + 个人记忆自学习 + 语音多模态体验封神（预计 3~4 天，达成 10×）

#### C1. 盯屏守望器 (`ScreenWatchManager`)
- **新增文件**：`Sources/VoiceDeskCore/ScreenWatchManager.swift`
- **关键实现**：
  1. 支持同时挂载最多 2 个后台守望任务（例如：“盯着这个终端，跑完或报错了叫我”、“盯着这个构建页面，变绿了告诉我”）。
  2. 底层直接复用 [AXEventWatcher.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/AXEventWatcher.swift) 订阅目标 `pid` 的 `AXValueChanged / AXTitleChanged / AXLayoutChanged` 事件（节流 1.5s），对非 AX 窗口退化为 3s 定时计算局部像素感知哈希（dHash，几乎 0 CPU、0 GPU）。
  3. 当检测到状态变化命中结束条件（如关键字 `Build Succeeded / PASSED / error: / Done / 100%` 或内容稳定静默 6s 后再变），触发 1 次本地 4B 总结 + `Qwen3-TTS` 播报 + 胶囊高亮提醒，并自动卸载观察者。
  4. 用户说「别盯了 / 取消守望」或暂停服务时立即清理。

#### C2. 零依赖本机 SQLite 记忆与速记库 (`LocalBrainMemoryStore`)
- **新增文件**：`Sources/VoiceDeskCore/LocalBrainMemoryStore.swift`
- **关键实现**：
  - 直接 `import SQLite3`（macOS 系统内置 `/usr/lib/libsqlite3.dylib`），数据文件落盘于 `~/Library/Application Support/VoiceDesk/memory.sqlite3`（权限强制 `0600`，开启 WAL 模式与 FTS5 全文检索）。
  - 三张核心表：
    1. **`personal_aliases`（个人口语别名自学习）**：`(spoken_phrase, target_kind, target_value, hit_count, updated_at)`。用户说一次「以后我说开小飞机就是打开 Clash」或纠偏后自动入库，自动注入 `DesktopContextSnapshot.asrContextualStrings` 并进入 Tier-0 优先命中。
    2. **`voice_notes`（闪念语音速记与待办）**：`(id, content, tags_json, due_at, source_app, source_url, created_at)` + FTS5 索引。支持「记一下…」「帮我找上周记的关于接口的那条」，并可一键导出到本地 Markdown 文件夹。
    3. **`user_macros`（自定义场景模式）**：`(trigger_phrase, steps_json, created_at)`。支持用户口头录制或预设「工作模式 / 会议模式 / 下班模式」。

#### C3. 释放 `Qwen3-TTS` 全能力：可打断长文伴读 + 多语种口语私教
- **改动 / 新增文件**：
  - [server.py](file:///Users/pony/work/tools/VoiceDesk/services/mlx-voice-brain/server.py)
  - [AssistantVoiceSpeaker.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/AssistantVoiceSpeaker.swift)
  - [AssistantSpeechReply.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/AssistantSpeechReply.swift)
  - 新增 `Sources/VoiceDeskCore/LocalReadingSession.swift`
- **关键实现**：
  1. **交互式长文伴读 (`LocalReadingSession`)**：
     - 来源支持当前划选文本、剪贴板长文、当前窗口 OCR 提取文本。
     - 将长文切分为带索引的自然段落队列，逐句流式送入 `Qwen3-TTS` 播报并维护当前朗读游标 `currentParagraphIndex`。
     - 复用现有全双工 VPIO AEC：用户随时插话「停一下，刚才那句啥意思？」「跳过这段」「念慢一点」「接着念」，系统先暂停游标、用 4B 回答插话问题（结合当前段落上下文），答完后说「继续」即可无缝续读！
  2. **多语种音色与情景风格**：
     - 支持 9 个内置音色（`Vivian / Serena / Ryan / Aiden / Uncle_Fu / Ono_anna / Sohee / Eric / Dylan`）与语速/风格指令（如“沉稳播报 / 温柔缓慢 / 四川话轻松说”）。
  3. **全离线口语陪练模式 (`tutor` 专家槽位)**：
     - 用户说「跟我练英语口语 / 练日语对话」，切换至 `tutor` KV-Cache 槽位 + 自动切换对应语言高自然度音色（如英语 `Ryan / Aiden`、日语 `Ono_anna`、韩语 `Sohee`）+ 同步调整 Apple Speech 识别语种（支持 `en-US` / `ja-JP` 等本机离线语种包，若缺失则提示并在中英混合下兜底）。

#### C4. 菜单栏面板增量 UI（严格遵守 4pt 网格）
- **改动文件**：[MenuBarPopoverView.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/MenuBarPopoverView.swift)、[CapsuleHUDView.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/CapsuleHUDView.swift)
- **最小增量原则**（不破坏现有紧凑布局）：
  1. 在 `settingsCard` 内新增一个可折叠的「本地大脑能力」分组（4pt 网格）：
     - 音色下拉选择器（9 音色试听）
     - 快捷能力状态指示（划词/菜单/Spotlight/日历/守望）与按需权限引导入口
  2. 胶囊 HUD 增加轻量徽标：
     - `localReading`（伴读中，显示段落进度）
     - `watching`（后台守望中，小绿点提示）
     - `localThinking`（深度思考中，区别于普通快脑）

---

## 四、文件变更总览

| 阶段 | 文件路径 | 类型 | 核心职责 |
| :--- | :--- | :--- | :--- |
| A | [server.py](file:///Users/pony/work/tools/VoiceDesk/services/mlx-voice-brain/server.py) | 修改 | 多槽位 LRU KV-Cache、文档会话缓存、`enable_thinking`+预算控制、`/v1/eval`、TTS 多音色/长文流式 |
| A | [FastBrainClient.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/FastBrainClient.swift) | 修改 | 扩展协议解析（`OBSERVE`/`macro`/新原语）、多专家 Prompt、多图与 Thinking 请求客户端 |
| A | `Sources/VoiceDeskCore/LocalClipboardAndSelection.swift` | 新增 | `AXSelectionReader`、`AXTextWriter`、纯内存剪贴板环、10 分钟桌面轨迹环 |
| A | [DesktopContextBus.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/DesktopContextBus.swift) | 修改 | 融合选区/剪贴板按需入口、动态注入个人别名与 Shortcuts 到 `asrContextualStrings` |
| A | [VisionInspector.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/VisionInspector.swift) | 修改 | Retina OCR + 低分图双路捕获、ROI 局部高清二次裁剪、最近帧双图缓存 |
| B | `Sources/VoiceDeskCore/LocalBrainMicroLoop.swift` | 新增 | Tier-0.5 意图门控、有界 3 步 ReAct 微闭环、2~5 步原子宏执行器 |
| B | `Sources/VoiceDeskCore/AXMenuBarNavigator.swift` | 新增 | 全应用 `AXMenuBar` 动态扫描、缓存、模糊打分与安全触发 |
| B | `Sources/VoiceDeskCore/LocalOSBridges.swift` | 新增 | Spotlight、Apple Shortcuts、`EventKit` 日历提醒、定时器、Finder 选区、只读 Dev 探针 |
| B | [LocalOSAction.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/LocalOSAction.swift) / [LocalOSSkillExecutor.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/LocalOSSkillExecutor.swift) | 修改 | 新增动作枚举、AX→OCR `vref`→SoM 三段视觉点击/标注、多屏/Tab/音频设备执行 |
| B | [FullDuplexAudioEngine.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/FullDuplexAudioEngine.swift) | 修改 | CoreAudio 输出设备枚举与切换 |
| B | [VoiceDeskViewModel+ContinuousVoice.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/VoiceDeskViewModel+ContinuousVoice.swift) | 修改 | 接入 `LocalBrainMicroLoop`、本地高危确认卡复用、伴读/守望生命周期集成 |
| B | [Info.plist](file:///Users/pony/work/tools/VoiceDesk/Info.plist) | 修改 | 补全 Calendar / Reminders / AppleEvents 用途描述 |
| C | `Sources/VoiceDeskCore/ScreenWatchManager.swift` | 新增 | 基于 `AXEventWatcher` + dHash 的低功耗盯屏守望器 |
| C | `Sources/VoiceDeskCore/LocalBrainMemoryStore.swift` | 新增 | 本机 `SQLite3`（`0600` + FTS5）别名自学习、闪念速记与自定义场景宏 |
| C | `Sources/VoiceDeskCore/LocalReadingSession.swift` | 新增 | 可随时插话打断与断点续读的长文伴读状态机 |
| C | [AssistantVoiceSpeaker.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/AssistantVoiceSpeaker.swift) / [MenuBarPopoverView.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDesk/MenuBarPopoverView.swift) | 修改 | 音色/语种/风格透传、长文分段播放、4pt 网格增量设置与胶囊状态 |

---

## 五、端到端验证与验收标准

每个阶段落地后均按 [CLAUDE.md](file:///Users/pony/work/tools/VoiceDesk/CLAUDE.md) 规范完整验证，通过后才进入下一阶段：

1. **编译、签名与单元测试**
   - `./build.sh --debug`（验证固定证书签名成功、Swift 6 零警告零并发错误）
   - `./tools/test.sh`（覆盖新增的协议解析、Micro-Loop 步数/超时熔断、AX→OCR→SoM 降级、`AXMenuBar` 打分、SQLite FTS5 别名与速记、`LocalReadingSession` 打断续读、剪贴板隐私跳过、安全高危拦截等单元测试）
   - `node tools/test_bridge.mjs`（确认现有 DSH Bridge 协议零回归）
2. **本地 MLX 服务端回归验收**
   - 验证多槽位 LRU Prefix KV-Cache 切换不穿透（日志确认缓存命中、二次请求 TTFT `< 250 ms`）
   - 验证 `enable_thinking=True` + `thinking_budget` 正确收敛不超时
   - 验证 `/v1/eval` 拒绝恶意代码（`__import__`、`open`、超长循环）且精确返回数学/时间/JSON 结果
   - 验证 `Qwen3-TTS` 多音色（`Vivian` / `Ryan` / `Ono_anna` / `Eric`）与长文流式打断取消
3. **安全与隐私红线回归**
   - 密码管理器 / `AXSecureTextField` 环境下：`AXSelectionReader`、OCR、截图全部 Fail-Closed 拦截
   - 剪贴板仅在显式触发时读取，密码管理器 `ConcealedType` 条目绝不入环
   - 高危菜单项、非空草稿整框覆盖、写入型快捷指令必弹独立琥珀色确认卡
4. **性能 SLA 与 UI 快照验收**
   - Tier-0（含个人别名）：`< 40 ms`
   - Tier-1 常规快脑（KV-Cache 命中）：首字 `< 250 ms`
   - Retina OCR + 4B 视觉精读：`< 1.5 s`；整套 Micro-Loop 严格 `<= 2.5 s`（视觉 `<= 4.5 s`）
   - 运行 `VOICEDESK_MENU_SNAPSHOT_DIR=/tmp/vd-snap build/VoiceDesk.app/Contents/MacOS/VoiceDesk` 检查浅色/深色模式下菜单栏面板与胶囊 HUD 视觉无错位。
