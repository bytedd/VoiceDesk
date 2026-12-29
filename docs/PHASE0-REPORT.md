# Skydive Lite V2.1 · Phase 0（0A 语音 + 0B DSH 接入）实测证据与决策报告

- **执行时间**：2026-12-28
- **实测本机环境**（修正方案草稿中的旧环境假设）：
  - 硬件：**Apple M5**（`arm64`）
  - 系统：**macOS 26.4.1（Build 25E253）**
  - 工具链：**Apple Swift 6.3.1**（CommandLineTools SDK `MacOSX26.4.sdk`，无独立 `Xcode.app`）
   - 代码签名：`build.sh` 优先使用 `VOICEDESK_SIGNING_IDENTITY`、`Apple Development` 或其他本机有效 codesigning 身份（如 `WeSnap Dev`）的稳定证书签名，使指定要求绑定证书而非 cdhash，重建后 TCC 权限可保留；仅在无任何有效证书时退回 ad-hoc（届时每次变更二进制哈希后 macOS TCC 授权需重认）。
  - 目标宿主：`/Applications/DeepSeek Harness.app`（`com.deepseek.dsh`，**0.4.0-rc.1**，内置 Node `24.22.3`）

---

## 1｜0A 本地语音与并发 AX 实验结论

原始证据文件：
- [0a_speech_ax_off.json](file:///Users/pony/work/tools/VoiceDesk/evidence/0a_speech_ax_off.json)（LaunchServices 独立启动 `VoiceDesk.app`，空载 30 条）
- [0a_speech_ax_on.json](file:///Users/pony/work/tools/VoiceDesk/evidence/0a_speech_ax_on.json)（LaunchServices 独立启动 `VoiceDesk.app`，并发 25 ms AX 轮询 30 条）
- [0a_offline_degradation.json](file:///Users/pony/work/tools/VoiceDesk/evidence/0a_offline_degradation.json)（离线/无权限降级记录 30 条）

### 1.1 关键实测发现

1. **「能力返回支持离线 ≠ 实际识别可用」得到本机实锤**（直接命中附录 C3 警示）：
   - 通过 LaunchServices 启动带 `NSMicrophoneUsageDescription` 与 `NSSpeechRecognitionUsageDescription` 的签名包 `VoiceDesk.app` 并获授语音识别 TCC 权限后，Apple `SFSpeechRecognizer(locale: "zh-CN")` 返回：
     - `authorizationStatus = "authorized"`
     - `isAvailable = true`
     - `supportsOnDeviceRecognition = true`
   - 但在对 30 条本地 16 kHz PCM 测试语料（普通话、中英混说、人名数字、14 dB SNR 噪声、自我纠正各 6 条）强制 `requiresOnDeviceRecognition = true` 执行转写时，系统语音守护进程在空载与并发 AX 下均于 **1.0～28.6 ms** 内拒绝请求，返回：
     - `Siri and Dictation are disabled`
   - **原因**：Apple `SFSpeechRecognizer` 即使强制设备端离线模式，仍依赖 macOS「系统设置 → 键盘 → 听写（Dictation）」处于开启并就绪状态；系统听写总开关关闭时，`supportsOnDeviceRecognition` 仍报 `true`，但任何识别任务都会立即失败。
2. **离线降级红线通过**：
   - 在权限未定、沙盒阻断离线资产（`No Assistant asset for language zh-CN`）以及系统听写关闭三种故障态下，`SpeechEngine` 均在本地立即返回 `ASR_UNAVAILABLE` 并退回文字模式，**云端音频外发为 0**。
3. **本地停止词与自我纠正规则单测通过**：
   - 本地停止词分类器对 `停 / 停止 / 停下 / 马上停` 全部命中，对 `停车场 / 不要停顿 / 停车 / 停电 / 停牌 / 停靠` 等含「停」非命令语句误停为 **0**。
   - 自我纠正解析（如「搜索张三，不对，搜索张珊」）确定性丢弃前序已撤销草稿，仅保留纠正后文本。
4. **并发 AX 基线开销**：
   - 宿主已授辅助功能（`axTrusted = true`）条件下，后台 25 ms 周期跨窗口只读采样 192 次 AX 属性读取的查询耗时 **P50 = 4.70 ms**（首次冷查询跨应用峰值 `109.95 ms`）。
5. **0A 下一步决策（按正文第 3 节表 `0A 语音` 规则）**：
   - **选项 1（优先，不并行维护两套）**：在「系统设置 → 键盘 → 听写」开启本机中文离线听写后，直接复跑 `open -W -n build/VoiceDesk.app --args --bench-0a ...` 取得 Apple Speech 30 条真实识别延迟与准确率；
   - **选项 2（若不希望开启系统级听写/Siri）**：本机 DSH `0.4.0-rc.1` 已内置 `sherpa-onnx-darwin-arm64` 原生运行时（位于 `app.asar.unpacked/dsh/node_modules/sherpa-onnx-darwin-arm64`），按方案「Apple 未达标再用同一数据对照 sherpa-onnx，不并行维护两套」切换单一本地引擎。

---

## 2｜0B DSH 0.4.0-rc.1 接入、Schema 保真与取消矩阵结论

原始证据文件：[0b_integration_matrix.json](file:///Users/pony/work/tools/VoiceDesk/evidence/0b_integration_matrix.json)（由 DSH 内置运行时直接加载 `@deepseek-ai/dsh-mcp-client`、`@deepseek-ai/dsh-tools`、`@deepseek-ai/dsh-tool-registry-native`、`@deepseek-ai/dsh-tool-registry-ptc` 与 `VoiceDesk --mcp-stdio` 实测生成）。

### 2.1 三条路径核查结论（对照附录 C1）

| 路径 | 0B 实测事实 | 阶段决策 |
|---|---|---|
| **用户 → DSH** | 1. `DeepSeek Harness.app` 默认不开放外部 HTTP 端口（Renderer 走私有内存 Cookie `dsh-desktop-session` + Electron IPC）。<br>2. `dsh://` URL Scheme 仅处理 `dsh://open`（唤醒主窗口），不支持传文本或 `sessionId`。<br>3. 内置实验语音包默认 `autoOrder: [deepseek-asr, sensevoice-local]`（登录账号时优先走云端 ASR）且仅写入输入框草稿。<br>4. 挂载本地宿主桥接插件 [bundles/voicedesk-dsh-bridge](file:///Users/pony/work/tools/VoiceDesk/bundles/voicedesk-dsh-bridge/index.js) 后，经 `0600` Unix Socket 调用 `ctx.sessionController.prompt()` 实测通过：双会话隔离、同 `requestId` 重投去重（2 次发送仅入账 1 条）、忙碌会话入 `inbox.nextTurn` 队列且 `executed=false`（证实「入队不等于执行」）。 | **未安装宿主桥接插件时**：必须保持预览并由用户手动提交，UI 明确标记「未实现/未连接语音直达」，严禁模拟回车或写剪贴板。<br>**安装 `@voicedesk/dsh-bridge` 后**：具备受支持的会话级直达与去重能力。 |
| **DSH → MCP** | 1. `McpClientHost.probe()` 与 `mount()` 确认为**两个独立 stdio 子进程**（实测 PID `37921` 探测并确认关闭 `closeConfirmed=true`，随后 PID `37923` 建立长连接；首次验签冷启动 `462.78 ms`，热启动探测 `17.94 ms`、运行态建连 `20.56 ms`）。<br>2. `inspect_region` 未注册，仅暴露 `app_control / observe / act`，启动期 0 开麦、0 截屏、0 权限弹窗。<br>3. `dsh-mcp-client` 全局共享单一 stdio 进程，且 `client.callTool` **不携带 `sessionId`**；通过 `@voicedesk/dsh-bridge` 注册 `tools/pre-execute` 读取 `exec.agent.session.id`，实测跨会话调用在进入 stdio 前即被 `DENIED` 拦截。<br>4. `dsh-tools/src/batch.ts` 在派发前执行完整 `JSON.parse(block.arguments)`，不向 MCP 流式传输半截参数（不阻塞完整计划模式）。<br>5. `toolLoading: on-demand` 本地加载仅 `0.71 ms` 且严格按 Agent 作用域隔离，但冷会话首动作需 **+1 轮模型往返**（`mcp__skydive__load_tools`）。 | 未挂载 `@voicedesk/dsh-bridge` 证明会话绑定前，Swift 执行器对真实窗口强制保持**只读/拒绝写入（`DENIED`）**；在 0E 对比首动作耗时时需实测 `on-demand` 额外 1 轮往返是否拖慢首动作，若拖慢则按正文第 2 节切为 `eager` 预加载核心三工具。 |
| **用户 → 本地停止** | 1. 双 Esc 本地急停 100 次实测闸门关闭最大耗时 **`0.0078 ms`**（远低于 B3 的 `50 ms` 门槛）。<br>2. 等待模型期间取消后迟到的旧计划：闸门关闭 **`0.005 ms`**，旧计划到达第 1 步前即以 `status=cancelled, completed=0, effect=none` 拒绝。<br>3. 工具阻塞在 `await` 期间由独立本地 Unix 控制通道（`0600` + `getpeereid == getuid()`）直接打断：闸门关闭 **`0.00225 ms`**，阻塞中的 MCP 请求在 **`0.64 ms`** 内唤醒返回 `status=cancelled, completed=4, failed_step=5, effect=verified`。<br>4. DSH 侧点击停止（`AbortSignal` → stdio `notifications/cancelled`）：Swift 服务在 **`0.66 ms`** 内中止在途请求。<br>5. **断连即停**：控制连接异常断开后 **`0.00117 ms`** 内自动关闭派发闸门（`control_channel_disconnected`），后续写入全部阻断。 | 本地旁路取消通道、代次递增与断连即停机制已通过验证，可作为 0C/0D 真实应用实验的安全底座。 |

### 2.2 0B 关键协议兼容发现：PTC 模式下的 JSON Schema 降级问题与修复

在 DSH `0.4.0-rc.1` 实测附录 A2 的 v0.4 `inputSchema` 时发现一处必须在进入 0D/0E 前明确的协议兼容边界：

1. **原生函数调用预设（`@deepseek-ai/dsh-tool-registry-native`）**：
   - `dsh-mcp-client` 原样透传附录 A2 的完整 JSON Schema（含 `$defs`、`$ref`、`pattern`、`minLength` 等）。
2. **PTC 预设（`@deepseek-ai/dsh-tool-registry-ptc`，DSH Computer Use 默认推荐预设）**：
   - PTC 注册表调用 `assertSupportedJsonSchema()` 将工具参数渲染为系统提示词中的 TypeScript SDK 签名（`jsonSchemaToTs`）。
   - 该校验器仅接受 `{ type, oneOf, properties, required, additionalProperties, items, enum, const, description, title, default, examples }` 子集，且禁止同一节点同时声明 `type` 与 `oneOf`，也禁止无 `type` 的 `const`。
   - 附录 A2 原文 Schema 在 PTC 模式下分别触发 1 / 5 / 28 处子集违规，导致 **`app_control`、`observe`、`act` 三个工具在 PTC 模式下全部静默降级为 `(args: unknown)`**；同时 MCP 官方客户端校验要求根 `inputSchema` 必须包含 `type: "object"`（根级裸 `oneOf` 会被 MCP `tools/list` 拒绝）。
3. **已验证的兼容方案**：
   - `VoiceDesk --mcp-stdio` 默认提供附录 A2 原文 Schema，同时内置 `--ptc-schema` 投影（[ProtocolSchema.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/ProtocolSchema.swift)）：满足 MCP 根 `type: "object"` 且在 DSH PTC 模式下 **0 违规、0 `unknown` 降级**，而所有长度、正则（`^AX...`）、步数（`1..24`）、`timeout_ms`（`50..5000`）与 A3/A4 状态机约束均由 Swift 侧 [PlanValidator.swift](file:///Users/pony/work/tools/VoiceDesk/Sources/VoiceDeskCore/PlanValidator.swift) 在派发前严格强制执行。

---

## 3｜不能据此声称的事项（证据边界声明）

- 本报告仅完成 **0A（离线能力/降级与并发 AX 基线）** 与 **0B（DSH 接入、Schema 保真、双会话隔离与取消矩阵）**。
- 因本机系统「听写」处于关闭状态，尚未取得 Apple Speech 开启听写后的真实识别准确率与端到端语音延迟，**不能声称语音识别质量或直达体验已达标**。
- 尚未在真实 TextEdit 与 Chrome/Edge 隔离窗口执行 0C/0D/0E 的 40 对对照实验，**不能声称相对 DSH 原生批量 CUA 的速度优势或 Token 节省比例**。
