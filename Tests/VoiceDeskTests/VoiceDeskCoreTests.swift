import Foundation
import Testing
@testable import VoiceDeskCore

@Suite("Skydive Lite v0.4 Contract & Gate Tests")
struct VoiceDeskCoreTests {
    @Test("Permission guidance covers every permission and opens the exact privacy pane")
    func permissionGuidance() {
        #expect(PermissionGuidance.firstMissing(
            microphoneAuthorized: false,
            speechRecognitionAuthorized: false,
            accessibilityAuthorized: false
        ) == .microphone)
        #expect(PermissionGuidance.firstMissing(
            microphoneAuthorized: true,
            speechRecognitionAuthorized: false,
            accessibilityAuthorized: false
        ) == .speechRecognition)
        #expect(PermissionGuidance.firstMissing(
            microphoneAuthorized: true,
            speechRecognitionAuthorized: true,
            accessibilityAuthorized: false
        ) == .accessibility)
        #expect(PermissionGuidance.firstMissing(
            microphoneAuthorized: true,
            speechRecognitionAuthorized: true,
            accessibilityAuthorized: true
        ) == nil)

        #expect(SystemPermission.microphone.settingsURL.absoluteString.hasSuffix("Privacy_Microphone"))
        #expect(SystemPermission.speechRecognition.settingsURL.absoluteString.hasSuffix("Privacy_Speech"))
        #expect(SystemPermission.accessibility.settingsURL.absoluteString.hasSuffix("Privacy_Accessibility"))
    }

    @Test("Tools list registers Phase 1 non-visual tools including annotate by default")
    func toolsListWithholdsInspectRegion() throws {
        let tools = try ProtocolSchema.toolsList(includeVisualInspect: false, ptcCompatible: false)
        let names = tools.compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(names == ["app_control", "observe", "act", "annotate"])

        let allTools = try ProtocolSchema.toolsList(includeVisualInspect: true, ptcCompatible: false)
        let allNames = allTools.compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(allNames == ["app_control", "observe", "act", "annotate", "inspect_region"])
    }

    @Test("All three Appendix A2 canonical examples pass validation")
    func canonicalExamplesValidate() throws {
        let example1 = try JSONValue.parse(#"""
        {"scope":"w7","rev":12,"steps":[
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"三点开会"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
        ]}
        """#)

        let example2 = try JSONValue.parse(#"""
        {"scope":"w8","rev":3,"steps":[
          {"op":"find","where":{"role":"AXTextField","placeholder":"搜索","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"Q-734"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},
          {"op":"await","target":{"role":"AXStaticText","text":"记录 Q-734"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}
        ]}
        """#)

        let example3 = try JSONValue.parse(#"""
        {"scope":"w9","rev":5,"steps":[
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"Q-842"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"submit","intent":"search"},
          {"op":"await","target":{"role":"AXStaticText","text":"记录 Q-842"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}
        ]}
        """#)

        for ex in [example1, example2, example3] {
            let result = PlanValidator.validateActArguments(ex)
            switch result {
            case .success(let plan):
                #expect(!plan.steps.isEmpty)
            case .failure(let err):
                Issue.record("Unexpected validation failure: \(err)")
            }
        }
    }

    @Test("Validator rejects forbidden shortcuts and A3/A4 violations before step 1")
    func validatorRejectsInvalidPlans() throws {
        // 1. Bare `do` at end without verify
        let bareDo = try JSONValue.parse(#"""
        {"scope":"w1","rev":1,"steps":[
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"hello"}
        ]}
        """#)
        if case .success = PlanValidator.validateActArguments(bareDo) {
            Issue.record("Expected bare do to fail")
        }

        // 2. `do` without immediate `find -> assert_unique`
        let missingUnique = try JSONValue.parse(#"""
        {"scope":"w1","rev":1,"steps":[
          {"op":"find","where":{"role":"AXTextArea","editable":true}},
          {"op":"do","action":"fill","text":"hello"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
        ]}
        """#)
        if case .success = PlanValidator.validateActArguments(missingUnique) {
            Issue.record("Expected missing assert_unique to fail")
        }

        // 3. A4 violation: `submit(search)` without prior `fill -> verify` in same plan
        let submitExistingContent = try JSONValue.parse(#"""
        {"scope":"w9","rev":5,"steps":[
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"submit","intent":"search"},
          {"op":"await","target":{"role":"AXStaticText","text":"记录 Q-842"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}
        ]}
        """#)
        if case .success = PlanValidator.validateActArguments(submitExistingContent) {
            Issue.record("Expected submit without prior fill->verify to fail")
        }

        // 4. A4 violation: `submit(search)` reusing old binding without re-`find -> assert_unique`
        let submitWithoutRefind = try JSONValue.parse(#"""
        {"scope":"w9","rev":5,"steps":[
          {"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"fill","text":"Q-842"},
          {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},
          {"op":"do","action":"submit","intent":"search"},
          {"op":"await","target":{"role":"AXStaticText","text":"记录 Q-842"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}
        ]}
        """#)
        if case .success = PlanValidator.validateActArguments(submitWithoutRefind) {
            Issue.record("Expected submit without re-find to fail")
        }

        // 5. Keystroke smuggling attempt (`action: "press_enter"`)
        let rawEnterAttempt = try JSONValue.parse(#"""
        {"scope":"w9","rev":5,"steps":[
          {"op":"find","where":{"role":"AXTextField","editable":true}},
          {"op":"assert_unique"},
          {"op":"do","action":"press_enter"},
          {"op":"await","target":{"role":"AXStaticText","text":"ok"},"check":{"attr":"exists","eq":true}}
        ]}
        """#)
        if case .success = PlanValidator.validateActArguments(rawEnterAttempt) {
            Issue.record("Expected raw key action to fail")
        }
    }

    @Test("Dual-Esc and out-of-band control channel close gate under 50ms and enforce single-dispatch search ledger")
    func gateAndSearchIdempotency() throws {
        let gate = CancellationGate()
        let gen = gate.grantLease(TaskLease(
            taskId: "task-a4",
            sessionId: "sess-alpha",
            taskGeneration: gate.currentGeneration(),
            allowedWindowIds: [101],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: true,
            ttlMs: 10_000
        ))

        // First search dispatch succeeds
        let first = gate.acquireDispatchSlot(
            expectedGeneration: gen,
            windowId: 101,
            stepNumber: 7,
            requiresWrite: true,
            searchIdempotencyKey: "w9|search_box"
        )
        switch first {
        case .success:
            gate.completeInFlightStep(7)
        case .failure(let code):
            Issue.record("Expected first search dispatch to succeed, got \(code)")
        }

        // Duplicate search dispatch for same task + generation + target is blocked (`DENIED`)
        let duplicate = gate.acquireDispatchSlot(
            expectedGeneration: gen,
            windowId: 101,
            stepNumber: 8,
            requiresWrite: true,
            searchIdempotencyKey: "w9|search_box"
        )
        #expect(duplicate == .failure(.denied))

        // Dual-Esc closes gate in < 50 ms and blocks any further dispatch with `CANCELLED`
        let esc = DualEscDetector(gate: gate, maxIntervalMs: 400)
        let t0 = DispatchTime.now().uptimeNanoseconds
        _ = esc.recordEscPress(at: t0)
        let res = esc.recordEscPress(at: DispatchTime.now().uptimeNanoseconds)
        #expect(res.triggered)
        let closeMs = Double(res.closeLatencyNs ?? 0) / 1_000_000.0
        #expect(closeMs < 50.0)

        let postCancel = gate.acquireDispatchSlot(
            expectedGeneration: gen,
            windowId: 101,
            stepNumber: 9,
            requiresWrite: false
        )
        #expect(postCancel == .failure(.cancelled))
    }

    @Test("Local stop phrase matcher and self-correction resolver preserve strict negatives")
    func stopMatcherAndSelfCorrection() {
        for cmd in ["停", "停止", "停下", "马上停", "立刻停止"] {
            #expect(LocalStopPhraseMatcher.isStopCommand(cmd), "Expected '\(cmd)' to trigger local stop")
        }
        for neg in [
            "去附近停车场看看",
            "中间不要停顿直接写完",
            "把停车费用填进去",
            "查询昨晚停电通知",
            "股票停牌公告记录",
            "列车停靠第三站台"
        ] {
            #expect(!LocalStopPhraseMatcher.isStopCommand(neg), "Expected '\(neg)' NOT to false-stop")
        }

        let corrected = SpeechEngine.resolveSelfCorrection("搜索张三，不对，搜索张珊")
        #expect(corrected == "搜索张珊")
        #expect(!corrected.contains("张三"))
    }

    @Test("DSH model-state decoding preserves providers, current route, default route and auxiliary route")
    func modelStateDecoding() throws {
        let value = try JSONValue.parse(#"""
        {
          "ok": true,
          "sessionId": "s-current",
          "current": {"provider":"deepseek-account","model":"k3.1-mini"},
          "default": {"provider":"deepseek-account","model":"k3.1-pro","reasoningEffort":"high"},
          "auxiliary": {"provider":"kimi-coding","model":"kimi-k3.2-flash","reasoningEffort":"high"},
          "groups": [{
            "id":"deepseek-account",
            "name":"DeepSeek Account",
            "models":[
              {"id":"k3.1-pro","name":"K3.1 Pro"},
              {"id":"k3.1-mini","name":"K3.1 Mini"}
            ]
          }],
          "failures": []
        }
        """#)
        let state = try HostBridgeClient.decodeModelState(try #require(value.objectValue))

        #expect(state.sessionId == "s-current")
        #expect(state.current == BridgeModelSelection(provider: "deepseek-account", model: "k3.1-mini"))
        #expect(state.defaultSelection == BridgeModelSelection(
            provider: "deepseek-account",
            model: "k3.1-pro",
            reasoningEffort: "high"
        ))
        #expect(state.auxiliarySelection == BridgeModelSelection(
            provider: "kimi-coding",
            model: "kimi-k3.2-flash",
            reasoningEffort: "high"
        ))
        #expect(state.preferredVoiceModel == state.auxiliarySelection)
        #expect(state.providers.count == 1)
        #expect(state.providers[0].models.map(\.id) == ["deepseek-account/k3.1-pro", "deepseek-account/k3.1-mini"])

        // When auxiliary is null or omitted, preferredVoiceModel falls back to defaultSelection.
        let noAuxValue = try JSONValue.parse(#"""
        {
          "ok": true,
          "sessionId": "s-current",
          "current": {"provider":"deepseek-account","model":"k3.1-pro","reasoningEffort":"high"},
          "default": {"provider":"deepseek-account","model":"k3.1-pro","reasoningEffort":"high"},
          "auxiliary": null,
          "groups": [],
          "failures": []
        }
        """#)
        let noAuxState = try HostBridgeClient.decodeModelState(try #require(noAuxValue.objectValue))
        #expect(noAuxState.auxiliarySelection == nil)
        #expect(noAuxState.preferredVoiceModel == noAuxState.defaultSelection)
    }

    @Test("DSH model-selection decoding retains default and auxiliary routes")
    func modelSelectionResultDecoding() throws {
        let value = try JSONValue.parse(#"""
        {
          "ok": true,
          "sessionId": "s-current",
          "selected": {"provider":"deepseek-account","model":"k3.1-pro","reasoningEffort":"high"},
          "default": {"provider":"deepseek-account","model":"k3.1-pro","reasoningEffort":"high"},
          "auxiliary": {"provider":"kimi-coding","model":"kimi-k3.2-flash","reasoningEffort":"low"}
        }
        """#)
        let result = try HostBridgeClient.decodeModelSelectionResult(try #require(value.objectValue))

        #expect(result.selected == result.defaultSelection)
        #expect(result.selected.reasoningEffort == "high")
        #expect(result.auxiliarySelection == BridgeModelSelection(
            provider: "kimi-coding",
            model: "kimi-k3.2-flash",
            reasoningEffort: "low"
        ))
    }

    @Test("Session state decoding distinguishes running, queued and input-required sessions")
    func sessionStateDecoding() throws {
        let busyValue = try JSONValue.parse(#"""
        {
          "ok": true, "sessionId": "s1", "cursor": 42,
          "active": true, "running": true, "queueCount": 1, "pendingInput": ["question"]
        }
        """#)
        let busy = try HostBridgeClient.decodeSessionState(try #require(busyValue.objectValue))
        #expect(busy.isBusy)
        #expect(busy.needsInput)
        #expect(busy.cursor == 42)

        let idleValue = try JSONValue.parse(#"""
        {
          "ok": true, "sessionId": "s1", "cursor": 50,
          "active": true, "running": false, "queueCount": 0, "pendingInput": []
        }
        """#)
        let idle = try HostBridgeClient.decodeSessionState(try #require(idleValue.objectValue))
        #expect(!idle.isBusy)
        #expect(!idle.needsInput)
    }
}
