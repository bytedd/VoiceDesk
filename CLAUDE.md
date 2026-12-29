# VoiceDesk 本地验证映射

- 构建并签名：`./build.sh --debug`；发布构建使用 `./build.sh --release`。默认优先 `Apple Development`、其次本机固定证书 `WeSnap Dev`（可用 `VOICEDESK_SIGNING_IDENTITY` 指定），指定要求绑定证书而非 cdhash，授权一次后重编译可复用。
- 调试启动：必须运行已签名的 `build/VoiceDesk.app`（`open -g build/VoiceDesk.app` 或直接运行其 `Contents/MacOS/VoiceDesk`）；不要直接启动未打包的 `.build/debug/VoiceDesk`，它会形成另一套临时 TCC 身份。若修改了 `--mcp-stdio` 服务端逻辑，在 DSH Plugins 中重载 `skydive-local-mcp` 使其运行新二进制；同一证书签名下权限仍然复用。
- Swift 单元测试：`tools/test.sh`。
- DSH Bridge 真实 Unix Socket 测试（模拟 Host 服务）：`node tools/test_bridge.mjs`。
- 实时连续语音：`VOICEDESK_MENU_SNAPSHOT_DIR=/tmp/<独立目录> build/VoiceDesk.app/Contents/MacOS/VoiceDesk` 同时输出实时菜单与聆听胶囊浅色/深色快照；真实声学连续对话需在人声环境手动验收，单元测试不自动开麦。
- 网格：新增行使用 4 pt 网格；现有界面保留其历史间距，不大范围重排。当前项目尚无 `tools/grid-lint.sh` 与布局探针。
