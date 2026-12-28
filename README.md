<div align="center">

# VoiceDesk · Skydive Lite

### Voice-First macOS Desktop Agent & MCP Runtime for DeepSeek Harness (DSH)

**Speak Naturally. Execute Verifiably. Stay 100% On-Device.**

[![GitHub Stars](https://img.shields.io/github/stars/bytedd/VoiceDesk?style=for-the-badge&logo=github&color=f5c518)](https://github.com/bytedd/VoiceDesk/stargazers)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg?style=for-the-badge)](https://opensource.org/licenses/MIT)
[![macOS](https://img.shields.io/badge/macOS-15%2B-black?style=for-the-badge&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.2-orange?style=for-the-badge&logo=swift&logoColor=white)](https://www.swift.org/)
[![MCP](https://img.shields.io/badge/MCP-Native_Server-7B61FF?style=for-the-badge)](https://modelcontextprotocol.io/)

`macOS 15+` · `Swift 6.2` · `DeepSeek Harness (DSH)` · `Skydive Lite V2.2` · `100% On-Device ASR` · `MCP`

**English** | [简体中文](./README_CN.md)

<br />

<img src="./assets/hero-banner.jpg" alt="VoiceDesk Skydive Lite for DeepSeek Harness (DSH)" width="100%" />

</div>

> 🎙️ **Speak. Verified. Done.** Hold `⌥ Space` to command your Mac with 100% offline voice recognition — **no blind pixel clicks, no clipboard hijacking, no cloud audio uploads**, and a **< 1ms kill switch** that puts you back in control instantly.

**VoiceDesk** (codename **Skydive Lite**) is an open-source, voice-first macOS desktop automation runtime and native **MCP (Model Context Protocol)** server built for **DeepSeek Harness (DSH)**.

Hold a global hotkey (`⌥ Space`), speak naturally with 100% offline local speech recognition, and let **DeepSeek Harness (DSH)** plan and execute verified desktop actions across your Mac apps—backed by hardware-fast safety gates, strict read/write window isolation, and zero cloud speech dependencies.

## Why VoiceDesk × DeepSeek Harness (Skydive)?

Most desktop AI agents rely on brittle full-screen screenshots, simulated `Enter` keystrokes, or clipboard hijacking. **VoiceDesk (Skydive Lite)** takes a native, verifiable macOS engineering approach:

| Dimension | Typical Screenshot Bots | VoiceDesk (Skydive Lite × DSH) |
| :--- | :--- | :--- |
| **Voice Input** | Cloud ASR APIs (latency + privacy risk) | **100% On-Device** (`Apple Speech` or `sherpa-onnx`, zero cloud fallback) |
| **Session Routing** | Manual session IDs / copy-paste | **Zero Session Binding** — routes directly to active **DeepSeek Harness (DSH)** session |
| **UI Execution** | Blind pixel clicks & synthetic Enter | **Native Accessibility (`AXUIElement`)** + `AXObserver` wakeups; never touches clipboard or simulates Enter |
| **Safety & Abort** | Unstoppable mid-flight scripts | **< 1ms Dual-Esc** out-of-band kill switch, human takeover detection, voice stop (`"停"`) |
| **High-Risk Actions** | Silently submits or deletes | **Independent Confirmation Card** with live target highlight ring & `STALE_SCOPE` window-move lock |
| **Visual Fallback** | Full-screen upload to cloud | **Local Vision OCR (`vref`)** + bounded **Set-of-Mark (SoM)** with fail-closed privacy redaction |

## Product Showcase

### Control Center-Style Menu Bar Panel

A pure `.accessory` menu bar utility (zero Dock icon, zero persistent window) featuring live permission tiles, visual hotkey keycaps, offline ASR engine switching, and real-time **MCP / DSH** connection indicators.

<div align="center">
  <img src="./assets/menubar-popover.jpg" alt="VoiceDesk Control Center Menu Bar UI" width="78%" />
</div>

### System Architecture

<div align="center">
  <img src="./assets/architecture-diagram.jpg" alt="VoiceDesk Skydive Lite and DeepSeek Harness Architecture" width="100%" />
</div>

## Core Capabilities

### 1. Strictly On-Device Voice & Top-Center Capsule HUD
- **Dual Local ASR Backends**: Supports macOS on-device **Apple Speech (`zh-CN`)** and local **sherpa-onnx** offline recognition, with automatic manual text fallback if permissions or local models are unavailable—never silently escalating to cloud ASR.
- **7-State Non-Activating Capsule HUD**: Floats cleanly below the menu bar / Notch without stealing window focus (`listening` → `thinking` → `executing` → `awaitingConfirmation` → `completed` / `interrupted` / `fallbackInput`).
- **Voice Self-Correction & Stop Phrases**: Local deterministic parsing handles mid-sentence corrections and immediate voice stop commands.

### 2. Native DeepSeek Harness (DSH) Integration
- **Zero Session Binding**: VoiceDesk operates globally (`sessionId: "*"`) and dispatches voice prompts directly to your active **DeepSeek Harness (DSH)** session via an owner-only Unix Domain Socket bridge.
- **Out-of-Band Control Channel**: Maintains a persistent `0600` Unix socket (`getpeereid == getuid()`) with real-time event push (`< 2ms` UI latency) and **disconnect-to-stop** lease revocation.
- **Minimal MCP Surface**: Exposes only 3 contract-validated MCP tools (`select` / `observe` / `act`) with PTC-compatible JSON Schema.

### 3. Three-Phase Execution Engine (Skydive Lite V2.2)
- **Phase 1 — Accessibility Native**: Zero-copy `AXUIElement` tree traversal, `AXObserver` event-driven verification, password-field write blocking, and non-empty draft overwrite protection.
- **Phase 2 — Cross-App Isolation & Confirmation**: Enforces `read` vs `write` window leases across multiple apps; high-risk actions (such as sending messages or submitting forms) trigger an independent amber confirmation card with target bounding-box highlight and `STALE_SCOPE` invalidation if the window moves.
- **Phase 3 — Local Visual Fallback**: On-device Vision OCR (`vref`) and Retina-mapped Set-of-Mark (SoM) grid targeting with fail-closed sensitive-region interception.

## Quick Start

### Requirements
- **macOS 15 (Sequoia)** or later (Apple Silicon recommended)
- **Swift 6.2** toolchain (Xcode 16+)
- **Node.js 18+** (for DSH bridge patch & integration scripts)
- **DeepSeek Harness (DSH)** installed locally (`~/.dsh`)

### 1. Build Signed App Bundle

```bash
cd VoiceDesk
./build.sh
```

`./build.sh` compiles the Swift 6.2 binary, packages `build/VoiceDesk.app`, and applies an ad-hoc signature so macOS TCC permissions persist cleanly across rebuilds.

### 2. Run Verification Suite

```bash
# Run all 33 Swift unit & contract tests (Phase 1–3, MCP, Control Channel, Safety Gates)
./tools/test.sh

# Run DeepSeek Harness (DSH) bridge integration tests
node tools/test_bridge.mjs
```

### 3. Connect to DeepSeek Harness (DSH)

Generate or apply the DSH desktop profile patch so **DeepSeek Harness** launches VoiceDesk in `--mcp-stdio` mode:

```bash
node tools/render_dsh_patch.mjs
```

### 4. Launch VoiceDesk

```bash
open build/VoiceDesk.app
```

Click the waveform icon in your macOS menu bar to grant **Microphone**, **Speech Recognition**, and **Accessibility** permissions, then hold **`⌥ Space`** anywhere to speak to **DeepSeek Harness**.

## Project Structure

```text
VoiceDesk/
├── Sources/
│   ├── VoiceDesk/                 # macOS SwiftUI + AppKit Menu Bar Popover, Capsule HUD & Overlays
│   └── VoiceDeskCore/             # Skydive Lite V2.2 MCP Server, AXBackend, VisionInspector, Safety Gate
├── Tests/VoiceDeskTests/          # 33 contract, gate, isolation, OCR/SoM & control-channel tests
├── tools/
│   ├── test.sh                    # Swift test runner
│   ├── render_dsh_patch.mjs       # DeepSeek Harness (DSH) MCP & bridge config generator
│   ├── test_bridge.mjs            # DSH Unix-socket bridge test suite
│   └── sherpa_transcribe.mjs      # Optional local sherpa-onnx offline ASR helper
├── docs/                          # Skydive Lite V2.1/V2.2 specs & verification reports
├── assets/                        # Product visuals & architecture diagrams
├── build.sh                       # Build & sign VoiceDesk.app bundle
└── Package.swift                  # Swift 6.2 package manifest (macOS 15+)
```

## Documentation

- [Skydive Lite Specification (`docs/SPEC-V2.1.md`)](./docs/SPEC-V2.1.md)
- [MVP Implementation Report (`docs/MVP-IMPLEMENTATION-REPORT.md`)](./docs/MVP-IMPLEMENTATION-REPORT.md)
- [Phase 0 Verification Report (`docs/PHASE0-REPORT.md`)](./docs/PHASE0-REPORT.md)

## Contributing & Community

Issues, pull requests, and discussions are welcome! If you're building with **DeepSeek Harness (DSH)**, **Skydive**, or local macOS **MCP** agents, we'd love to hear about your workflow.

⭐ **Enjoying VoiceDesk?** Give the repo a [star](https://github.com/bytedd/VoiceDesk) — it helps more Mac power users and DSH builders discover privacy-first, voice-driven desktop automation.

<div align="center">
  <sub>Built with Swift 6.2 · 100% On-Device ASR · Native Accessibility (AX) · Native MCP Server · Powered by DeepSeek Harness</sub>
</div>

## License

MIT License.
