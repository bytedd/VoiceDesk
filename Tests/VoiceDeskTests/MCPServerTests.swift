import Foundation
import Testing
@testable import VoiceDeskCore

/// Thread-safe collector for asynchronous `handleRawLine` responses with bounded waits.
private final class MCPResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
        semaphore.signal()
    }

    func waitFirst(timeout: DispatchTimeInterval) -> String? {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return lines.first
    }
}

@Suite("MCPStdioServer 协议、Schema、租约与本地控制通道测试")
struct MCPServerTests {
    private struct ToolReply {
        let isError: Bool
        let payload: JSONValue
        let text: String
    }

    private func sendRequest(
        server: MCPStdioServer,
        id: Int,
        method: String,
        params: JSONValue? = nil,
        timeoutSeconds: Double = 5.0
    ) throws -> JSONValue {
        var obj: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .int(id),
            "method": .string(method)
        ]
        if let params { obj["params"] = params }
        let line = try JSONValue.object(obj).encodeString()
        let box = MCPResponseBox()
        server.handleRawLine(line) { response in
            box.append(response)
        }
        let raw = try #require(
            box.waitFirst(timeout: .milliseconds(Int(timeoutSeconds * 1000))),
            "Timed out waiting for MCP response for \(method) id=\(id)"
        )
        return try JSONValue.parse(raw)
    }

    private func callTool(
        server: MCPStdioServer,
        id: Int,
        name: String,
        arguments: JSONValue
    ) throws -> ToolReply {
        let frame = try sendRequest(
            server: server,
            id: id,
            method: "tools/call",
            params: .object([
                "name": .string(name),
                "arguments": arguments
            ])
        )
        #expect(frame.objectValue?["error"] == nil)
        let result = try #require(frame.objectValue?["result"]?.objectValue)
        let isError = result["isError"]?.boolValue ?? false
        let text = try #require(result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let payload = try JSONValue.parse(text)
        return ToolReply(isError: isError, payload: payload, text: text)
    }

    @Test("initialize、ping、tools/list 默认与 PTC 模式均暴露 4 个基础工具（含 annotate）且根 schema 为 object")
    func initializePingAndToolsListModes() throws {
        for ptc in [false, true] {
            let gate = CancellationGate()
            let store = ScopeStore()
            let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: []))
            let options = MCPServerOptions(
                ptcCompatibleSchema: ptc,
                includeVisualInspect: false,
                enableSimulationScope: false
            )
            let server = MCPStdioServer(
                gate: gate,
                options: options,
                scopeStore: store,
                backend: fake,
                windowLookup: { _ in nil }
            )

            let initFrame = try sendRequest(
                server: server,
                id: 1,
                method: "initialize",
                params: .object(["protocolVersion": .string("2025-06-18")])
            )
            let initResult = try #require(initFrame.objectValue?["result"]?.objectValue)
            #expect(initResult["protocolVersion"]?.stringValue == "2025-06-18")
            #expect(initResult["serverInfo"]?.objectValue?["name"]?.stringValue == "skydive-lite-voicedesk")
            #expect(initResult["capabilities"]?.objectValue?["tools"] != nil)

            let pingFrame = try sendRequest(server: server, id: 2, method: "ping")
            let pingResult = try #require(pingFrame.objectValue?["result"]?.objectValue)
            #expect(pingResult.isEmpty)

            let toolsFrame = try sendRequest(server: server, id: 3, method: "tools/list")
            let tools = try #require(toolsFrame.objectValue?["result"]?.objectValue?["tools"]?.arrayValue)
            let names = tools.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names == ["app_control", "observe", "act", "annotate"])
            #expect(!names.contains("inspect_region"))
            for tool in tools {
                #expect(tool.objectValue?["inputSchema"]?.objectValue?["type"]?.stringValue == "object")
            }
        }
    }

    @Test("PTC Schema 子集合法性纯函数检查（type/oneOf 互斥、const 必有 type、关键字白名单）")
    func ptcSchemaSubsetPureCheck() throws {
        let tools = try ProtocolSchema.toolsList(includeVisualInspect: false, ptcCompatible: true)
        #expect(tools.count == 4)

        let allowedKeywords: Set<String> = [
            "type", "oneOf", "properties", "required", "additionalProperties",
            "items", "enum", "const", "description", "title", "default", "examples"
        ]

        func collectViolations(in node: JSONValue, path: String, into violations: inout [String]) {
            guard case .object(let obj) = node else {
                violations.append("Non-object schema node at \(path)")
                return
            }
            for key in obj.keys where !allowedKeywords.contains(key) {
                violations.append("Unsupported PTC schema keyword '\(key)' at \(path)")
            }
            if obj["type"] != nil && obj["oneOf"] != nil {
                violations.append("Both 'type' and 'oneOf' present at \(path)")
            }
            if obj["const"] != nil && obj["type"] == nil {
                violations.append("'const' without same-node 'type' at \(path)")
            }
            if let properties = obj["properties"]?.objectValue {
                for (propName, propSchema) in properties {
                    collectViolations(in: propSchema, path: "\(path).properties.\(propName)", into: &violations)
                }
            }
            if let items = obj["items"] {
                collectViolations(in: items, path: "\(path).items", into: &violations)
            }
            if let oneOf = obj["oneOf"]?.arrayValue {
                for (idx, branch) in oneOf.enumerated() {
                    collectViolations(in: branch, path: "\(path).oneOf[\(idx)]", into: &violations)
                }
            }
        }

        for tool in tools {
            let obj = try #require(tool.objectValue)
            let name = try #require(obj["name"]?.stringValue)
            let schema = try #require(obj["inputSchema"])
            #expect(schema.objectValue?["type"]?.stringValue == "object")
            var violations: [String] = []
            collectViolations(in: schema, path: name, into: &violations)
            #expect(violations.isEmpty, "PTC schema violations for \(name): \(violations)")
        }
    }

    @Test("真实窗口租约白名单在 MCP 层强制生效（select、list、act、未知 scope observe）")
    func windowWhitelistEnforcedAtMCPBoundary() throws {
        let gate = CancellationGate()
        let store = ScopeStore()
        let field = PlanTestSupport.textFieldNode(handle: "mcp_field", role: "AXTextArea")
        let fake = FakeAXBackend(root: PlanTestSupport.windowRoot(children: [field]))
        let options = MCPServerOptions(
            ptcCompatibleSchema: false,
            includeVisualInspect: false,
            enableSimulationScope: false
        )
        let server = MCPStdioServer(
            gate: gate,
            options: options,
            scopeStore: store,
            backend: fake,
            windowLookup: { winId in
                winId == 501 ? (pid: 1234, box: nil) : nil
            }
        )

        // 1. No lease granted -> select denied.
        let noLeaseSelect = try callTool(
            server: server, id: 101, name: "app_control",
            arguments: .object(["op": .string("select"), "window": .string("win_501")])
        )
        #expect(noLeaseSelect.isError)
        #expect(noLeaseSelect.text.contains("DENIED"))

        // 2. Lease whitelist excludes 501 -> select still DENIED, list returns empty windows.
        // Use a negative sentinel window id that can never match a real CGWindowNumber on screen.
        _ = PlanTestSupport.grantLease(gate: gate, windowIds: [-424_242], allowWrite: true, allowSearchSubmit: false)
        let otherLeaseSelect = try callTool(
            server: server, id: 102, name: "app_control",
            arguments: .object(["op": .string("select"), "window": .string("win_501")])
        )
        #expect(otherLeaseSelect.isError)
        #expect(otherLeaseSelect.text.contains("DENIED"))

        let listReply = try callTool(
            server: server, id: 103, name: "app_control",
            arguments: .object(["op": .string("list")])
        )
        #expect(!listReply.isError)
        let windows = try #require(listReply.payload.objectValue?["windows"]?.arrayValue)
        #expect(windows.isEmpty)

        // 3. Lease whitelist includes 501 and write enabled -> select succeeds, act runs on fake backend.
        _ = PlanTestSupport.grantLease(gate: gate, windowIds: [501], allowWrite: true, allowSearchSubmit: false)
        let allowedSelect = try callTool(
            server: server, id: 104, name: "app_control",
            arguments: .object(["op": .string("select"), "window": .string("win_501")])
        )
        #expect(!allowedSelect.isError)
        let scopeId = try #require(allowedSelect.payload.objectValue?["scope"]?.stringValue)
        let rev = try #require(allowedSelect.payload.objectValue?["rev"]?.intValue)
        #expect(rev == 1)

        let actArgs = try JSONValue.parse("""
        {
          "scope": "\(scopeId)",
          "rev": \(rev),
          "steps": [
            {"op":"find","where":{"role":"AXTextArea","editable":true}},
            {"op":"assert_unique"},
            {"op":"do","action":"fill","text":"MCP 写入验证"},
            {"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}
          ]
        }
        """)
        let actReply = try callTool(server: server, id: 105, name: "act", arguments: actArgs)
        #expect(!actReply.isError, "Unexpected act error: \(actReply.text)")
        #expect(actReply.payload.objectValue?["status"]?.stringValue == "completed")
        #expect(actReply.payload.objectValue?["effect"]?.stringValue == "verified")
        #expect(fake.setValueCallCount == 1)

        // 4. Unknown scope observe -> STALE_SCOPE, never fake empty success.
        let unknownObserve = try callTool(
            server: server, id: 106, name: "observe",
            arguments: .object(["scope": .string("w_unknown"), "query": .string("*")])
        )
        #expect(unknownObserve.isError)
        #expect(unknownObserve.text.contains("STALE_SCOPE"))
    }

    @Test("本地控制通道 grant/renew/cancel/renew-after-trip 全流程")
    func localControlChannelLifecycle() throws {
        let socketPath = "/tmp/vd-mcptest-\(UUID().uuidString.prefix(8)).sock"
        let gate = CancellationGate()
        let server = LocalControlServer(socketPath: socketPath, gate: gate)
        try server.start()

        let client = LocalControlClient()
        defer {
            client.disconnect()
            server.stop()
        }

        // Connect with brief bounded retry in case listener accept scheduling lags.
        var connected = false
        var lastError: Error?
        for _ in 0..<20 {
            do {
                try client.connectSocket(at: socketPath)
                connected = true
                break
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        if !connected {
            throw try #require(lastError)
        }

        let grantReply = try client.send(ControlCommand(
            op: "grant_lease",
            taskId: "lc-task",
            sessionId: "lc-sess",
            allowedWindowIds: [501],
            allowIsolatedWrite: true,
            allowIsolatedSearchSubmit: false,
            ttlMs: 200
        ))
        #expect(grantReply.ok)
        #expect(gate.snapshot().isDispatchOpen)

        let renewReply = try client.send(ControlCommand(
            op: "renew_lease",
            taskId: "lc-task",
            sessionId: "lc-sess",
            ttlMs: 5_000
        ))
        #expect(renewReply.ok)
        #expect(gate.snapshot().isDispatchOpen)

        let cancelReply = try client.send(ControlCommand(op: "cancel", reason: .dualEsc))
        #expect(cancelReply.ok)
        #expect(!gate.snapshot().isDispatchOpen)

        let renewAfterTrip = try client.send(ControlCommand(
            op: "renew_lease",
            taskId: "lc-task",
            sessionId: "lc-sess",
            ttlMs: 10_000
        ))
        #expect(!renewAfterTrip.ok)
        #expect(!renewAfterTrip.gate.isDispatchOpen)
        #expect(!gate.snapshot().isDispatchOpen)
    }
}
