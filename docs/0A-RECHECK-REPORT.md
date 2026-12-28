# Phase 0A 开启系统听写后 Apple Speech 离线复测报告（30 条合成语料）

- **复测时间**：2026-12-29 00:09–00:12（用户手动开启 macOS「键盘 → 听写」后）
- **环境**：Apple M5，macOS 26.4.1，`build/VoiceDesk.app`（ad-hoc 签名），强制 `requiresOnDeviceRecognition = true`
- **新证据文件**（保留原 0A 证据不动）：
  - [0a_recheck_ax_off.json](../evidence/0a_recheck_ax_off.json)（空载 30 条）
  - [0a_recheck_ax_on.json](../evidence/0a_recheck_ax_on.json)（并发 25 ms AX 负载 30 条）

---

## 1. 核心结论

1. **开启「键盘 → 听写」后，Apple Speech 设备端离线识别链路已打通**：两轮均为 **30/30 识别成功（`okCases=30`），`blockedCases=0`**，不再出现 `Siri and Dictation are disabled`。
2. **隐私与云端红线通过**：全程 `requiresOnDeviceRecognition = true`，云端回退/外发为 **0**，权限状态 `authorizationStatus = authorized`。
3. **自我纠错丢弃旧草稿生效**：6 条自我纠正语料中，纠错后文本保留被撤销内容（`expectedForbiddenKeywords`）为 **0/6**。
4. **识别耗时很快，但注意口径**：`SFSpeechURLRecognitionRequest`（本地文件批量读取，非实时语速喂入）从任务提交到最终文本 **P50 = 78.5 ms（空载）/ 82.5 ms（并发 AX）**，P95 = 203.7 / 151.6 ms，RTF（识别耗时/音频时长）P50 ≈ **0.02**（约 50 倍实时速度）。
   - **不能把这个数字当成 B2 的实时语音延迟**：批量读文件比真人说话快得多，「最终时刻 − 音频最后语音帧」会出现负数。B2 的「首字 − 发声开始」「最终 − 最后语音帧」必须在实时音频流（麦克风或按 1x 语速喂帧）下测量。
5. **并发 AX 负载本轮偏轻**：由于重新 ad-hoc 签名改变了 cdhash，Bundle 的辅助功能（AX）授权未沿用，`axWorkload.axTrusted = false`（仅执行了 CGWindow 列表查询 + 自身属性读取，P50 查询 3.27 ms，不是完整的跨应用 AX 树轮询）。重授辅助功能权限后需重测 AX 并发压力项。

---

## 2. 关键词命中拆解：打分规则误伤 vs 真实识别错误

脚本原始 `intentMatched` 为 **17/30**（56.7%）。逐条对照真实转写后拆开看：

### 2.1 打分规则/数字格式误伤（语义其实对了，6–7 条）
- **`names_numbers` 组 0/6 是数字格式化误伤**：Apple Speech 把中文数字规范成了阿拉伯数字/时间/货币格式（自动 ITN），例如「七三四」→ `734`、`八零二五` → `8025`、`四点十五` → `4:15`、`十二月二十八` → `12月28`、`三千六百五十` → `¥3650`；脚本关键词却要求匹配汉字 `七三四`。放宽为数字等价后这 6 条数字本身全部识别正确。
- **`0A-M01`**：「在这个空白文稿里写**三点**开会」被识别为 `在这个空白文稿里写3:00开会不要保存`（语义正确，但字面「三点」变成了钟点 `3:00`——若直接填入 TextEdit 会与目标字面「三点开会」不符）。
- **`0A-C02`**：`写2:00开会不对写3:00开会` → 纠错后 `写3:00开会`，语义正确（同样只是 `3:00` 格式问题）。

**若把纯数字/钟点格式等价算入，意图命中从 17/30 提升到 24/30（80%）。**

### 2.2 真实识别错字与风险点（剩余未达标的主要原因）

| 类别 | 原文（合成 TTS） | Apple 离线识别实际结果 | 问题性质 |
|---|---|---|---|
| `0A-M01` | 三点开会，不要保存 | 写`3:00`开会不要保存 | ITN 字面改写（字面「三点」→「3:00」） |
| `0A-E01` | TextEdit 空白窗口… | `tax et`空白窗口… | 英文词误识（短英文在中文语境下识别差） |
| `0A-E02` | 查询 Token 用量统计 | 查询 `talk` 用量统计 | 英文词误识（关键词 `Token` 未中） |
| `0A-E03` | 检查 MCP…和 Schema 版本 | 检查 `NCP`…和 `steam` 版本 | 英文缩写误识（关键词全未中） |
| `0A-E06` | VS Code…README 标题 | `vs Colt`…`read` 标题 | 英文缩写误识 |
| `0A-N06` | 三千六百五十元整**不提交** | `¥3650`整**部提交** | **否定词「不」丢失！**（高风险，若进模型可能产生反向语义） |
| `0A-Z03`（噪声） | 只读取当前授权窗口… | `基督取`当前授权窗口… | 噪声下同音误识（但主关键词 `窗口/状态` 碰巧命中） |
| `0A-Z05`（噪声） | **检查**页面里共有几条**同名**候选记录 | `今天插`页面里共有几条`从零`候选记录 | 噪声下同音误识（关键词 `候选/记录` 碰巧命中，所以 `intentMatched=true` 有虚高） |
| `0A-Z06`（噪声） | 填写**备注**第一阶段本地语音**闭环验证** | 填写`废除`第一阶段本地语音`币环念者` | 噪声误识（`备注`→`废除` 语义改变，但 `第一阶段/语音` 命中导致 `intentMatched=true`） |
| `0A-C01`（纠错） | 搜索张三，不对，搜索**张珊** | 搜索张三不对搜索`江山` | 人名同音误识（纠错逻辑本身把「张三不对」正确删掉了，错在后半句 ASR 把「张珊」听成「江山」） |
| `0A-C04`（纠错） | 填项目**甲组**，说错了，填项目**乙组** | 填项目`家族`说错了填项目`一组` | 同音误识（纠错已删除「甲组」前段，但「乙组」被听成「一组」） |

> **重要观察**：`expectedIntentKeywords` 只抽了 1 个关键词做 `contains` 匹配，因此 `Z03 / Z05 / Z06` 虽然句内关键字碰巧命中（`intent=true`），但句中关键动词（只读取→基督取、备注→废除）已经错了。**这说明「单关键词命中」不能代表 B2 的「任务理解一致 ≥98%」。**

---

## 3. 复现方式（避开本机 `open --args` 丢参数问题）

实测发现本机沙箱下 `open ... --args ...` 与 `open --env ...` 传给 App 的 argv/env 均被剥离（探针实测 `argc=0`）。为保持 LaunchServices 独立 TCC 身份，`MainEntry` 支持读取一次性请求文件 `build/bench0a_request.json`（读取后立即删除自身，不影响后续正常 GUI 启动）：

```bash
python3 tools/prepare_0a_corpus.py
python3 - <<'PY'
import json
json.dump({
  "manifestPath": "/tmp/voicedesk-0a-corpus/manifest_30.json",
  "concurrentAX": False,          # 第二轮改 True 测并发 AX
  "requestAuth": True,            # 新签名包第一次跑为 True；同二进制复跑改 False
  "outputPath": "/tmp/voicedesk-0a-off.json"
}, open("build/bench0a_request.json", "w"))
PY
open -W -n build/VoiceDesk.app
```

注意：**ad-hoc 签名每次重新编译会改变二进制哈希，TCC 语音识别授权会重置为 `notDetermined` 并需重授**。若需连续多轮复测，不要中途重新 `build.sh`，或配置固定开发者证书签名。
