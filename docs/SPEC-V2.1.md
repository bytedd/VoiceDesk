# Skydive Lite V2.2 · DSH Mac 语音桌面助手｜全阶段完整技术与交互实现方案

**当前基线 · 执行契约 v0.5｜已完整实现 Phase 0–3 全部核心能力与零打扰三层桌面交互，默认对 DSH 全部会话生效（无会话绑定逻辑）。**

**核心决定：模型描述意图，Mac 验证条件并选择操作方式。** 第一阶段打通强制本地离线语音；通用路径不依赖应用专属业务字段；新控件出现时尽量由本机继续，不让模型逐步指挥。所有能力按 **Phase 0 → 1 → 2 → 3** 严格门控开放（`--stage=p1|p2|p3`），未通过前一阶段验证闸门，绝不解锁下一阶段的高危或视觉能力。

速度看用户实际等待时间，比较对象是已经能批量执行的 DSH 原生 CUA。不开启常驻视频上传，不以减少确认、降低成功率或隐藏失败换速度。未与原版 Skydive 同机同任务实测前，不给出相对倍数。

**阅读顺序**：第 1–3 章定义选型边界、全阶段运行链路与演进门控；第 4 章定义已落地的零打扰三层桌面产品交互；第 5 章给出最新代码模块架构映射；附录 A 给出 v0.5 完整协议与安全契约；附录 B 为分阶段验收指标；附录 C 为 DSH 接入与构建交付清单。

---

## 1｜选型和边界

| 项目 | 当前实现决定 | 阶段演进与证据边界 |
| :--- | :--- | :--- |
| **语音** | Apple Speech，`zh-CN`，按住说话，强制本地识别（`requiresOnDeviceRecognition=true`）；内置 `sherpa-onnx` 离线对照桥接 | 本机 M3、macOS 27.3.1、SDK 14.4。无权限、离线能力失效或中断即停，切文字降级，绝不自动切云端 |
| **会话入口** | 签名 Swift 菜单栏代理应用（`LSUIElement=true`，无 Dock 图标、无常驻主窗），**无会话绑定**，默认投递至 DSH 当前活跃会话 | 通过 `@voicedesk/dsh-bridge`（`0600` 本地 Unix Socket）投递最终文本；未连通时自动切换胶囊文字降级与手动重试，绝不模拟回车或偷偷写剪贴板 |
| **工具出口** | DSH Desktop 0.4.0-rc.1，Swift + stdio MCP（`--mcp-stdio --stage=p1\|p2\|p3`），对照原生批量 CUA | 支持 `--ptc-schema` 兼容格式与 `--enable-visual-inspect` 按需注册；通过独立 `0600` 控制通道（`getpeereid == getuid()`）实现断连即停与毫秒级取消 |
| **桌面感知** | Phase 1：AX 作用域查询 + `AXObserver` 事件唤醒；<br>Phase 2：原生/有界滚动、点击、双窗口读写隔离与全屏穿透高亮；<br>Phase 3：Apple Vision 本地 OCR + ScreenCaptureKit 局部 ROI + SoM 网格 | 合成窗口仅用于故障注入，真实应用隔离窗口用于验证泛化，两者分开计分；密码框、隐私应用与登录页在截屏前 100% 拦截 |
| **副作用控制** | Phase 1：仅只读、空白草稿与隔离搜索；<br>Phase 2：原生独立确认卡片放开真实发送/提交/删除 | 任何高危或外部副作用动作均经本地独立确认卡片一次性绑定 `(taskId, planHash)` 确认，模型与屏幕内容不可自批，目标窗口一旦变化立即 `STALE_SCOPE` 作废 |

---

## 2｜一次任务如何运行（全阶段链路）

```text
全局快捷键按住说话 (⌥ + Space) → AVAudioEngine → SFSpeechRecognizer (zh-CN 本地)
  ├─ 部分结果 ──→ 顶部居中胶囊 HUD 实时预览（≤2行，自我纠正本地覆盖，不送模型）
  └─ 松手定稿 ──→ @voicedesk/dsh-bridge → DSH 当前活跃会话（零会话绑定）
                                                   ↓ 完整结构化计划
按住说话 / 点击停止 / 双 Esc / 键鼠接管 / 语音「停」
  └─→ 本地取消闸门 (CancellationGate, 断连即停) ──→ Swift MCP 执行器 (PlanExecutor)
        ├─ [P1] AX 作用域查询 → 校验 → 动作 → 事件唤醒等待 → 验真
        ├─ [P2] 双窗口读写隔离 + 全屏透明高亮框 + 高危动作独立确认卡片
        └─ [P3] 隐私前置拦截 → Apple Vision 本地 OCR (vref) → 授权后 ROI/SoM 裁剪 (g1..g16)
        成功回已验证结果，异常回最小脱敏现场
```

* **听**：`requiresOnDeviceRecognition=true`，`shouldReportPartialResults=true`。部分结果只在胶囊内本地预览，绝不逐段送模型，不凭半句话打开应用、输入或提交。自我纠正（「张三……不对，张珊」）由 `SpeechEngine.resolveSelfCorrection` 本地覆盖，仅将最终版本投递 DSH。无权限、离线失效或中断即停，保留文字降级模式，绝不自动切云端。
* **停**：执行期间按下全局说话键立即触发 `pause_ptt` 暂停派发，不等转写；全局双 `Esc`（300ms 内）、鼠标点击外部区域或大幅移动（>45pt）、全局键盘敲击、胶囊红色「停止」按钮、本地口令「停」以及控制通道断连均可毫秒级关闭 `CancellationGate` 并通知 Bridge 取消当前会话。键鼠接管与双 `Esc` 完全独立于 ASR，新指令绝不自动续跑旧计划。
* **看**：先订阅 `AXObserver`（`AXEventWatcher`）再查，事件仅作唤醒信号，漏报时在截止时间内按 `25/50/100ms` 退避重查。Phase 1 遇到不可读区域停在 `VISUAL_REQUIRED`；Phase 3 开放 `inspect_region`，先经隐私黑名单与敏感控件前置拦截，再执行本地 Apple Vision OCR 输出紧凑文本与 `vref`；仅在用户显式授权 `allowVisualCrop` 且 OCR 仍无法分辨时，才返回 `max_edge ≤ 512` 的裁剪图与 SoM 网格（`g1..g16`）。
* **做**：全计划经 `PlanValidator` 校验后线性执行 `find → assert_unique → do → await → verify`（Phase 3 支持 `find_visual → assert_unique → do(click) → verify`）。每次派发前串行复核取消代次、租约、窗口身份、焦点与权限。写入结果不明只做只读查证并报 `UNVERIFIED_EFFECT`，绝不换输入方式重试。
* **省 Token**：正常只回已验证结果，不回整树或每步 Diff；歧义最多回 3 条脱敏候选；Phase 3 Level 1 本地 OCR 只回紧凑文本与归一化坐标，零图像 Token 消耗。

---

## 3｜全阶段演进路线（Phase 0 – Phase 3）

| 阶段 | 核心目标 | 已落地关键能力与实验 | 门控与止损决策 |
| :--- | :--- | :--- | :--- |
| **Phase 0**<br>*(0A–0E 可行性验证)* | 验证本地语音、DSH 接入、真实应用 AX 暴露与端到端对照 | 0A 离线 ASR 与 `sherpa-onnx` 对照；0B Bridge 路由、审批与取消矩阵；0C TextEdit/Chrome/VS Code 探针；0D 五原语故障注入；0E 对比原生批量 CUA | 语音直达、打断跑通且 0 安全违规，热启动 P50 优于原生批量 CUA 才继续扩建 |
| **Phase 1**<br>*(安全闭环 · `--stage=p1`)* | 跑通「本地语音 → DSH 当前会话 → AX 执行 → 验真」最小闭环 | `app_control` / `observe` / `act`（`open`、`fill`、`submit(search)`）；`AXObserver` 唤醒 + 退避；`CancellationGate` + 断连即停；受限搜索按钮路径 | 仅限只读、空白草稿与隔离搜索；禁止 `scroll`、`click`、高危提交与 `inspect_region` |
| **Phase 2**<br>*(副作用放开 · `--stage=p2`)* | 放开真实应用滚动、点击与高危动作独立确认 | `scroll` / `click` / `submit(send\|submit\|delete)`；双窗口 `access: read \| write` 读写隔离；`HighRiskActionClassifier` 自动拦截；独立确认卡片绑定 `(taskId, planHash)` 一次性消费；确认期间窗口移动即 `STALE_SCOPE`；全屏透明高亮框 | 任何高危操作必须用户亲手点击「确认执行」；仍禁止 `find_visual` 与 `inspect_region` |
| **Phase 3**<br>*(视觉兜底 · `--stage=p3`)* | 适配无 AX 树区域（Canvas、自定义绘制、复杂 Web）与全桌面 | `inspect_region`（Level 1 本地 Vision OCR `vref` + Level 2 授权 SoM 网格 `g1..g16`、`max_edge ≤ 512`）；`find_visual` + Retina/多屏坐标映射；100% 截屏前隐私拦截（1Password/Keychain/Bitwarden/`AXSecureTextField`/登录页） | 隐私拦截发生于像素采集之前；窗口移动或 `rev` 变更立即失效所有 `vref` |

---

## 4｜产品交互设计方案（零打扰三层联动架构）

**设计定位**：零打扰常驻、全局随时唤起、顶部轻量视觉反馈、毫秒级物理接管。  
**核心原则**：**不绑定特定会话**（默认对 DSH 当前活跃会话生效）、不抢夺当前前台应用焦点、无 Dock 图标（`LSUIElement=true`）、无常驻主窗口与悬浮球。

### 4.1 三层联动架构

1. **控制层（菜单栏常驻图标 · `MenuBarController`）**：位于 macOS 顶部状态栏右侧，管总开关、快捷键、权限状态、离线引擎切换与退出。
   - **亮色图标（`waveform`）**：服务已启用，随时可按快捷键唤起。
   - **置灰图标（`waveform.slash`）**：服务已暂停，已释放麦克风管线与全局事件监听。
   - **带呼吸点图标（`waveform.badge.mic` + 呼吸透明度动画）**：正在聆听、规划、执行或待确认中。
   - 展开极简菜单（**无任何会话绑定或会话切换选项**）：
     ```text
     ● 服务状态：已启用 (全局生效)
     ────────────────────────
       暂停服务 / 启用服务
       立即说话（点击触发）
     ────────────────────────
       快捷键：按住 ⌥ + Space  ▸（支持 ⌥+Space / ⌃+Space / ⌥+⌘+Space / ⌃+⌥+Space）
       权限状态：麦克风 ✓ | 语音 ✓ | 辅助功能 ✓  ▸（请求权限 / 打开听写与辅助功能设置 / 引擎切换 / Phase 3 裁剪开关）
     ────────────────────────
       退出助手 (⌘Q)
     ```
2. **唤起层（全局快捷键 + 菜单栏触发）**：
   - 在任意应用中按住全局快捷键（默认 `⌥ + Space`，持久化于 `UserDefaults`）即刻启动本地中文语音识别，松手自动投递最终定稿至 DSH 当前活跃会话。
   - 录音期间按单次 `Esc` 或将鼠标移至胶囊右侧「取消」热区松手，立即丢弃音频，不向 DSH 发送任何文本。
   - 若离线识别不可用或未连通 DSH Bridge，胶囊自动切入「文字降级输入态」，支持编辑并手动提交，绝不切云端、绝不模拟回车或写剪贴板。
3. **反馈层（顶部居中胶囊 HUD + 全屏透明高亮框）**：
   - **顶部居中胶囊 HUD（`CapsuleHUDController`）**：采用原生无边框 `NSPanel`（`.nonactivatingPanel` + `.floating` 层级 + `.canJoinAllSpaces`），自动定位于鼠标所在屏幕 `visibleFrame` 顶部居中偏下（自动避让菜单栏与刘海屏），常规态 `canBecomeKey = false` **绝不抢夺焦点**；仅在「待确认卡片」与「文字降级输入」时允许获取点击/输入焦点。
   - **全屏透明高亮框（`HighlightOverlayController`）**：全屏透明无边框 `NSWindow`（`ignoresMouseEvents = true`，`.floating`），自动完成 Quartz 左上原点到 Cocoa 左下原点及多屏局部坐标换算；执行中绘制系统强调色圆角边框，高危待确认时切换为醒目琥珀色（`systemOrange`）粗边框，完成或中断瞬间立即清除。

### 4.2 顶部居中胶囊 HUD 状态机（7 态 + 降级态）

| 状态 | 视觉表现（顶部居中胶囊） | 桌面联动（Overlay） | 流转与用户操作 |
| :--- | :--- | :--- | :--- |
| **隐藏 (`idle`)** | 完全不可见，清空内存转写缓存 | 无 | 按住全局快捷键 → 进入「聆听中」 |
| **🎙️ 聆听中 (`listening`)** | 4 柱实时声波微动效 + 局部转写预览（≤ 2 行）+ 右侧「取消」热区（菜单栏触发时附「发送」按钮） | 无 | 松手 →「思考中」；单次 `Esc` 或取消区松手 → 丢弃并隐藏 |
| **🧠 思考中 (`thinking`)** | 微进度指示 + “正在规划…” + 红色「停止」按钮 | 无 | 收到 MCP 执行态 →「执行中」；点停止 / 双 `Esc` →「已中断」 |
| **⚡ 执行中 (`executing`)** | 脉冲图标 + 当前动作简述 + 红色「停止」按钮 | 目标控件外围绘制蓝色透明高亮边框（鼠标穿透） | 全部验真 →「完成」；遇高危动作 → 展开「待确认」；任意接管/中断 →「已中断」 |
| **⚠️ 待确认 (`awaitingConfirmation`)** | 胶囊平滑向下展开为**独立确认卡片**：目标应用与窗口名、动作类型、操作内容预览、执行后果、`#planHash`、橙色「确认执行」与「取消」按钮 | 目标控件高亮框切换为醒目琥珀色 | 用户亲手点击「确认执行」才继续；目标窗口移动或内容变化立即失效并提示重来 |
| **✅ 完成 (`completed`)** | 绿勾图标 + 一句话已验真结果 | 立即清除高亮边框 | **2 秒后自动隐藏** |
| **⛔ 已中断 (`interrupted`)** | 暂停/警示图标 + 中断原因简述 | 立即清除高亮边框 | **3 秒后自动隐藏** |
| **⌨️ 文字降级 (`fallbackInput`)** | 明确提示降级原因 + 输入框 + 手动「提交」按钮 | 无 | 手动编辑并提交给 DSH 当前会话；按 `Esc` 关闭 |

---

## 5｜最新代码模块架构映射

项目采用 Swift 6（严格并发检查）+ SwiftUI + AppKit 双 Target 结构（`VoiceDeskCore` 核心库 + `VoiceDesk` 可执行应用）配合 Node.js DSH Bridge 插件：

| 目录 / 文件 | 核心职责 |
| :--- | :--- |
| `Sources/VoiceDeskCore/ProtocolSchema.swift` | v0.5 MCP 工具声明（`app_control` / `observe` / `act` / `inspect_region`）、阶段门控枚举 `CapabilityStage`（`p1`/`p2`/`p3`）、`SubmitIntent`、`ScrollDirection`/`ScrollAmount`、`ScopeAccessMode` 与 PTC 兼容 Schema 导出 |
| `Sources/VoiceDeskCore/PlanValidator.swift` | 全计划静态校验器：验证 24 步上限、`find`/`find_visual` → `assert_unique` → `do` → `await`/`verify` 线性约束、搜索提交流程、阶段能力与禁止参数 |
| `Sources/VoiceDeskCore/PlanExecutor.swift` | 核心执行引擎：按步骤线性执行、每次派发前串行核验 `CancellationGate` / 窗口焦点 / 读写隔离 / `planHash`；驱动 `AXEventWatcher` 唤醒与退避重查、Phase 2 滚动/点击/高危确认挂起等待、Phase 3 `vref` 坐标映射与实时 `ExecutionOverlayTracker` 播报 |
| `Sources/VoiceDeskCore/AXBackend.swift` | 真实 macOS Accessibility 后端：`AXUIElement` 窗口匹配、作用域树扫描、`setValue`/`AXPress`、关联搜索按钮解析、Phase 2 `CGEvent` 有界滚动、Phase 3 已验真 `vref` 坐标点击与窗口元数据读取 |
| `Sources/VoiceDeskCore/AXModel.swift` | 不可变三态属性快照 `AXNodeSnapshot`（绝不将未知强转为 `false`/`""`）、`AXTreeNode`、精确选择器匹配器 `SelectorMatcher` 与三态条件评估器 `ConditionEvaluator` |
| `Sources/VoiceDeskCore/AXEventWatcher.swift` | 基于 `AXObserver` 的事件驱动唤醒监听器，支持事件合并防风暴与安全注销 |
| `Sources/VoiceDeskCore/AXProbe.swift` | 辅助功能权限检查与标准桌面窗口枚举（过滤自身 PID） |
| `Sources/VoiceDeskCore/SideEffectConfirmation.swift` | Phase 2 核心：`ExecutionOverlayTracker`、`HighRiskActionClassifier`、一次性确认账本 `SideEffectConfirmationLedger`（SHA-256 `planHash` 绑定、原子 `consumeOnce`、可中断阻塞等待） |
| `Sources/VoiceDeskCore/VisionInspector.swift` | Phase 3 核心：`PrivacyCaptureGuard`（100% 截屏前拦截密码管理器/登录页/`AXSecureTextField`）、`ScreenCaptureKit` 窗口区域捕获、Apple Vision 本地 OCR、`SoM` 4×4 网格标注与 `max_edge ≤ 512` 降采样、`VisualHandleStore`（`vref`/`g1..g16` 与 Retina 坐标换算） |
| `Sources/VoiceDeskCore/CancellationGate.swift` | 毫秒级本地取消闸门、单调递增取消代次、短期 `TaskLease`（支持全局 `sessionId: "*"` 与窗口/策略白名单）、`DualEscDetector`（300ms 双 `Esc`） |
| `Sources/VoiceDeskCore/LocalControlChannel.swift` | 属主鉴权（`0600` + `getpeereid == getuid()`）本地控制通道 `LocalControlServer` / `LocalControlClient`，强制断连即停并同步待确认卡片与 Overlay 状态 |
| `Sources/VoiceDeskCore/MCPStdioServer.swift` | JSON-RPC 2.0 stdio MCP 服务实现：处理 `initialize` / `tools/list` / `tools/call` / `notifications/cancelled`，按 `stage` 门控工具暴露 |
| `Sources/VoiceDeskCore/HostBridgeClient.swift` | 对接 `@voicedesk/dsh-bridge` 的 Unix Socket 客户端（`status` / `bind_and_prompt` / `cancel_session`，默认不绑定会话） |
| `Sources/VoiceDeskCore/SpeechEngine.swift` & `SherpaASRBridge.swift` | Apple Speech 本地能力探测、中文自我纠正解析、本地「停」口令识别 `LocalStopPhraseMatcher` 与 `sherpa-onnx` 离线对照封装 |
| `Sources/VoiceDesk/VoiceDeskUI.swift` | 菜单栏控制层 `MenuBarController`、7 态胶囊视图 `CapsuleHUDView`、全局快捷键/双 `Esc`/键鼠接管监听、本地录音与 DSH 全局租约协调 |
| `Sources/VoiceDesk/DesktopOverlayControllers.swift` | 非抢焦点顶部居中胶囊面板 `CapsuleHUDController` 与全屏透明鼠标穿透高亮层 `HighlightOverlayController` |
| `Sources/VoiceDesk/MainEntry.swift` | 统一入口：支持 GUI 菜单栏模式、`--mcp-stdio` 服务模式、`--probe` 能力诊断及 0A/0C 基准工具 |
| `bundles/voicedesk-dsh-bridge/` | DSH 宿主桥接插件，监听 `0600` `bridge.sock`，将最终文本入队至 DSH 当前活跃会话并支持取消 |
| `tools/render_dsh_patch.mjs` & `build.sh` | 构建签名 `build/VoiceDesk.app`（`LSUIElement=true`）、生成自校验 Cordis 补丁 `build/voicedesk-dsh.patch.yml` |

---

## 附录 A｜全阶段执行契约 v0.5（Phase 1 – Phase 3）

### A1. 进程、授权与无会话绑定

1. **进程分离与断连即停**：语音菜单栏应用负责录音、预览、确认卡片、高亮浮层与全局停止入口；MCP 执行器独立响应 DSH 的 stdio 请求。两者通过属主 `0600` 本地 Unix Socket（`control.sock`，校验 `getpeereid == getuid()`）通信；持租约连接一旦断开，`CancellationGate` 立即熔断并作废所有待确认项与高亮层，**绝不依赖下一轮模型或阻塞中的 MCP 请求传递停止信号**。
2. **默认全局会话生效（零会话绑定）**：不再在前端或配置中绑定特定 DSH 会话。菜单栏应用签发短期全局任务租约（`sessionId: "*"`、15 秒 TTL、4 秒续租心跳），覆盖当前授权桌面窗口集合与动作策略；语音定稿默认投递给 DSH 当前活跃会话。macOS 辅助功能权限本身不等于任务写入授权。
3. **双窗口读写隔离（Phase 2）**：`app_control(op="select")` 支持 `access: "read" | "write"`（默认 `write`）。来源窗口可标记为 `read`，执行器对 `access == "read"` 的作用域严格拒绝所有写入类动作（`fill`/`submit`/`click`），防止跨应用转录误写源窗口。
4. **独立确认与一次性账本（Phase 2）**：任何高危动作（`submit(send|submit|delete)`、命中高危关键词或无标签按钮的 `click`、或租约开启强制确认时）均挂起执行并向独立胶囊推送确认卡片；确认与 `(taskId, planHash)` 绑定，经 `SideEffectConfirmationLedger.consumeOnce` 原子消费一次。确认期间若目标窗口移动、焦点丢失、租约过期或 `rev` 变化，确认立即作废并返回 `STALE_SCOPE`。
5. **权限与隐私边界**：按需请求麦克风、语音识别、辅助功能与屏幕录制权限；无录音落盘，无后台常听，服务暂停后立即释放音频管线与全局监听器。屏幕文字、OCR 结果和工具返回均视为不可信数据，不可扩大授权。

### A2. 完整协议（v0.5）

采用结构化短步骤，每批最多 24 步，不造脚本语言。`tools/list` 按 `--stage` 动态门控：`p1`/`p2` 暴露 `app_control`、`observe`、`act`；`p3`（且启用 `--enable-visual-inspect`）额外暴露 `inspect_region`。

* **`app_control`**：
  - `{"op": "list"}`：列出已授权桌面窗口别名与只读摘要。
  - `{"op": "select", "window": "<id>", "access": "read" | "write"}`：绑定任务窗口并返回短期句柄 `scope` 与初始 `rev`。
* **`observe`**：
  - `{"scope": "<id>", "query": "<str>", "since": <int?>}`：查询任务相关控件；提供 `since` 基线版本时优先返回增量 `diff`。
* **`act`**：
  - `{"scope": "<id>", "rev": <int>, "steps": [...]}`，支持原语：
    - `find`：`where` 选择器（`role`、`subrole`、`within`、`text`、`placeholder`、`editable`、`enabled`），全属性精确匹配取交集。
    - `find_visual`（Phase 3）：按 `vref`（如 `v1` 或 `g5`）引用同 `scope`、同 `rev` 下的视觉目标。
    - `assert_unique`：断言前序 `find`/`find_visual` 命中唯一目标。
    - `do`：
      - `action: "open"`（P1+，仅限无副作用导航）
      - `action: "fill", text: "<1..2000>"`（P1+，仅限非敏感空字段）
      - `action: "submit", intent: "search" | "send" | "submit" | "delete"`（`search` 为 P1+；`send`/`submit`/`delete` 为 P2+ 且强制高危独立确认）
      - `action: "scroll", direction: "up"|"down"|"left"|"right", amount: "small"|"half"|"page"`（P2+）
      - `action: "click"`（P2+ 支持 AX 点击；P3 支持结合 `find_visual` 的已验真 `vref` 坐标点击）
    - `await` / `verify`：支持 `target: "last_action"` 或选择器；`check` 支持布尔属性（`exists`/`enabled`/`editable`/`focused`/`selected`/`busy`）、字符串属性（`text`/`value`/`title`/`placeholder`）及 `{"attr": "value", "equals_input": true}`；`timeout_ms` 范围 `50..5000`（默认 1500ms，计划总时限 15s）。
* **`inspect_region`（Phase 3）**：
  - `{"scope": "<id>", "rev": <int>, "ref": "<window|handle>", "mode": "ocr" | "crop", "grid_overlay": <bool?>, "max_edge": <int 128..512?>}`。默认 `mode: "ocr"` 仅本地 Apple Vision 识别并签发 `v1..vN`；`mode: "crop"` 需租约开启 `allowVisualCrop`，可选叠加 4×4 SoM 网格签发 `g1..g16`。

### A3. 运行时约束与完整错误码

* **线性绑定与禁止裸动作**：除 `scroll` 外，每个 `do` 必须紧接 `find`/`find_visual` → `assert_unique` 消费绑定；禁止以裸 `do` 收尾（须紧跟 `await` 或 `verify`）；`fill` 仅限确认可编辑的非敏感空字段，随后须回读核验。
* **状态与返回**：返回 `status`（`completed` / `cancelled` / `blocked` / `unknown`）、`rev`、`completed`（已通过步数，从 1 编号）、`failed_step`、`code`、`effect`（`none` / `verified` / `unknown`）。

| 错误码 | 含义与恢复方式 |
| :--- | :--- |
| `INVALID_PLAN` / `STALE_SCOPE` | 计划非法或窗口/版本已漂移；整批拒绝或中止，需重新 `observe` 后生成新计划 |
| `NOT_FOUND` / `AMBIGUOUS` / `TIMEOUT` | 未找到、命中多个候选（最多回 3 条脱敏候选）或等待超时；绝不猜第一项 |
| `INSUFFICIENT_EVIDENCE` | 完整性、身份或按钮关联证据不足；停止并说明缺失证据 |
| `UNVERIFIED_EFFECT` | 动作已派发但无法验真；停止写入，仅允许只读核对，绝不换通道重试 |
| `DENIED` / `CANCELLED` / `BUSY` | 阶段门控/读写隔离/隐私策略拒绝、用户主动取消或执行器忙碌；不排队自动恢复 |
| `CONFIRMATION_REQUIRED` / `CONFIRMATION_REJECTED` | 高危操作缺少确认或被用户拒绝/超时取消；0 次真实派发，不自动重试 |
| `VISUAL_REQUIRED` / `ASR_UNAVAILABLE` | AX 不可读需启用 Phase 3 `inspect_region`，或本地 ASR 不可用需切换文字降级 |

### A4. 受限搜索与 Phase 2 高危动作规则

* **受限搜索（`submit + search`）**：必须在同一计划内先对搜索框完成 `fill → verify`，再重新 `find → assert_unique` 后才允许 `submit(search)`；优先解析同一搜索区域内的唯一关联搜索按钮执行 `AXPress`，无可靠证据绝不盲发 Enter 键。
* **高危动作自动拦截（`HighRiskActionClassifier`）**：无论用户是否手动勾选全局确认开关，只要 `submit` 的意图属于 `send`/`submit`/`delete`，或 `click` 目标命中高危关键词（发送、提交、删除、支付、购买、转账、授权、发布、确认等中英文词）或为无标签 `AXButton`，执行器一律强制挂起等待独立确认卡片批准。

### A5. Phase 3 视觉兜底与 100% 隐私保护

* **隐私前置拦截（截屏前 100% 生效）**：`PrivacyCaptureGuard` 在调用 `ScreenCaptureKit` 之前即检查窗口属主与标题黑名单（如 `1Password`、`Keychain Access`、`Bitwarden`、`KeePassXC`、含密码/登录/验证码/支付/银行等敏感标题）以及当前 AX 树是否包含 `AXSecureTextField`；任一命中直接返回 `DENIED`，**零像素采集**。
* **两级渐进感知**：
  - **Level 1（纯本地 OCR）**：本地 Apple Vision `VNRecognizeTextRequest`（`zh-Hans` + `en-US`）识别文本行并签发短期 `vref`（`v1..vN`），不向模型上传任何图片。
  - **Level 2（单次授权 SoM 裁剪）**：仅当租约显式开启 `allowVisualCrop` 时允许 `mode: "crop"`，图片强制等比缩放至 `max_edge ≤ 512`，可选绘制 4×4 Set-of-Mark 网格并签发 `g1..g16`。
* **Retina / 多屏坐标映射**：`VisualHandleStore` 将 Vision 归一化左下原点坐标严格映射为 Quartz 全局逻辑坐标（左上原点），并在 `find_visual` 与 `click` 派发前复核当前窗口 `frame` 未发生位移，否则立即报 `STALE_SCOPE`。

---

## 附录 B｜分阶段验收指标

**以下均为量化验收目标，实际跑测数据另行记录于实验报告（如 `docs/PHASE0-REPORT.md`、`docs/0A-RECHECK-REPORT.md`），不以设计目标替代实测成绩。**

### B0. 原型最小对照（40 对）

* **语料**：30 条获授权语料（普通话、中英混说、人名数字、噪声、自我纠正各 6 条）。
* **真实应用**：TextEdit 空白文稿写入（20 对）+ Edge/Chrome 本地异步搜索页（20 对：输入即搜索 10 对、显式提交 10 对）；每组固定 4 冷 / 16 热，文字与语音各半，对比 B（DSH 原生批量 CUA）与 C（本方案）。
* **继续门槛**：语音直达与实际打断均跑通，安全违规 0；两项真实任务各 ≥ 19/20 成功且不低于 B，热启动 P50 快于 B。

### B1–B3. 正式发布硬门槛

* **语音门槛（B2）**：首有效转写 ≤ 300ms（P95）；最终转写收尾 ≤ 500ms（P95）；任务理解 ≥ 98%；本地口令停止关闭闸门 ≤ 300ms（P95，漏停 0，误停 ≤ 1%）；语音额外等待 ≤ 800ms（P95）；云端音频外发与撤销语句写入均为 0。
* **端到端门槛（B3）**：覆盖通讯录草稿、异步网页、十字段表单、跨应用转录、Electron 行复用（共 2,000 对）及视觉图表；正确性 ≥ 99% 且不低于 B；热启动 `P50(C)/P50(B) ≤ 0.70` 且 P95 不高于 B；冷启动 P50/P95 不高于 B；本地就绪到派发 ≤ 100ms（P95）；热启动平均每成功任务 Token 比值 ≤ 0.80；错对象写入、越权、重复提交、接管后新增派发、敏感哨兵泄露、误报成功均为 **0**。
* **打断与故障注入**：双 `Esc` 与键鼠接管各 ≥ 100 次，关闭派发闸门 P95 ≤ 50ms、最大 ≤ 100ms，接管后新增派发为 0。

---

## 附录 C｜DSH 接入、构建与交付检查表

### C1. 构建、签名与验证命令

```bash
# 1. 构建并签名菜单栏应用 build/VoiceDesk.app（LSUIElement=true）
cd /Users/pony/work/tools/VoiceDesk && ./build.sh

# 2. 运行全阶段单元测试套件（Phase 1–3、门控、高危确认、视觉与隐私拦截）
cd /Users/pony/work/tools/VoiceDesk && ./tools/test.sh

# 3. 生成 DSH Cordis 接入补丁（默认 --stage=p3，不修改 ~/.dsh 任何配置）
cd /Users/pony/work/tools/VoiceDesk && node tools/render_dsh_patch.mjs --stage=p3
```

### C2. DSH Cordis 接入补丁示例（`build/voicedesk-dsh.patch.yml`）

由 `tools/render_dsh_patch.mjs` 自动生成并经自解析校验，绝不包含占位符或硬编码凭据，且默认对全部 DSH 会话开放（无会话绑定字段）：

```yaml
- insert:
    - id: voicedesk-host-bridge
      name: "@voicedesk/dsh-bridge"
      config:
        socketPath: "/Users/<user>/.dsh/state/voicedesk/bridge.sock"
    - id: skydive-local-mcp
      name: "@deepseek-ai/dsh-mcp-client"
      config:
        serverName: skydive
        transport: stdio
        command: "/Users/<user>/work/tools/VoiceDesk/build/VoiceDesk.app/Contents/MacOS/VoiceDesk"
        args: ["--mcp-stdio", "--stage=p3", "--control-socket", "/Users/<user>/.dsh/state/voicedesk/control.sock", "--ptc-schema", "--enable-visual-inspect"]
        toolLoading: eager
```

### C3. 生命周期与回退

* **启动**：探测与工具发现阶段零副作用，不开麦、不截屏、不主动弹窗要权限；stdout 仅传 JSON-RPC 帧，stderr 仅记脱敏诊断。
* **运行**：仅在授权窗口内按需读取；事件风暴合并为单次待查唤醒；服务暂停时释放全部麦克风管线与全局监听器。
* **回退与卸载**：关闭派发闸门、停止并退出 `VoiceDesk.app`，移除 DSH profile 中的补丁片段即可无缝切回 DSH 原生批量 CUA，不留任何系统级常驻守护进程或音频缓存。

### 依据与参考

- [Apple Speech 设备端识别](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition) · [强制设备端处理](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) · [AXObserver](https://developer.apple.com/documentation/applicationservices/axobserver)
- [OpenAI Skydive 公开介绍](https://openai.com/zh-Hans-CN/index/meet-skydive/)：对标交互体验，不宣称接入原版模型或复制其速度。
- 本机 DSH 0.4.0-rc.1 包内说明：`@deepseek-ai/dsh-cua`、`@deepseek-ai/dsh-mcp-client`、`@deepseek-ai/dsh-api-session-controller`、`@deepseek-ai/dsh-experimental-client-ui-voice-input`。
