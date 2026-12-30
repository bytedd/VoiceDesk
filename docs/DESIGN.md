# VoiceDesk 交互与实时对话架构设计

## Design plan

- **Archetype**: 菜单栏常驻助手（menu bar extra）+ 顶部居中非抢焦点 Skydive 实时对话胶囊（non-activating panel）+ 全屏鼠标穿透标注层。
- **Information architecture**: 单个菜单栏设置面板（总开关、实时语音启停、权限磁贴、快捷键、执行模型、语音回话开关、离线引擎与连接状态）；顶部单个常驻胶囊承载实时聆听、字幕回显、静音、打字与结束。
- **Command map**: 全局快捷键（默认 `⌥ + Space`）开启或结束实时语音；胶囊内 `静音 / 恢复` 切换麦克风收音、`打字`（`⌘D`）展开内联文字输入、`停止` 中断当前动作/生成但保持监听、`结束` 退出实时会话；单次 `Esc` 收起打字框或停止当前动作/播报而不断麦。
- **Empty states**: 权限就绪且开启实时模式时启动即自动进入「聆听中 · 直接说话」；DSH 尚未启动时胶囊保持就绪并提示「等待连接 DSH…」，连通后自动恢复；未连接模型列表时显示「未连接」并禁用。
- **Feeling**: 平静、即时、自然对话。像跟坐在旁边的搭档说话：不用点发送、抢过鼠标不掉线、它边指屏幕边开口回答。

## Skydive 实时双向对话与屏幕指路架构

- **开启即默认监听**：当 `continuousVoiceEnabled` 开启且本机麦克风与离线语音权限已授权时，`startService()` 自动进入实时连续监听；DSH 未就绪时保持本地胶囊待命并在后台自动重连。
- **动态会话跟随**：`@voicedesk/dsh-bridge` 同时监听 `session/event`、`agent/assistant-stream` 与 `sessionController.list()` 的 `updatedAt`，语音投递与回复订阅自动跟随 DSH 最新活跃会话，不在客户端锁死旧 `sessionId`。
- **接管与说「停」不断麦**：键鼠物理接管、说「停」、按 `Esc` 或点胶囊「停止」均走 `interruptCurrentWorkKeepingSession`——毫秒级熔断 `CancellationGate`、停止 TTS 朗读并取消 DSH 当前回合，但保持实时麦克风继续聆听下一句纠正；仅点「结束」或关闭总开关才退出会话。
- **极简胶囊控件**：去掉手工「说完」按钮，改为 **静音（释放麦克风硬件但保留会话与回复流）/ 打字（内联输入框，`⌘D`）/ 语音回话开关 / 结束**；执行或播报中额外显示红色「停止」。
- **双向对话闭环（统一 VPIO AEC 全双工 + 三级路由 + 语音/视觉分流）**：
  - **单一全双工音频图（`FullDuplexAudioEngine`）**：麦克风采集与全部播报（流式 Qwen3-TTS PCM、WAV 兜底、`AVSpeechSynthesizer.write` 系统兜底及提示音 Earcon）共用同一个启用 `setVoiceProcessingEnabled(true)` 的 `AVAudioEngine`，从 9 声道 VPIO 聚合总线抽取干净单声道 `ch0` 送入离线 ASR，实现真正的 48 kHz 硬件参考信号回声消除与 `< 80 ms` 声学全双工打断（`AcousticBargeInVAD` + `VoiceSessionStateMachine` 严格 `turnId` 代际隔离）。
  - **Local-First System-1 原语层与三级漏斗（能本地先本地，失败毫秒级升级 DSH）**：
    - Tier-0（`VoiceActionRouter` + `LocalOSSkillExecutor`）：10–40 ms 内本地直达 8 类高频 macOS 操控——应用/网站/目录直开、当前屏幕 AX 所见即所点（带高危词护栏）、本地 AX 屏幕指路、媒体播放与「打开音乐 App 并播放」组合原语、窗口分屏管理（左/右半屏/最大化/居中/最小化）、浏览器导航与滚屏、网页直达搜索、系统硬件音量/亮度/截图/锁屏；未命中、多候选歧义或命中高危按钮时毫秒级无缝升级 DSH，绝不瞎点或报错卡死。
    - Tier-1（本地 MLX `Qwen3.5-4B` 快脑）：短问答与屏幕直答（默认 ≤ 72 字），并可调用全部 8 类本地 System-1 原语处理口语变体；服务端支持 `/v1/audio/speech/cancel` 与新回合自动抢占释放 GPU。
    - Tier-2（后台 DSH 执行面）：仅承接真正需要多步推理、读代码/报错、复杂 UI 视觉兜底或高危写入的重任务；流式文本仅更新屏幕视觉预览，回合结束后由 `VoiceResponseDistiller` 提炼 ≤ 65 字一句话结论播报；遇 429 限流自动故障转移至备用服务商快速模型并静默重放一次。
- **主动屏幕标注（`mcp__skydive__annotate`）**：新增全阶段只读指路工具 `annotate`（`op: "show" | "clear"`），支持按 `ref`、`vref` 或 `where` 选择器定位目标控件，经 `LocalControlChannel` 实时推送到全屏穿透画布绘制箭头、脉冲环或高亮框及悬浮说明标签，到期或接管时自动清除。
- **零二次权限重授**：`build.sh` 原地更新 `build/VoiceDesk.app` 并强制校验稳定代码签名证书（拒绝无钥匙串环境静默退回 ad-hoc 签名），保持 `CFBundleIdentifier` 与指定要求证书根不变，所有已有麦克风、离线语音与辅助功能授权跨重编译直接复用。
