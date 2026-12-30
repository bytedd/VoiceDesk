import Foundation
import Testing
@testable import VoiceDeskCore

@Suite("Skydive 全双工硬件 AEC、毫秒级打断、Tier-0 直达与语音/视觉分流架构测试")
struct FullDuplexArchitectureTests {
    @Test("语音频带滤波器：放行 1kHz 人声频段，强抑制 40Hz 桌震低频")
    func speechBandFilterPassesVoiceAndAttenuatesRumble() {
        let sampleRate = 48_000.0
        let count = 2_400 // 50 ms
        let voiceSamples: [Float] = (0..<count).map { i in
            let t = Double(i) / sampleRate
            return Float(0.20 * sin(2.0 * Double.pi * 1_000.0 * t))
        }
        let rumbleSamples: [Float] = (0..<count).map { i in
            let t = Double(i) / sampleRate
            return Float(0.20 * sin(2.0 * Double.pi * 40.0 * t))
        }

        var filter = SpeechBandFilter()
        let voice = filter.analyze(samples: voiceSamples, sampleRate: sampleRate)
        filter.reset()
        let rumble = filter.analyze(samples: rumbleSamples, sampleRate: sampleRate)

        #expect(voice.speechBandRMS / max(voice.rms, 1e-6) > 0.70)
        #expect(rumble.speechBandRMS / max(rumble.rms, 1e-6) < 0.25)
    }

    @Test("声学全双工 VAD：硬件 AEC 播报中 80ms 内瞬时触发人声打断，同时忽略残余回声与低频震动")
    func acousticBargeInTriggersWithin80msUnderHardwareAEC() {
        var vad = AcousticBargeInVAD()

        // 1. Quiet AEC-cancelled TTS floor during active playback must NOT false-trigger.
        for _ in 0..<25 {
            let ev = vad.process(AudioFrameMetrics(
                rms: 0.008,
                speechBandRMS: 0.005,
                zeroCrossingRate: 0.05,
                duration: 0.02,
                isPlaybackActive: true,
                isHardwareAECActive: true,
                isHeadphoneOutput: false
            ))
            #expect(ev == .none)
        }

        // 2. Low-frequency desk thump (high full RMS, low speech-band ratio) must NOT trigger.
        for _ in 0..<10 {
            let ev = vad.process(AudioFrameMetrics(
                rms: 0.12,
                speechBandRMS: 0.015,
                zeroCrossingRate: 0.002,
                duration: 0.02,
                isPlaybackActive: true,
                isHardwareAECActive: true,
                isHeadphoneOutput: false
            ))
            #expect(ev == .none)
        }

        // 3. Human speech onset while TTS is playing triggers acoustic barge-in in <= 80 ms (4 x 20ms frames)!
        var triggeredAtMs: Int?
        for idx in 1...6 {
            let ev = vad.process(AudioFrameMetrics(
                rms: 0.06,
                speechBandRMS: 0.048,
                zeroCrossingRate: 0.08,
                duration: 0.02,
                isPlaybackActive: true,
                isHardwareAECActive: true,
                isHeadphoneOutput: false
            ))
            if ev == .speechStarted(isBargeIn: true) {
                triggeredAtMs = idx * 20
                break
            }
        }
        #expect(triggeredAtMs != nil)
        #expect((triggeredAtMs ?? 999) <= 80)

        // 4. Fallback non-AEC speaker mode ignores moderate speaker bleed (RMS 0.04).
        var fallbackVAD = AcousticBargeInVAD()
        for _ in 0..<20 {
            let ev = fallbackVAD.process(AudioFrameMetrics(
                rms: 0.05,
                speechBandRMS: 0.04,
                zeroCrossingRate: 0.07,
                duration: 0.02,
                isPlaybackActive: true,
                isHardwareAECActive: false,
                isHeadphoneOutput: false
            ))
            #expect(ev == .none)
        }
    }

    @Test("语音会话状态机：打断时立即递增 turnId、发出全链路停止副作用，并防止重复取消 DSH")
    func voiceSessionFSMTurnIsolationAndBargeInEffects() {
        var fsm = VoiceSessionStateMachine()
        fsm.startSession()
        let firstTurn = fsm.activeTurnId
        fsm.setDSHBusy(true)
        fsm.markAssistantSpeaking(true)
        #expect(fsm.phase == .speaking(turnId: firstTurn))

        let barge = fsm.beginUserSpeech(acousticBargeIn: true)
        #expect(barge.isBargeIn)
        #expect(barge.turnId > firstTurn)
        #expect(!fsm.isCurrentTurn(firstTurn))
        #expect(fsm.isCurrentTurn(barge.turnId))
        #expect(barge.effects.contains(.stopPlaybackImmediately))
        #expect(barge.effects.contains(.cancelRemoteSpeechSynthesis))
        #expect(barge.effects.contains(.cancelDSHTurn))
        #expect(barge.effects.contains(.resetSpeechSegmenter))
        #expect(barge.effects.contains(.clearReplyPreview))

        let finished = fsm.finishUserSpeech()
        #expect(finished.turnId == barge.turnId)
        #expect(finished.didAlreadyCancelDSH)
    }

    @Test("Tier-0 确定性路由：打开 GitHub/应用直达且零废话；复合多步指令绝不误截")
    func tier0ActionRouterAndCompoundGuard() {
        let localApps: Set<String> = ["chrome", "飞书", "浏览器"]
        let resolver: (String) -> Bool = { localApps.contains($0.lowercased()) }

        // Single-step web & app opens route deterministically to Tier-0
        #expect(VoiceActionRouter.route(utterance: "打开 GitHub", canResolveLocalApp: resolver) == .openWeb(url: "https://github.com", displayName: "GitHub"))
        #expect(VoiceActionRouter.route(utterance: "你打开 GitHub", canResolveLocalApp: resolver) == .openWeb(url: "https://github.com", displayName: "GitHub"))
        #expect(VoiceActionRouter.route(utterance: "打开吉特哈布", canResolveLocalApp: resolver) == .openWeb(url: "https://github.com", displayName: "GitHub"))
        #expect(VoiceActionRouter.route(utterance: "帮我打开一下 GitHub 吧", canResolveLocalApp: resolver) == .openWeb(url: "https://github.com", displayName: "GitHub"))
        #expect(VoiceActionRouter.route(utterance: "打开 B站", canResolveLocalApp: resolver) == .openWeb(url: "https://www.bilibili.com", displayName: "Bilibili"))
        #expect(VoiceActionRouter.route(utterance: "切到 Chrome", canResolveLocalApp: resolver) == .openTarget(query: "Chrome"))
        #expect(VoiceActionRouter.route(utterance: "打开飞书", canResolveLocalApp: resolver) == .openTarget(query: "飞书"))
        #expect(VoiceActionRouter.route(utterance: "清除标注", canResolveLocalApp: resolver) == .clearAnnotation)
        #expect(VoiceBudgetPolicy.maxSpokenCharacters(for: .tier0Action, userText: "打开 GitHub") == 0)

        // Compound or inspection tasks MUST escalate to the Brain/DSH
        #expect(VoiceActionRouter.route(utterance: "打开 GitHub 帮我看看最近的 Actions 报错", canResolveLocalApp: resolver) == .needsBrain)
        #expect(VoiceActionRouter.route(utterance: "打开 GitHub，查一下 VoiceDesk 状态", canResolveLocalApp: resolver) == .needsBrain)
        #expect(VoiceActionRouter.route(utterance: "打开这个页面", canResolveLocalApp: resolver) == .needsBrain)
    }

    @Test("Tier-0 语音暂停监听路由与 FastBrain 协议解析：精确识别暂停口令，且不误伤媒体/任务/问句")
    func tier0PauseListeningRoutingAndFastBrainFallback() {
        let resolver: (String) -> Bool = { _ in false }

        let pausePhrases = [
            "暂停监听", "先暂停监听", "帮我暂停一下监听吧", "停止监听", "关闭监听",
            "先别听了", "不要再听了", "别监听了", "静音", "闭麦", "关闭麦克风",
            "暂停", "先暂停", "暂停一下", "休眠",
            "pause listening", "stop listening", "mute mic"
        ]
        for phrase in pausePhrases {
            #expect(
                VoiceActionRouter.route(utterance: phrase, canResolveLocalApp: resolver) == .pauseListening,
                "Expected '\(phrase)' to route to .pauseListening"
            )
        }

        let nonPausePhrases = [
            "暂停音乐", "暂停视频", "暂停播放", "暂停当前任务",
            "怎么暂停监听", "打开 GitHub 然后暂停监听",
            "开启监听", "恢复监听"
        ]
        for phrase in nonPausePhrases {
            #expect(
                VoiceActionRouter.route(utterance: phrase, canResolveLocalApp: resolver) != .pauseListening,
                "Expected '\(phrase)' NOT to route to .pauseListening"
            )
        }

        // FastBrain conversational fallback action parsing
        let parsed = FastBrainProtocolParser.parseFinal("好，已暂停。\n<<<ACTION:{\"type\":\"pause_listening\"}>>>")
        #expect(parsed.spokenReply == "好，已暂停。")
        #expect(parsed.action == .pauseListening)

        // Interrupt keyword matches "打断" / "停" and never confuses with "暂停"
        #expect(LocalStopPhraseMatcher.isStopCommand("打断"))
        #expect(LocalStopPhraseMatcher.isStopCommand("打断一下"))
        #expect(LocalStopPhraseMatcher.isStopCommand("停"))
        #expect(!LocalStopPhraseMatcher.isStopCommand("暂停"))
        #expect(!LocalStopPhraseMatcher.isStopCommand("暂停监听"))

        // FSM stays strictly muted until manually resumed
        var fsm = VoiceSessionStateMachine()
        fsm.startSession()
        fsm.setMuted(true)
        #expect(fsm.phase == .muted)
        let ignored = fsm.beginUserSpeech(acousticBargeIn: true)
        #expect(ignored.effects.isEmpty)
        #expect(fsm.phase == .muted)
        fsm.setMuted(false)
        #expect(fsm.phase == .listening)
    }

    @Test("语音/视觉分流提炼器：将冗长 DSH Markdown 报告压缩为 ≤65 字结论，不朗读代码与表格")
    func voiceResponseDistillerSeparatesVisualFromSpeech() {
        let longDSHReport = """
        ### 检查完成

        我已经帮你检查了 VoiceDesk 的构建状态，发现有 2 个单元测试因为权限被拦截。

        | 文件 | 状态 | 耗时 |
        | --- | --- | --- |
        | MCPServerTests.swift | FAIL | 240ms |

        ```swift
        let socket = try LocalControlServer(socketPath: "/tmp/a.sock")
        ```

        详细日志位于 `/Users/pony/work/tools/VoiceDesk/build/test.log`，你可以查看 https://github.com/bytedd/VoiceDesk/actions 获取更多历史记录。
        """

        let budget = VoiceBudgetPolicy.maxSpokenCharacters(for: .dshResult, userText: "帮我查下构建状态")
        #expect(budget == 65)
        let spoken = VoiceResponseDistiller.distillForSpeech(longDSHReport, maxChars: budget)
        #expect(!spoken.isEmpty)
        #expect(spoken.count <= budget + VoiceResponseDistiller.detailOnScreenCue.count + 4)
        #expect(!spoken.contains("```"))
        #expect(!spoken.contains("LocalControlServer"))
        #expect(!spoken.contains("https://"))
        #expect(!spoken.contains("|"))
        #expect(spoken.hasSuffix(VoiceResponseDistiller.detailOnScreenCue))

        // Explicit verbose request raises budget cleanly
        #expect(VoiceBudgetPolicy.maxSpokenCharacters(for: .dshResult, userText: "帮我详细读给我听") == 200)
    }

    @Test("防自激回声回归：硬件 AEC 放行短打断，且长回复后不再因单字集合重合吞掉真实人声")
    func echoFilterDoesNotBlackholeHumanSpeechAfterLongReply() {
        let longSpoken = "我已经帮你打开了页面，正在查看仓库里的所有提交记录、构建日志和配置文件，等一下把完整结果整理出来给你看。"

        // Under hardware VPIO AEC, short 2-char human barge-in ("不对", "换个") MUST NEVER be dropped!
        #expect(AssistantEchoFilter.extractUserSpeech(
            recognized: "不对",
            recentSpokenText: longSpoken,
            isPostSpeechTail: false,
            isSpeakerActivelyPlaying: true,
            isHardwareAECActive: true
        ) == "不对")

        // Even without hardware AEC, a real human sentence sharing common Chinese characters MUST NOT be swallowed!
        let userBargeIn = "我不要看这个页面，帮我打开别的文件"
        #expect(AssistantEchoFilter.extractUserSpeech(
            recognized: userBargeIn,
            recentSpokenText: longSpoken,
            isPostSpeechTail: false,
            isSpeakerActivelyPlaying: true,
            isHardwareAECActive: false
        ) == userBargeIn)
    }

    @Test("DSH 429 自动故障转移：限流时自动切换到备用服务商的快速模型，所有服务商耗尽时返回 nil")
    func dshAutomaticRateLimitProviderFailover() {
        let state = HostBridgeModelState(
            sessionId: "s-voice",
            current: BridgeModelSelection(provider: "kimi-coding", model: "kimi-k3.2-flash", reasoningEffort: "low"),
            defaultSelection: BridgeModelSelection(provider: "kimi-coding", model: "kimi-k3.2-flash"),
            providers: [
                BridgeModelProvider(id: "deepseek-account", name: "DeepSeek", models: [
                    BridgeModelItem(provider: "deepseek-account", model: "deepseek-flash", name: "DeepSeek Flash"),
                    BridgeModelItem(provider: "deepseek-account", model: "deepseek-v4-pro", name: "DeepSeek V4 Pro")
                ]),
                BridgeModelProvider(id: "kimi-coding", name: "Kimi", models: [
                    BridgeModelItem(provider: "kimi-coding", model: "kimi-k3.2-flash", name: "Kimi K3.2 Flash")
                ])
            ],
            failures: []
        )

        let fallback = state.nextFallbackModel(avoidingProviders: ["kimi-coding"])
        #expect(fallback == BridgeModelSelection(provider: "deepseek-account", model: "deepseek-flash", reasoningEffort: "low"))
        #expect(state.nextFallbackModel(avoidingProviders: ["kimi-coding", "deepseek-account"]) == nil)
    }

    @Test("System-1 本地优先路由：覆盖打开并播放、所见即所点、分屏、滚屏、搜索、硬件控制、指路与目录，同时绝不误截复合任务")
    func system1LocalFirstRoutingAndCompoundGuards() {
        let localApps: Set<String> = ["chrome", "网易云音乐", "spotify", "浏览器"]
        let resolver: (String) -> Bool = { localApps.contains($0.lowercased()) }

        // 1. Chained Open + Play music
        #expect(VoiceActionRouter.route(utterance: "打开网易云音乐之后播放音乐", canResolveLocalApp: resolver) == .local(.openAndPlay(target: "网易云音乐")))
        #expect(VoiceActionRouter.route(utterance: "帮我打开网易云音乐放歌", canResolveLocalApp: resolver) == .local(.openAndPlay(target: "网易云音乐")))
        #expect(VoiceActionRouter.route(utterance: "打开 Spotify 播放音乐", canResolveLocalApp: resolver) == .local(.openAndPlay(target: "Spotify")))

        // 2. Media controls vs Mic pause listening (no collision!)
        #expect(VoiceActionRouter.route(utterance: "暂停", canResolveLocalApp: resolver) == .pauseListening)
        #expect(VoiceActionRouter.route(utterance: "静音", canResolveLocalApp: resolver) == .pauseListening)
        #expect(VoiceActionRouter.route(utterance: "暂停音乐", canResolveLocalApp: resolver) == .local(.media(.playPause)))
        #expect(VoiceActionRouter.route(utterance: "下一首", canResolveLocalApp: resolver) == .local(.media(.nextTrack)))
        #expect(VoiceActionRouter.route(utterance: "系统静音", canResolveLocalApp: resolver) == .local(.system(.muteToggle)))
        #expect(VoiceActionRouter.route(utterance: "音量大一点", canResolveLocalApp: resolver) == .local(.system(.volumeUp)))

        // 3. Visible-element click ("点开 WeSnap 那个项目" / "打开 WeSnap 这个仓库")
        #expect(VoiceActionRouter.route(utterance: "点开 WeSnap 那个项目", canResolveLocalApp: resolver) == .local(.clickVisibleElement(query: "WeSnap 那个项目")))
        #expect(VoiceActionRouter.route(utterance: "点一下 Actions", canResolveLocalApp: resolver) == .local(.clickVisibleElement(query: "Actions")))
        #expect(VoiceActionRouter.route(utterance: "你打开 WeSnap 这个仓库", canResolveLocalApp: resolver) == .local(.clickVisibleElement(query: "WeSnap")))

        // 4. Window layout, browser nav, scroll, web search, annotate, folder
        #expect(VoiceActionRouter.route(utterance: "左半屏", canResolveLocalApp: resolver) == .local(.windowLayout(.leftHalf)))
        #expect(VoiceActionRouter.route(utterance: "刷新一下", canResolveLocalApp: resolver) == .local(.browserNav(.refresh)))
        #expect(VoiceActionRouter.route(utterance: "往下滚一点", canResolveLocalApp: resolver) == .local(.scroll(.down)))
        #expect(VoiceActionRouter.route(utterance: "GitHub 搜一下 VoiceDesk", canResolveLocalApp: resolver) == .local(.webSearch(engine: .github, query: "VoiceDesk")))
        #expect(VoiceActionRouter.route(utterance: "设置按钮在哪，指给我看", canResolveLocalApp: resolver) == .local(.annotateVisibleElement(query: "设置按钮")))
        #expect(VoiceActionRouter.route(utterance: "打开下载目录", canResolveLocalApp: resolver) == .local(.openFolder(query: "下载")))

        // 5. Compound / inspection tasks MUST still escalate to Brain/DSH
        #expect(VoiceActionRouter.route(utterance: "打开 WeSnap 仓库查一下最近报错", canResolveLocalApp: resolver) == .needsBrain)
        #expect(VoiceActionRouter.route(utterance: "Google 搜一下 Swift 6 然后总结", canResolveLocalApp: resolver) == .needsBrain)
    }

    @Test("AX 可见控件匹配与高危安全护栏：唯一命中 WeSnap、歧义拒绝瞎点、高危按钮 100% 拦截")
    func visibleAXCandidateScoringAndSafetyGuard() {
        let candidates = [
            AXVisibleCandidate(index: 0, label: "pony/WeSnap", role: "AXLink", url: "https://github.com/pony/WeSnap"),
            AXVisibleCandidate(index: 1, label: "pony/VoiceDesk", role: "AXLink", url: "https://github.com/pony/VoiceDesk"),
            AXVisibleCandidate(index: 2, label: "Actions", role: "AXTabButton"),
            AXVisibleCandidate(index: 3, label: "更多", role: "AXButton"),
            AXVisibleCandidate(index: 4, label: "更多", role: "AXButton", url: "https://example.com/other")
        ]

        // Unique match strips Chinese filler suffixes ("WeSnap 那个项目" -> "WeSnap") and matches URL/token cleanly!
        if case .unique(let best, let score) = AXVisibleCandidateScorer.selectBest(query: "WeSnap 那个项目", from: candidates) {
            #expect(best.index == 0)
            #expect(score >= 90)
        } else {
            Issue.record("Expected unique AX match for WeSnap")
        }

        // Duplicate identical labels pointing to different URLs -> ambiguous (never blind-click!)
        if case .ambiguous(let items) = AXVisibleCandidateScorer.selectBest(query: "更多", from: candidates) {
            #expect(items.count == 2)
        } else {
            Issue.record("Expected ambiguous result for duplicate '更多' buttons")
        }

        // High-risk safety guard blocks destructive/send/payment labels
        #expect(LocalClickSafetyGuard.isHighRisk(label: "删除仓库"))
        #expect(LocalClickSafetyGuard.isHighRisk(label: "发送消息"))
        #expect(LocalClickSafetyGuard.isHighRisk(label: "Merge pull request"))
        #expect(!LocalClickSafetyGuard.isHighRisk(label: "pony/WeSnap"))
        #expect(!LocalClickSafetyGuard.isHighRisk(label: "Actions"))

        // 4B FastBrain protocol parses all new local System-1 actions cleanly
        let parsedPlay = FastBrainProtocolParser.parseFinal("好。\n<<<ACTION:{\"type\":\"open_and_play\",\"target\":\"网易云音乐\"}>>>")
        #expect(parsedPlay.action == .localAction(.openAndPlay(target: "网易云音乐")))
        let parsedClick = FastBrainProtocolParser.parseFinal("点开了。\n<<<ACTION:{\"type\":\"click_element\",\"query\":\"WeSnap\"}>>>")
        #expect(parsedClick.action == .localAction(.clickVisibleElement(query: "WeSnap")))
        let parsedLayout = FastBrainProtocolParser.parseFinal("好。\n<<<ACTION:{\"type\":\"window_layout\",\"layout\":\"left_half\"}>>>")
        #expect(parsedLayout.action == .localAction(.windowLayout(.leftHalf)))
    }

    @Test("架构级防劫持：统一双语语音匹配、最小上下文门控、Action-First 协议、确定性接地护栏与结构化回合追踪")
    func bilingualPhoneticMatchingContextGatingAndGroundingGuard() throws {
        let localApps: Set<String> = ["gemini", "chrome", "浏览器"]
        let resolver: (String) -> Bool = { localApps.contains($0.lowercased()) }

        // 1. Unified linguistic phonetic matcher covers ALL web brands without hand-coded homophone tables
        let webExpectations: [(utterance: String, expectedURL: String, expectedName: String)] = [
            ("打开 GitHub", "https://github.com", "GitHub"),
            ("打开，GitHub", "https://github.com", "GitHub"),
            ("打开一下，GitHub", "https://github.com", "GitHub"),
            ("把 GitHub 打开", "https://github.com", "GitHub"),
            ("打开 GitHub 页面", "https://github.com", "GitHub"),
            ("打开 get hub", "https://github.com", "GitHub"),
            ("打开 githup", "https://github.com", "GitHub"),
            ("打开吉特哈布", "https://github.com", "GitHub"),
            ("打开给特哈勃", "https://github.com", "GitHub"),
            ("打开给哈布", "https://github.com", "GitHub"),
            ("打开克劳德", "https://claude.ai", "Claude"),
            ("打开费格玛", "https://www.figma.com", "Figma"),
            ("打开迪普西克", "https://chat.deepseek.com", "DeepSeek"),
            ("打开维赛尔", "https://vercel.com", "Vercel"),
            ("打开林尼尔", "https://linear.app", "Linear")
        ]
        for item in webExpectations {
            #expect(
                VoiceActionRouter.route(utterance: item.utterance, canResolveLocalApp: resolver)
                    == .openWeb(url: item.expectedURL, displayName: item.expectedName),
                "Expected '\(item.utterance)' to route to \(item.expectedName)"
            )
        }

        // Compound clauses and questions MUST still escalate to Brain/DSH
        #expect(VoiceActionRouter.route(utterance: "打开，GitHub，顺便看下报错", canResolveLocalApp: resolver) == .needsBrain)
        #expect(VoiceActionRouter.route(utterance: "打开 GitHub 吗？", canResolveLocalApp: resolver) == .needsBrain)

        // 2. Short ASCII fragments NEVER hijack longer local apps ("g"/"ge" -> Gemini, "gi" -> logioptionsplus)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "g", queryCompact: "g", candidates: ["Gemini"]) == 0)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "ge", queryCompact: "ge", candidates: ["Gemini"]) == 0)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "gi", queryCompact: "gi", candidates: ["logioptionsplus"]) == 0)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "qq", queryCompact: "qq", candidates: ["QQ"]) == 100)
        #expect(DynamicAppResolver.bestMatchScore(queryLower: "gemini", queryCompact: "gemini", candidates: ["Gemini"]) == 100)

        // 3. ASR contextualStrings keeps high-frequency web brands even when current window is noisy
        let noisyEntities = (1...30).map { "界面按钮\($0)" } + ["Gemini", "新对话"]
        let noisyProjects = (1...25).map { "Project\($0)" }
        let geminiScreen = DesktopContextSnapshot(
            frontmostAppName: "Gemini",
            windowTitle: "Gemini - 新对话",
            activeURL: "https://gemini.google.com/app",
            visibleEntities: noisyEntities,
            workspaceProjects: noisyProjects,
            installedAppNames: ["Gemini", "Microsoft Edge", "Safari"]
        )
        let hints = geminiScreen.asrContextualStrings(maxCount: 96)
        #expect(hints.contains("GitHub"))
        #expect(hints.contains("Google"))

        // 4. Principle of Least Context: global launch turns do NOT inject noisy screen buttons or stale chat history
        #expect(ScreenContextRelevancePolicy.mode(for: "打开 GitHub") == .minimalGlobal)
        #expect(ScreenContextRelevancePolicy.mode(for: "把 Notion 打开") == .minimalGlobal)
        #expect(ScreenContextRelevancePolicy.mode(for: "点开新对话") == .fullScreen)
        #expect(ScreenContextRelevancePolicy.mode(for: "看看当前页面报错") == .fullScreen)

        var orch = FastBrainOrchestrator(maxHistoryMessages: 6)
        orch.recordExchange(user: "今天天气怎么样", assistant: "今天晴转多云。")
        let globalMessages = orch.buildTurnMessages(
            userText: "打开 Linear",
            context: .init(desktopSummary: geminiScreen.compactPromptSummary(), dshBusy: false)
        )
        #expect(globalMessages.count == 2) // system + current user only (no chat history, no Gemini screen noise)
        #expect(globalMessages.allSatisfy { !$0.content.contains("新对话") && !$0.content.contains("Gemini") })

        // 5. Action-First protocol suppresses speculative TTS during action streaming while keeping Q&A instant
        #expect(FastBrainProtocolParser.visibleSpokenPrefix(from: "<<<ACTION:{\"type\":\"open_target\"") == "")
        #expect(FastBrainProtocolParser.visibleSpokenPrefix(from: "<<<ACTION:{\"type\":\"open_target\",\"target\":\"https://github.com\"}>>>\n好") == "")
        #expect(FastBrainProtocolParser.visibleSpokenPrefix(from: "今天天气不错。") == "今天天气不错。")

        let actionFirst = FastBrainProtocolParser.parseFinal("<<<ACTION:{\"type\":\"inspect_screen\",\"question\":\"看报错\"}>>>\n我看一下。")
        #expect(actionFirst.action == .inspectScreen(question: "看报错"))
        #expect(actionFirst.spokenReply == "我看一下。")
        #expect(FastBrainAction.openTarget(target: "https://github.com").isStatelessLocalAction)
        #expect(!FastBrainAction.none.isStatelessLocalAction)

        // 6. Deterministic Action Grounding Guard blocks screen-context hijacks independent of prompt wording
        if case .rejectScreenHijack = FastBrainActionGrounder.validate(
            action: .openTarget(target: "Gemini"),
            userText: "打开 github",
            snapshot: geminiScreen
        ) {
            // expected rejection
        } else {
            Issue.record("Expected grounding guard to reject ungrounded Gemini hijack for '打开 github'")
        }
        if case .rejectScreenHijack = FastBrainActionGrounder.validate(
            action: .localAction(.clickVisibleElement(query: "新对话")),
            userText: "打开 github",
            snapshot: geminiScreen
        ) {
            // expected rejection
        } else {
            Issue.record("Expected grounding guard to reject ungrounded '新对话' click for '打开 github'")
        }
        #expect(FastBrainActionGrounder.validate(
            action: .openTarget(target: "https://github.com"),
            userText: "打开 github",
            snapshot: geminiScreen
        ) == .allow)
        #expect(FastBrainActionGrounder.validate(
            action: .openTarget(target: "https://github.com"),
            userText: "打开吉特哈布",
            snapshot: geminiScreen
        ) == .allow)
        #expect(FastBrainActionGrounder.validate(
            action: .localAction(.clickVisibleElement(query: "新对话")),
            userText: "点开新对话",
            snapshot: geminiScreen
        ) == .allow)

        // 7. Structured Turn Trace Logger persists valid JSONL records to disk
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("vd-trace-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let traceURL = tempDir.appendingPathComponent("voice-turns.jsonl")
        let logger = VoiceTurnTraceLogger(fileURL: traceURL, maxFileBytes: 64 * 1024, isEnabled: true)
        let sample = VoiceTurnTraceRecord(
            turnId: 7,
            asrText: "打开 github",
            route: "tier0",
            tier0Decision: "openWeb(GitHub)",
            screenContextMode: ScreenContextMode.minimalGlobal.rawValue,
            screenApp: "Gemini",
            screenTitle: "Gemini - 新对话",
            guardDecision: "passed",
            outcome: "succeeded(已打开 GitHub)"
        )
        logger.recordSync(sample)
        let rawData = try Data(contentsOf: traceURL)
        let lineData = Data(String(decoding: rawData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        let decoded = try JSONDecoder().decode(VoiceTurnTraceRecord.self, from: lineData)
        #expect(decoded == sample)
    }

    @Test("Tier-1.5 本地 MLX 视觉协议解析、健康状态解码与屏幕录制权限路径")
    func localMLXVisionProtocolHealthAndPermission() throws {
        // 1. FastBrain inspect_screen action parsing
        let parsed = FastBrainProtocolParser.parseFinal("我看一下。\n<<<ACTION:{\"type\":\"inspect_screen\",\"question\":\"报错弹窗里写了什么\"}>>>")
        #expect(parsed.spokenReply == "我看一下。")
        #expect(parsed.action == .inspectScreen(question: "报错弹窗里写了什么"))

        // 2. Vision health flag decoding
        let json = """
        {"ok":true,"llm_ready":true,"vision_ready":true,"tts_ready":true,"llm_backend":"mlx_vlm","llm_model":"Qwen3.5-4B-MLX-4bit"}
        """
        let health = try JSONDecoder().decode(FastBrainHealth.self, from: Data(json.utf8))
        #expect(health.llmReady)
        #expect(health.visionReady == true)
        #expect(health.llmBackend == "mlx_vlm")

        // 3. Vision user prompt grounding
        let prompt = FastBrainOrchestrator.buildVisionUserPrompt(
            userText: "帮我看看这个报错",
            question: "确认弹窗里的错误码",
            appName: "Xcode",
            windowTitle: "VoiceDesk",
            desktopSummary: "前台应用=Xcode"
        )
        #expect(prompt.contains("Xcode · VoiceDesk"))
        #expect(prompt.contains("确认弹窗里的错误码"))
        #expect(prompt.contains("帮我看看这个报错"))

        // 4. Screen Recording permission settings URL
        #expect(SystemPermission.screenRecording.displayName == "屏幕录制")
        #expect(SystemPermission.screenRecording.settingsURL.absoluteString.hasSuffix("Privacy_ScreenCapture"))
    }
}
