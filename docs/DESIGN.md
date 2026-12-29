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
- **双向对话闭环（流式字幕 + 本地 TTS + 防回声打断）**：
  - Bridge 订阅 `agent/assistant-stream` 的 `text-delta` 与 `session/event` 的 `assistant/message`，通过 `subscribe_events` 实时推送增量与完成帧，并在 `get_session_state` 提供快照兜底。
  - `AssistantSpeechSegmenter` 过滤代码块、Markdown 符号与长路径，按中英文自然句读流式切分短句送入本地 `AVSpeechSynthesizer` 低延迟播报，同时在胶囊滚动显示最新回复字幕。
  - `ContinuousVoiceController` 优先启用 `AVAudioInputNode` 系统级回声消除（Voice Processing AEC，不支持的外设自动回退），并配合 `AssistantEchoFilter` 比对近期播报文本，杜绝扬声器外放自激；一旦识别到真实人声插话立即静音 TTS 并打断当前生成。
- **主动屏幕标注（`mcp__skydive__annotate`）**：新增全阶段只读指路工具 `annotate`（`op: "show" | "clear"`），支持按 `ref`、`vref` 或 `where` 选择器定位目标控件，经 `LocalControlChannel` 实时推送到全屏穿透画布绘制箭头、脉冲环或高亮框及悬浮说明标签，到期或接管时自动清除。
- **零二次权限重授**：`build.sh` 原地更新 `build/VoiceDesk.app` 并强制校验稳定代码签名证书（拒绝无钥匙串环境静默退回 ad-hoc 签名），保持 `CFBundleIdentifier` 与指定要求证书根不变，所有已有麦克风、离线语音与辅助功能授权跨重编译直接复用。
