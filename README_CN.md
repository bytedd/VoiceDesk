<div align="center">

# VoiceDesk · Skydive Lite

### 面向 DeepSeek Harness (DSH) 的语音优先 macOS 桌面智能体与 MCP 运行时

**开口即达 · 步步可验 · 隐私不出本机**

[![GitHub Stars](https://img.shields.io/github/stars/bytedd/VoiceDesk?style=for-the-badge&logo=github&color=f5c518)](https://github.com/bytedd/VoiceDesk/stargazers)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg?style=for-the-badge)](https://opensource.org/licenses/MIT)
[![macOS](https://img.shields.io/badge/macOS-15%2B-black?style=for-the-badge&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-orange?style=for-the-badge&logo=swift&logoColor=white)](https://www.swift.org/)
[![MCP](https://img.shields.io/badge/MCP-Native_Server-7B61FF?style=for-the-badge)](https://modelcontextprotocol.io/)

`macOS 15+` · `Swift 6.2` · `DeepSeek Harness (DSH)` · `Skydive Lite V2.2` · `100% 本地离线 ASR` · `MCP`

[English](./README.md) | **简体中文**

<br />

<img src="./assets/hero-banner.jpg" alt="VoiceDesk Skydive Lite for DeepSeek Harness (DSH)" width="100%" />

</div>

> 🎙️ **动口不动手，安全不设限。** 按住 `⌥ Space` 说出指令，100% 本地离线语音识别 + 原生辅助功能精准操控——**不盲点像素、不劫持剪贴板、不上传云端语音**，更有 **< 1ms 双击 `Esc` 带外熔断** 随时接管。

**VoiceDesk**（项目代号 **Skydive Lite**）是一款面向 **DeepSeek Harness (DSH)** 打造的开源 macOS 语音桌面智能体与原生 **MCP（Model Context Protocol）** 执行引擎。

在任意应用内按住全局快捷键（默认 `⌥ Space`）说出指令，100% 本地离线语音识别直接投递给 **DeepSeek Harness (DSH)** 当前会话，由 **Skydive** 引擎通过 macOS 原生辅助功能树（`AXUIElement`）和本地视觉兜底完成可验真的桌面操作——全程不碰剪贴板、不盲目模拟回车、不上传云端语音。

## 为什么选择 VoiceDesk × DeepSeek Harness (Skydive)？

传统的桌面自动化脚本往往依赖全屏截图盲点、模拟按键或劫持剪贴板，既脆弱又难以中断。**VoiceDesk (Skydive Lite)** 从工程底层重构了桌面 Agent 的安全边界：

| 维度 | 传统截图点击方案 | VoiceDesk (Skydive Lite × DSH) |
| :--- | :--- | :--- |
| **语音识别** | 依赖云端 ASR（延迟高、隐私风险） | **100% 本机离线**（`Apple Speech` / `sherpa-onnx`，绝不偷偷切云端） |
| **会话路由** | 手动绑定 Session ID 或复制粘贴 | **零会话绑定** — 自动投递至 **DeepSeek Harness (DSH)** 当前活跃会话 |
| **界面操作** | 盲目像素点击、模拟回车、改写剪贴板 | **原生 `AXUIElement`** + `AXObserver` 事件唤醒；绝不模拟回车或写剪贴板 |
| **中断与安全** | 脚本跑飞无法瞬间停住 | **< 1ms 双击 `Esc`** 带外熔断、人类键鼠接管即停、语音「停」即停 |
| **高危操作防护** | 静默发送或覆盖已有草稿 | **独立确认卡片** + 目标高亮框 + 窗口移动自动 `STALE_SCOPE` 失效 |
| **视觉兜底** | 整屏上传云端大模型 | **本地 Vision OCR (`vref`)** + 有界 **SoM 网格**，敏感区 Fail-Closed 拦截 |

## 产品界面预览

### 控制中心风格菜单栏面板

纯 `.accessory` 菜单栏常驻助手（无 Dock 图标、无常驻主窗口），提供一键服务开关、三列实时权限磁贴、2×2 快捷键键帽切换与自定义快捷键录制、离线引擎分段选择以及 **MCP / DSH** 实时连通状态灯。

<div align="center">
  <img src="./assets/menubar-popover.jpg" alt="VoiceDesk 菜单栏控制中心面板" width="78%" />
</div>

### 系统架构

<div align="center">
  <img src="./assets/architecture-diagram.jpg" alt="VoiceDesk Skydive Lite × DeepSeek Harness 架构图" width="100%" />
</div>

## 核心特性

### 1. 纯本地离线语音 + 顶部居中胶囊 HUD
- **双离线引擎**：内置 macOS 原生离线 **Apple Speech (`zh-CN`)** 与 **sherpa-onnx** 本地引擎；权限或离线模型未就绪时自动降级为手动文字输入框，绝不回退云端 ASR。
- **7 态非抢焦胶囊 HUD**：安全悬浮于菜单栏 / 刘海下方，不抢当前应用焦点（`listening` → `thinking` → `executing` → `awaitingConfirmation` → `completed` / `interrupted` / `fallbackInput`）。
- **实时连续语音（默认偏好）**：点一次「开始实时语音」或点按快捷键即可一直说，停顿自动断句发送；对方处理时直接插话立即打断当前生成并接入新指令；「停 / 别动」、Esc 随时急停或暂停。高危桌面操作仍需点按独立确认卡。关闭该开关可恢复传统按住说话。
- **语音自纠与口令急停**：本地规则引擎支持句中自我纠正，以及「停」「别动」等即时中断口令。

### 2. DeepSeek Harness (DSH) 深度协同
- **零会话绑定**：全局生效（`sessionId: "*"`），通过本机属主鉴权（`0600`）的 Unix Domain Socket Bridge 直接向 **DeepSeek Harness (DSH)** 当前活跃会话投递指令。
- **带外控制通道**：持久 Unix Socket 长连接（`getpeereid == getuid()`），状态推送延迟 `< 2ms`，支持 **断连即停**（UI 异常退出时 MCP 闸门自动熔断）。
- **极简 MCP 接口**：仅暴露 3 个强契约校验工具，完整兼容 PTC（Programmatic Tool Calling）JSON Schema 子集。

### 3. 三阶段执行引擎（Skydive Lite V2.2）
- **Phase 1（原生无障碍）**：零拷贝 `AXUIElement` 控件树遍历、`AXObserver` 事件唤醒验真、密码框写拦截、非空草稿防覆盖保护。
- **Phase 2（跨应用读写隔离与高危确认）**：严格区分只读与可写窗口租约；发送/提交类高危动作弹出独立琥珀色确认卡，并在目标控件绘制点击穿透高亮框，确认期间窗口移动即判 `STALE_SCOPE`。
- **Phase 3（本地视觉兜底）**：本机 Vision OCR (`vref`) 与 Retina 坐标映射的 Set-of-Mark (SoM) 网格定位，内置密码/敏感区 Fail-Closed 隐私拦截。

## 快速开始

### 环境要求
- **macOS 15 (Sequoia)** 及以上（推荐 Apple Silicon）
- **Swift 6.2**（Xcode 16+）
- **Node.js 18+**（用于 DSH Bridge 配置与联调测试）
- 已安装 **DeepSeek Harness (DSH)**（`~/.dsh`）

### 1. 编译并签名应用包

```bash
cd VoiceDesk
./build.sh
```

`./build.sh` 会以 Swift 6.2 编译并打包 `build/VoiceDesk.app`，同时完成本地签名：优先使用 `VOICEDESK_SIGNING_IDENTITY` 指定的身份，其次 `Apple Development`，再其次钥匙串中其他有效证书（如本机 `WeSnap Dev`），最后才退回 ad-hoc。使用固定证书签名时，指定要求绑定证书而非二进制哈希，因此**只需对 `build/VoiceDesk.app` 授权一次，后续重新编译调试可继续复用麦克风、语音识别与辅助功能权限**。调试请启动 `build/VoiceDesk.app`，不要直接运行 `.build/debug/VoiceDesk`；若修改了 MCP `--mcp-stdio` 服务端逻辑，在 DSH **Plugins** 中重载 `skydive-local-mcp` 即可让新子进程继承同一证书授权。

### 2. 运行自动化测试

```bash
# 运行全部 33 项 Swift 单元测试与契约安全测试
./tools/test.sh

# 运行 DeepSeek Harness (DSH) Bridge 联调测试
node tools/test_bridge.mjs
```

### 3. 接入 DeepSeek Harness (DSH)

生成并应用 DSH 桌面端配置补丁，让 **DeepSeek Harness** 自动以 `--mcp-stdio` 模式挂载 VoiceDesk：

```bash
node tools/render_dsh_patch.mjs
```

### 4. 启动 VoiceDesk

```bash
open build/VoiceDesk.app
```

点击顶部菜单栏波形图标，在控制面板中一键授予**麦克风**、**离线语音**与**辅助功能**权限，随后在任意窗口按住 **`⌥ Space`** 即可通过语音驱动 **DeepSeek Harness**。

## 目录结构

```text
VoiceDesk/
├── Sources/
│   ├── VoiceDesk/                 # macOS SwiftUI + AppKit 菜单栏面板、胶囊 HUD 与高亮层
│   └── VoiceDeskCore/             # Skydive Lite V2.2 MCP 服务、AXBackend、VisionInspector、安全闸门
├── Tests/VoiceDeskTests/          # 33 项契约、闸门、读写隔离、OCR/SoM 与控制通道测试
├── tools/
│   ├── test.sh                    # Swift 测试脚本
│   ├── render_dsh_patch.mjs       # DeepSeek Harness (DSH) MCP 与 Bridge 配置生成器
│   ├── test_bridge.mjs            # DSH Unix Socket Bridge 集成测试
│   └── sherpa_transcribe.mjs      # 可选 sherpa-onnx 本地离线转写脚本
├── docs/                          # Skydive Lite V2.1/V2.2 规范与验真报告
├── assets/                        # 产品视觉图与系统架构图
├── build.sh                       # 编译并签名 VoiceDesk.app
└── Package.swift                  # Swift 6.2 包配置（macOS 15+）
```

## 相关文档

- [Skydive Lite 架构规范（`docs/SPEC-V2.1.md`）](./docs/SPEC-V2.1.md)
- [MVP 实现报告（`docs/MVP-IMPLEMENTATION-REPORT.md`）](./docs/MVP-IMPLEMENTATION-REPORT.md)
- [Phase 0 验证报告（`docs/PHASE0-REPORT.md`）](./docs/PHASE0-REPORT.md)

## 开源共建与社区

欢迎提交 Issue、PR，或分享你的 **DeepSeek Harness (DSH)** + **Skydive** 桌面自动化工作流！

⭐ **觉得好用？** 欢迎给仓库点一颗 [Star](https://github.com/bytedd/VoiceDesk)，让更多 Mac 重度用户和 DSH 开发者发现这款隐私优先、纯本地离线的语音桌面助手。

<div align="center">
  <sub>Swift 6.2 · 100% 本地离线 ASR · 原生 Accessibility (AX) · 原生 MCP Server · Powered by DeepSeek Harness</sub>
</div>

## 开源协议

MIT License。
