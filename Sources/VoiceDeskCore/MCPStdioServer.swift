import Foundation
import os

public struct MCPServerOptions: Sendable {
    public let ptcCompatibleSchema: Bool
    public let includeVisualInspect: Bool
    public let enableSimulationScope: Bool

    public init(
        ptcCompatibleSchema: Bool = false,
        includeVisualInspect: Bool = false,
        enableSimulationScope: Bool = false
    ) {
        self.ptcCompatibleSchema = ptcCompatibleSchema
        self.includeVisualInspect = includeVisualInspect
        self.enableSimulationScope = enableSimulationScope
    }
}

/// Zero-side-effect stdio JSON-RPC 2.0 MCP server implementing Appendix A2/A3/A4/C2.
/// - Does NOT open microphone, capture screen, or trigger permission dialogs on probe/discovery.
/// - Writes strictly JSON-RPC frames to stdout; redacted diagnostics only to stderr.
/// - Responds to both MCP `notifications/cancelled` and out-of-band `LocalControlServer` / `CancellationGate`.
public final class MCPStdioServer: Sendable {
    private let gate: CancellationGate
    private let options: MCPServerOptions
    private let writeLock = NSLock()
    private let inFlightRequests = OSAllocatedUnfairLock<[String: @Sendable () -> Void]>(initialState: [:])
    private let selectedScopes = OSAllocatedUnfairLock<[String: (windowId: Int, rev: Int)]>(initialState: [:])

    private static let supportedProtocolVersions: [String] = [
        "2026-07-28",
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05"
    ]

    public init(gate: CancellationGate, options: MCPServerOptions = MCPServerOptions()) {
        self.gate = gate
        self.options = options
    }

    /// Runs the blocking stdin JSON-RPC loop until EOF.
    public func runStdioLoop() {
        setvbuf(stdout, nil, _IOLBF, 0)
        logStderr("mcp-stdio started pid=\(getpid()) ptcSchema=\(options.ptcCompatibleSchema)")

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            handleRawLine(trimmed)
        }
        // Stdin EOF: trip cancellation gate immediately so no lingering work dispatches after DSH disconnects.
        _ = gate.trip(reason: .controlChannelDisconnected)
        logStderr("mcp-stdio exiting on stdin EOF pid=\(getpid())")
    }

    /// Processes a single JSON-RPC line; exposed for deterministic unit and integration testing.
    public func handleRawLine(_ line: String, respond: (@Sendable (String) -> Void)? = nil) {
        let sendLine = respond ?? { [weak self] payload in
            self?.writeStdoutLine(payload)
        }

        let root: JSONValue
        do {
            root = try JSONValue.parse(line)
        } catch {
            let errFrame: JSONValue = .object([
                "jsonrpc": .string("2.0"),
                "id": .null,
                "error": .object([
                    "code": .int(-32700),
                    "message": .string("Parse error")
                ])
            ])
            if let str = try? errFrame.encodeString() { sendLine(str) }
            return
        }

        guard let obj = root.objectValue,
              obj["jsonrpc"]?.stringValue == "2.0",
              let method = obj["method"]?.stringValue else {
            let idVal = root.objectValue?["id"] ?? .null
            sendError(id: idVal, code: -32600, message: "Invalid JSON-RPC 2.0 request", sendLine: sendLine)
            return
        }

        let idVal = obj["id"]
        let params = obj["params"]

        // Notifications have no `id`
        if idVal == nil {
            handleNotification(method: method, params: params)
            return
        }
        let reqId = idVal!

        switch method {
        case "initialize":
            let clientVersion = params?.objectValue?["protocolVersion"]?.stringValue ?? "2025-06-18"
            let negotiated = Self.supportedProtocolVersions.contains(clientVersion) ? clientVersion : "2025-06-18"
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiated),
                "capabilities": .object([
                    "tools": .object([
                        "listChanged": .bool(false)
                    ])
                ]),
                "serverInfo": .object([
                    "name": .string("skydive-lite-voicedesk"),
                    "version": .string("0.4.0-phase0")
                ])
            ])
            sendResult(id: reqId, result: result, sendLine: sendLine)

        case "ping":
            sendResult(id: reqId, result: .object([:]), sendLine: sendLine)

        case "tools/list":
            do {
                let tools = try ProtocolSchema.toolsList(
                    includeVisualInspect: options.includeVisualInspect,
                    ptcCompatible: options.ptcCompatibleSchema
                )
                sendResult(id: reqId, result: .object(["tools": .array(tools)]), sendLine: sendLine)
            } catch {
                sendError(id: reqId, code: -32603, message: "Failed to build tools/list", sendLine: sendLine)
            }

        case "tools/call":
            // Execute asynchronously on a worker queue so stdin remains non-blocking and can process
            // `notifications/cancelled` while a tool call is awaiting!
            let idKey = requestIdKey(reqId)
            let serverRef = self
            DispatchQueue.global(qos: .userInitiated).async { @Sendable in
                serverRef.executeToolCall(reqId: reqId, idKey: idKey, params: params, sendLine: sendLine)
            }

        default:
            sendError(id: reqId, code: -32601, message: "Method not found: \(method)", sendLine: sendLine)
        }
    }

    private func handleNotification(method: String, params: JSONValue?) {
        switch method {
        case "notifications/initialized":
            break
        case "notifications/cancelled":
            if let cancelledId = params?.objectValue?["requestId"] {
                let key = requestIdKey(cancelledId)
                let cancelHandler = inFlightRequests.withLock { $0.removeValue(forKey: key) }
                cancelHandler?()
                logStderr("mcp-stdio cancelled requestId=\(key)")
            }
        default:
            break
        }
    }

    private func executeToolCall(
        reqId: JSONValue,
        idKey: String,
        params: JSONValue?,
        sendLine: @escaping @Sendable (String) -> Void
    ) {
        let requestCancelled = OSAllocatedUnfairLock(initialState: false)
        let cancelWaiters = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])

        inFlightRequests.withLock { map in
            map[idKey] = {
                requestCancelled.withLock { $0 = true }
                let waiters = cancelWaiters.withLock { list -> [@Sendable () -> Void] in
                    let copy = list
                    list.removeAll()
                    return copy
                }
                for w in waiters { w() }
            }
        }
        defer {
            _ = inFlightRequests.withLock { $0.removeValue(forKey: idKey) }
        }

        guard let pObj = params?.objectValue,
              let toolName = pObj["name"]?.stringValue else {
            sendError(id: reqId, code: -32602, message: "Missing tool name", sendLine: sendLine)
            return
        }
        let args = pObj["arguments"] ?? .object([:])

        switch toolName {
        case "app_control":
            let toolResult = handleAppControl(args: args)
            sendResult(id: reqId, result: toolResult, sendLine: sendLine)

        case "observe":
            let toolResult = handleObserve(args: args)
            sendResult(id: reqId, result: toolResult, sendLine: sendLine)

        case "act":
            let toolResult = handleAct(
                args: args,
                isRequestCancelled: { requestCancelled.withLock { $0 } },
                onRegisterRequestCancel: { cb in
                    let fireImmediately = requestCancelled.withLock { $0 }
                    if fireImmediately {
                        cb()
                    } else {
                        cancelWaiters.withLock { $0.append(cb) }
                    }
                }
            )
            sendResult(id: reqId, result: toolResult, sendLine: sendLine)

        default:
            sendToolResponse(
                id: reqId,
                isError: true,
                payload: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Unsupported or unregistered tool: \(toolName)")
                ]),
                sendLine: sendLine
            )
        }
    }

    private func handleAppControl(args: JSONValue) -> JSONValue {
        guard let obj = args.objectValue, let op = obj["op"]?.stringValue else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("app_control requires object with op='list' or op='select'")
            ]))
        }

        switch op {
        case "list":
            if obj.count != 1 {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("app_control(list) accepts no extra properties")
                ]))
            }
            let snap = gate.snapshot()
            let windows = AXProbe.listStandardWindows(limit: 16)
            var items: [JSONValue] = []
            // Only return windows explicitly authorized in the active lease (or empty when unleased, per A1.2 & A3).
            if let leaseTask = snap.activeLeaseTaskId {
                for w in windows {
                    if case .success(let lease) = checkReadWindowAuthorized(windowId: w.windowId) {
                        items.append(.object([
                            "window": .string(w.alias),
                            "owner": .string(w.ownerName),
                            "session": .string(lease.sessionId),
                            "task": .string(leaseTask)
                        ]))
                    }
                }
            }
            if options.enableSimulationScope {
                items.append(.object([
                    "window": .string("win_sim"),
                    "owner": .string("VoiceDeskIsolatedFixture")
                ]))
            }
            return makeMCPToolJSON(isError: false, value: .object([
                "windows": .array(items),
                "ax_trusted": .bool(AXProbe.isAccessibilityTrusted())
            ]))

        case "select":
            guard obj.count == 2,
                  let winAlias = obj["window"]?.stringValue,
                  !winAlias.isEmpty,
                  winAlias.count <= 64 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("app_control(select) requires window (1..64 chars)")
                ]))
            }
            if options.enableSimulationScope && winAlias == "win_sim" {
                let scopeId = "w_sim_1"
                selectedScopes.withLock { $0[scopeId] = (windowId: -999, rev: 1) }
                return makeMCPToolJSON(isError: false, value: .object([
                    "scope": .string(scopeId),
                    "rev": .int(1)
                ]))
            }
            guard winAlias.hasPrefix("win_"),
                  let winId = Int(winAlias.dropFirst(4)),
                  case .success = checkReadWindowAuthorized(windowId: winId) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Window '\(winAlias)' is not authorized for the current bound session")
                ]))
            }
            let scopeId = "w_\(UUID().uuidString.prefix(8))"
            selectedScopes.withLock { $0[scopeId] = (windowId: winId, rev: 1) }
            return makeMCPToolJSON(isError: false, value: .object([
                "scope": .string(scopeId),
                "rev": .int(1)
            ]))

        default:
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("app_control op must be 'list' or 'select'")
            ]))
        }
    }

    private func handleObserve(args: JSONValue) -> JSONValue {
        guard let obj = args.objectValue,
              let scope = obj["scope"]?.stringValue, !scope.isEmpty, scope.count <= 64,
              let query = obj["query"]?.stringValue, !query.isEmpty, query.count <= 100 else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("observe requires valid scope and query")
            ]))
        }
        let allowed: Set<String> = ["scope", "query", "since"]
        for k in obj.keys where !allowed.contains(k) {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("unexpected property '\(k)' in observe")
            ]))
        }
        if let sinceRaw = obj["since"], (sinceRaw.intValue ?? 0) < 1 {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("since must be integer >= 1")
            ]))
        }

        guard let bound = selectedScopes.withLock({ $0[scope] }) else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.staleScope.rawValue),
                "message": .string("Unknown or expired scope handle")
            ]))
        }
        if bound.windowId == -999 && options.enableSimulationScope {
            return makeMCPToolJSON(isError: false, value: .object([
                "rev": .int(bound.rev),
                "items": .array([
                    .object([
                        "role": .string("AXTextArea"),
                        "editable": .bool(true),
                        "enabled": .bool(true),
                        "query": .string(query)
                    ])
                ])
            ]))
        }
        guard AXProbe.isAccessibilityTrusted() else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("Accessibility permission is not granted")
            ]))
        }
        return makeMCPToolJSON(isError: false, value: .object([
            "rev": .int(bound.rev),
            "items": .array([])
        ]))
    }

    private func handleAct(
        args: JSONValue,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        onRegisterRequestCancel: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) -> JSONValue {
        // 1. Validate complete plan BEFORE touching any state or dispatching any step (Appendix A3/A4).
        let plan: ValidatedActPlan
        switch PlanValidator.validateActArguments(args) {
        case .success(let validated):
            plan = validated
        case .failure(let err):
            let report = PlanExecutionReport(
                status: .blocked,
                rev: args.objectValue?["rev"]?.intValue ?? 0,
                completed: 0,
                failedStep: err.stepIndex ?? 1,
                code: err.code,
                effect: .none,
                detail: err.reason
            )
            return encodeReportToolJSON(report, isError: true)
        }

        let entryGen = gate.currentGeneration()
        let snap = gate.snapshot()

        // 2. Simulation scope (`w_sim_1`) for 0B deterministic handshake, cancellation, and lease tests:
        if options.enableSimulationScope && plan.scope == "w_sim_1" {
            return executeSimulatedPlan(
                plan: plan,
                entryGen: entryGen,
                isRequestCancelled: isRequestCancelled,
                onRegisterRequestCancel: onRegisterRequestCancel
            )
        }

        // 3. Real window execution: strictly forbid write unless trusted Host Bridge lease is active & bound (A1.2 & C1).
        guard snap.isDispatchOpen, snap.activeLeaseSessionId != nil else {
            let report = PlanExecutionReport(
                status: .blocked,
                rev: plan.rev,
                completed: 0,
                failedStep: 1,
                code: snap.lastStopReason != nil ? .cancelled : .denied,
                effect: .none,
                detail: "No active session-bound task lease; refusing unverified MCP execution"
            )
            return encodeReportToolJSON(report, isError: true)
        }

        guard let bound = selectedScopes.withLock({ $0[plan.scope] }) else {
            let report = PlanExecutionReport(
                status: .blocked,
                rev: plan.rev,
                completed: 0,
                failedStep: 1,
                code: .staleScope,
                effect: .none,
                detail: "Scope handle expired or not selected"
            )
            return encodeReportToolJSON(report, isError: true)
        }
        guard bound.rev == plan.rev else {
            let report = PlanExecutionReport(
                status: .blocked,
                rev: bound.rev,
                completed: 0,
                failedStep: 1,
                code: .staleScope,
                effect: .none,
                detail: "Snapshot rev mismatch"
            )
            return encodeReportToolJSON(report, isError: true)
        }

        // Phase 0B safety gate: before Phase 0C/0D isolated window adapter is explicitly leased, refuse writes cleanly.
        let report = PlanExecutionReport(
            status: .blocked,
            rev: bound.rev,
            completed: 0,
            failedStep: 1,
            code: .insufficientEvidence,
            effect: .none,
            detail: "Phase 0B safety fence: real-window write disabled until session binding and isolated target window are verified"
        )
        return encodeReportToolJSON(report, isError: true)
    }

    private func executeSimulatedPlan(
        plan: ValidatedActPlan,
        entryGen: UInt64,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        onRegisterRequestCancel: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) -> JSONValue {
        var completed = 0
        var currentRev = plan.rev
        var effect: EffectState = .none
        var lastDispatched: Int?

        for (idx, step) in plan.steps.enumerated() {
            let stepNo = idx + 1
            if isRequestCancelled() || gate.currentGeneration() != entryGen || !gate.snapshot().isDispatchOpen {
                let g = gate.snapshot()
                let report = PlanExecutionReport(
                    status: .cancelled,
                    rev: currentRev,
                    completed: completed,
                    failedStep: stepNo,
                    code: .cancelled,
                    effect: effect,
                    lastDispatchedStep: lastDispatched ?? g.lastDispatchedStep,
                    inFlightStep: g.inFlightStep,
                    detail: "Cancelled before step \(stepNo)"
                )
                return encodeReportToolJSON(report, isError: true)
            }

            switch step {
            case .find, .assertUnique:
                completed = stepNo

            case .doOpen, .doFill, .doSubmitSearch:
                let isSearch: Bool
                if case .doSubmitSearch = step { isSearch = true } else { isSearch = false }
                let acquire = gate.acquireDispatchSlot(
                    expectedGeneration: entryGen,
                    windowId: -999,
                    stepNumber: stepNo,
                    requiresWrite: true,
                    searchIdempotencyKey: isSearch ? "\(plan.scope)|search_field" : nil
                )
                switch acquire {
                case .failure(let errCode):
                    let status: PlanExecutionStatus = (errCode == .cancelled) ? .cancelled : .blocked
                    let report = PlanExecutionReport(
                        status: status,
                        rev: currentRev,
                        completed: completed,
                        failedStep: stepNo,
                        code: errCode,
                        effect: effect,
                        lastDispatchedStep: lastDispatched
                    )
                    return encodeReportToolJSON(report, isError: true)
                case .success:
                    lastDispatched = stepNo
                    effect = .unknown
                    gate.completeInFlightStep(stepNo)
                    currentRev += 1
                    completed = stepNo
                }

            case .verifyCondition:
                if effect == .unknown { effect = .verified }
                completed = stepNo

            case .awaitCondition(_, _, let timeoutMs):
                // Wait up to min(timeoutMs, 1500) in simulation so 0B can test mid-await cancellation latency!
                let sem = DispatchSemaphore(value: 0)
                let wokeOnce = OSAllocatedUnfairLock(initialState: false)
                let wake: @Sendable () -> Void = {
                    let shouldSignal = wokeOnce.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldSignal { sem.signal() }
                }
                let waiterToken = gate.registerWaiter(expectedGeneration: entryGen, onCancel: wake)
                onRegisterRequestCancel(wake)
                let waitResult = sem.wait(timeout: .now() + .milliseconds(min(timeoutMs, 600)))
                if let waiterToken {
                    gate.unregisterWaiter(waiterToken)
                }

                if waitResult == .success || isRequestCancelled() || gate.currentGeneration() != entryGen || !gate.snapshot().isDispatchOpen {
                    let report = PlanExecutionReport(
                        status: .cancelled,
                        rev: currentRev,
                        completed: completed,
                        failedStep: stepNo,
                        code: .cancelled,
                        effect: effect,
                        lastDispatchedStep: lastDispatched,
                        inFlightStep: nil,
                        detail: "Interrupted during await at step \(stepNo)"
                    )
                    return encodeReportToolJSON(report, isError: true)
                }
                if effect == .unknown { effect = .verified }
                completed = stepNo
            }
        }

        let report = PlanExecutionReport(
            status: .completed,
            rev: currentRev,
            completed: completed,
            failedStep: nil,
            code: nil,
            effect: effect,
            lastDispatchedStep: lastDispatched
        )
        return encodeReportToolJSON(report, isError: false)
    }

    private func checkReadWindowAuthorized(windowId: Int) -> Result<TaskLease, ExecutionErrorCode> {
        let snap = gate.snapshot()
        guard snap.isDispatchOpen, let sessionId = snap.activeLeaseSessionId, let taskId = snap.activeLeaseTaskId else {
            return .failure(.denied)
        }
        return .success(TaskLease(
            taskId: taskId,
            sessionId: sessionId,
            taskGeneration: snap.generation,
            allowedWindowIds: [windowId],
            allowIsolatedWrite: false,
            allowIsolatedSearchSubmit: false,
            ttlMs: 1000
        ))
    }

    private func encodeReportToolJSON(_ report: PlanExecutionReport, isError: Bool) -> JSONValue {
        if let data = try? JSONEncoder().encode(report),
           let jsonVal = try? JSONDecoder().decode(JSONValue.self, from: data) {
            return makeMCPToolJSON(isError: isError, value: jsonVal)
        }
        return makeMCPToolJSON(isError: true, value: .object([
            "status": .string(report.status.rawValue),
            "effect": .string(report.effect.rawValue)
        ]))
    }

    private func makeMCPToolJSON(isError: Bool, value: JSONValue) -> JSONValue {
        let text = (try? value.encodeString()) ?? "{}"
        return .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text)
                ])
            ]),
            "isError": .bool(isError)
        ])
    }

    private func sendToolResponse(
        id: JSONValue,
        isError: Bool,
        payload: JSONValue,
        sendLine: @escaping @Sendable (String) -> Void
    ) {
        sendResult(id: id, result: makeMCPToolJSON(isError: isError, value: payload), sendLine: sendLine)
    }

    private func sendResult(id: JSONValue, result: JSONValue, sendLine: @escaping @Sendable (String) -> Void) {
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ])
        if let encoded = try? frame.encodeString(sortedKeys: false) {
            sendLine(encoded)
        }
    }

    private func sendError(id: JSONValue, code: Int, message: String, sendLine: @escaping @Sendable (String) -> Void) {
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ])
        if let encoded = try? frame.encodeString(sortedKeys: false) {
            sendLine(encoded)
        }
    }

    private func writeStdoutLine(_ line: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        if let data = (line + "\n").data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private func logStderr(_ msg: String) {
        if let data = ("[skydive-mcp] " + msg + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private func requestIdKey(_ id: JSONValue) -> String {
        switch id {
        case .string(let s): return "s:\(s)"
        case .int(let i): return "i:\(i)"
        default: return (try? id.encodeString()) ?? "null"
        }
    }
}
