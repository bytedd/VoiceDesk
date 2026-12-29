# VoiceDesk Session & Desktop Bridge

Local owner-authenticated bridge between `VoiceDesk.app` and DeepSeek Harness (profile `desktop`).

## What this bundle installs

1. `voicedesk-host-bridge` (`@voicedesk/dsh-bridge`):
   - Opens an owner-only (`0600`) Unix socket at `~/.dsh/state/voicedesk/bridge.sock`.
   - Allows the signed VoiceDesk app to list sessions, submit confirmed text to one explicitly bound `sessionId` with `requestId` deduplication (`mode: 'queue'` by default) via `ctx.sessionController.prompt`, and cancel a running session turn via `ctx.sessionController.cancel`.
   - Exposes the live DSH model catalog and current Session route, switches only the auto-resolved current Session for its next request, and restores the then-current deployment default without hard-coding a model ID.
   - Exposes passive `sessionController.state` snapshots (`get_session_state`) for continuous voice turn tracking and honors `delivery: "steer"`; explicit-session `cancel_session` retains pending inbox work and never cancels unrelated Sessions.
   - Registers a `tools/pre-execute` guard so `mcp__skydive__*` tools are only callable by the session holding the non-expired VoiceDesk binding.
2. `skydive-local-mcp` (`@deepseek-ai/dsh-mcp-client`):
   - Starts `build/VoiceDesk.app/Contents/MacOS/VoiceDesk --mcp-stdio --control-socket ~/.dsh/state/voicedesk/control.sock --ptc-schema` over stdio with `toolLoading: eager`.

## Usage

1. Open `build/VoiceDesk.app` (must have Accessibility, Speech Recognition and Microphone permissions for voice/direct window execution).
2. In VoiceDesk, click **重连/拉取会话** to connect to the Bridge socket and MCP control socket.
3. Select a target session and an explicitly authorized isolated target window (e.g. a fresh empty TextEdit document kept in front).
4. Deliver confirmed text (or enable **语音直达** explicitly) to issue a fresh short-lived lease and prompt the bound session.
5. Open **执行模型** in the menu-bar panel to switch the current Session model or choose **恢复默认**. The change applies to the next unprepared request; the running step keeps its captured route.

## Safety and limits

- No AppleScript, no simulated Enter/keystrokes, no clipboard writes.
- Writes only into non-sensitive empty fields in the focused, leased window; refuses overwriting different existing drafts.
- Disconnecting or closing VoiceDesk closes its lease-holding control connection, immediately tripping the MCP dispatch gate (`断连即停`).
- Uninstall or disable via DSH **Plugins** (calls the plugin dispose function, closing the socket and MCP subprocess).
