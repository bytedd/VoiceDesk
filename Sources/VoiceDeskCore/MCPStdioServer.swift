import AppKit
import CoreGraphics
import Foundation
import os

public struct MCPServerOptions: Sendable {
    public let stage: ExecutionStage
    public let ptcCompatibleSchema: Bool
    public let includeVisualInspect: Bool
    public let enableSimulationScope: Bool

    public init(
        stage: ExecutionStage = .p1,
        ptcCompatibleSchema: Bool = false,
        includeVisualInspect: Bool = false,
        enableSimulationScope: Bool = false
    ) {
        self.stage = stage
        self.ptcCompatibleSchema = ptcCompatibleSchema
        self.includeVisualInspect = includeVisualInspect || (stage >= .p3)
        self.enableSimulationScope = enableSimulationScope
    }
}

/// Zero-side-effect stdio JSON-RPC 2.0 MCP server implementing Skydive Lite V2.2 (Execution Contract v0.5 · Phase 1–3).
/// - Strict capability gating (`p1_safe` / `p2_side_effect` / `p3_vision`): unenabled stage features return `DENIED`.
/// - Does NOT open microphone, capture screen, or trigger permission dialogs on probe/discovery.
/// - Writes strictly JSON-RPC frames to stdout; redacted diagnostics only to stderr.
/// - Responds to both MCP `notifications/cancelled` and out-of-band `LocalControlServer` / `CancellationGate`.
public final class MCPStdioServer: Sendable {
    private let gate: CancellationGate
    private let options: MCPServerOptions
    private let scopeStore: ScopeStore
    private let visualHandleStore: VisualHandleStore
    private let overlayTracker: ExecutionOverlayTracker
    private let liveBackend: LiveAXBackend
    private let planExecutor: PlanExecutor
    private let customBackend: ExecutionBackend?
    private let ocrProvider: (@Sendable (CGImage) throws -> [OCRTextLine])?
    private let windowLookup: (@Sendable (Int) -> (pid: pid_t, box: AXElementBox?)?)?
    private let appLauncher: (@Sendable (String) -> (launched: Bool, resolvedName: String?, pid: pid_t?, windowAlias: String?))?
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

    public init(
        gate: CancellationGate,
        options: MCPServerOptions = MCPServerOptions(),
        scopeStore: ScopeStore? = nil,
        visualHandleStore: VisualHandleStore? = nil,
        overlayTracker: ExecutionOverlayTracker? = nil,
        backend: ExecutionBackend? = nil,
        confirmationLedger: SideEffectConfirmationLedger? = nil,
        ocrProvider: (@Sendable (CGImage) throws -> [OCRTextLine])? = nil,
        windowLookup: (@Sendable (Int) -> (pid: pid_t, box: AXElementBox?)?)? = nil,
        appLauncher: (@Sendable (String) -> (launched: Bool, resolvedName: String?, pid: pid_t?, windowAlias: String?))? = nil
    ) {
        self.gate = gate
        self.options = options
        let store = scopeStore ?? ScopeStore()
        let vStore = visualHandleStore ?? VisualHandleStore()
        let tracker = overlayTracker ?? ExecutionOverlayTracker()
        self.scopeStore = store
        self.visualHandleStore = vStore
        self.overlayTracker = tracker
        self.liveBackend = LiveAXBackend(scopeStore: store)
        self.customBackend = backend
        self.ocrProvider = ocrProvider
        self.windowLookup = windowLookup
        self.appLauncher = appLauncher
        self.planExecutor = PlanExecutor(
            gate: gate,
            scopeStore: store,
            backend: backend ?? self.liveBackend,
            confirmationLedger: confirmationLedger,
            visualHandleStore: vStore,
            overlayTracker: tracker,
            stage: options.stage
        )
    }

    /// Runs the blocking stdin JSON-RPC loop until EOF.
    public func runStdioLoop() {
        setvbuf(stdout, nil, _IOLBF, 0)
        logStderr("mcp-stdio started pid=\(getpid()) stage=\(options.stage.capabilityName) ptcSchema=\(options.ptcCompatibleSchema)")

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            handleRawLine(trimmed)
        }
        overlayTracker.clear()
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
                    ]),
                    "skydive": .object([
                        "stage": .string(options.stage.capabilityName),
                        "p1_safe": .bool(true),
                        "p2_side_effect": .bool(options.stage >= .p2),
                        "p3_vision": .bool(options.stage >= .p3 || options.includeVisualInspect)
                    ])
                ]),
                "serverInfo": .object([
                    "name": .string("skydive-lite-voicedesk"),
                    "version": .string("0.5.0-v2.2")
                ])
            ])
            sendResult(id: reqId, result: result, sendLine: sendLine)

        case "ping":
            sendResult(id: reqId, result: .object([:]), sendLine: sendLine)

        case "tools/list":
            do {
                let tools = try ProtocolSchema.toolsList(
                    stage: options.stage,
                    includeVisualInspect: options.includeVisualInspect,
                    ptcCompatible: options.ptcCompatibleSchema
                )
                sendResult(id: reqId, result: .object(["tools": .array(tools)]), sendLine: sendLine)
            } catch {
                sendError(id: reqId, code: -32603, message: "Failed to build tools/list", sendLine: sendLine)
            }

        case "tools/call":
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
                planId: "mcp|\(idKey)",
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

        case "inspect_region":
            let toolResult = handleInspectRegion(args: args)
            sendResult(id: reqId, result: toolResult, sendLine: sendLine)

        case "annotate":
            let toolResult = handleAnnotate(args: args)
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
            if let leaseTask = snap.activeLeaseTaskId {
                for w in windows {
                    if case .success(let lease) = gate.authorizeRead(windowId: w.windowId) {
                        items.append(.object([
                            "window": .string(w.alias),
                            "owner": .string(w.ownerName),
                            "pid": .int(Int(w.ownerPid)),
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
            let allowedKeys: Set<String> = ["op", "window", "access"]
            for k in obj.keys where !allowedKeys.contains(k) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("unexpected property '\(k)' in app_control(select)")
                ]))
            }
            guard let winAlias = obj["window"]?.stringValue,
                  !winAlias.isEmpty,
                  winAlias.count <= 64 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("app_control(select) requires window (1..64 chars)")
                ]))
            }
            let accessMode: ScopeAccessMode
            if let rawAccess = obj["access"] {
                guard let accessStr = rawAccess.stringValue,
                      let parsed = ScopeAccessMode(rawValue: accessStr) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("app_control(select) access must be 'read' or 'write'")
                    ]))
                }
                accessMode = parsed
            } else {
                accessMode = .write
            }

            if options.enableSimulationScope && winAlias == "win_sim" {
                let scopeId = "w_sim_1"
                selectedScopes.withLock { $0[scopeId] = (windowId: -999, rev: 1) }
                return makeMCPToolJSON(isError: false, value: .object([
                    "scope": .string(scopeId),
                    "rev": .int(1),
                    "access": .string(accessMode.rawValue)
                ]))
            }
            guard winAlias.hasPrefix("win_"),
                  let winId = Int(winAlias.dropFirst(4)) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("Window alias must be 'win_<id>'")
                ]))
            }
            guard case .success = gate.authorizeRead(windowId: winId) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Window '\(winAlias)' is not in the active lease window whitelist")
                ]))
            }

            let resolvedPid: pid_t
            let resolvedBox: AXElementBox?
            if let windowLookup {
                guard let found = windowLookup(winId) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.notFound.rawValue),
                        "message": .string("Window alias not found")
                    ]))
                }
                resolvedPid = found.pid
                resolvedBox = found.box
            } else {
                guard AXProbe.isAccessibilityTrusted() else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.denied.rawValue),
                        "message": .string("Accessibility permission is not granted")
                    ]))
                }
                guard let summary = AXProbe.listStandardWindows(limit: 200).first(where: { $0.windowId == winId }) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.notFound.rawValue),
                        "message": .string("Window no longer on screen")
                    ]))
                }
                resolvedPid = summary.ownerPid
                resolvedBox = liveBackend.resolveWindowElement(windowId: winId, pid: summary.ownerPid)
                guard resolvedBox != nil else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.insufficientEvidence.rawValue),
                        "message": .string("Could not resolve AX window element matching selected window id")
                    ]))
                }
            }

            let rec = scopeStore.createScope(windowId: winId, ownerPid: resolvedPid, axWindow: resolvedBox, access: accessMode)
            return makeMCPToolJSON(isError: false, value: .object([
                "scope": .string(rec.scopeId),
                "rev": .int(rec.rev),
                "access": .string(rec.access.rawValue)
            ]))

        case "focus":
            let allowedKeys: Set<String> = ["op", "window", "scope"]
            for k in obj.keys where !allowedKeys.contains(k) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("unexpected property '\(k)' in app_control(focus)")
                ]))
            }
            let targetWinId: Int
            let targetPid: pid_t
            let targetOwner: String
            if let scopeId = obj["scope"]?.stringValue, !scopeId.isEmpty {
                guard let rec = scopeStore.record(scopeId: scopeId) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.staleScope.rawValue),
                        "message": .string("Scope '\(scopeId)' expired or unknown")
                    ]))
                }
                guard case .success = gate.authorizeRead(windowId: rec.windowId) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.denied.rawValue),
                        "message": .string("Scope window is not authorized by active lease")
                    ]))
                }
                targetWinId = rec.windowId
                targetPid = rec.ownerPid
                targetOwner = (customBackend ?? liveBackend).windowOwnerName(scope: scopeId) ?? "App"
            } else if let winAlias = obj["window"]?.stringValue,
                      winAlias.hasPrefix("win_"),
                      let winId = Int(winAlias.dropFirst(4)) {
                guard case .success = gate.authorizeRead(windowId: winId) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.denied.rawValue),
                        "message": .string("Window '\(winAlias)' is not authorized by active lease")
                    ]))
                }
                if let windowLookup {
                    guard let found = windowLookup(winId) else {
                        return makeMCPToolJSON(isError: true, value: .object([
                            "code": .string(ExecutionErrorCode.notFound.rawValue),
                            "message": .string("Window '\(winAlias)' not found")
                        ]))
                    }
                    targetWinId = winId
                    targetPid = found.pid
                    targetOwner = "App"
                } else {
                    guard let summary = AXProbe.listStandardWindows(limit: 200).first(where: { $0.windowId == winId }) else {
                        return makeMCPToolJSON(isError: true, value: .object([
                            "code": .string(ExecutionErrorCode.notFound.rawValue),
                            "message": .string("Window '\(winAlias)' no longer visible")
                        ]))
                    }
                    targetWinId = winId
                    targetPid = summary.ownerPid
                    targetOwner = summary.ownerName
                }
            } else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("app_control(focus) requires 'window' ('win_<id>') or 'scope'")
                ]))
            }

            let focused = (customBackend ?? liveBackend).focusWindow(windowId: targetWinId, pid: targetPid)
            return makeMCPToolJSON(isError: !focused, value: .object([
                "focused": .bool(focused),
                "window": .string("win_\(targetWinId)"),
                "owner": .string(targetOwner),
                "pid": .int(Int(targetPid))
            ]))

        case "open_app":
            let allowedKeys: Set<String> = ["op", "app"]
            for k in obj.keys where !allowedKeys.contains(k) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("unexpected property '\(k)' in app_control(open_app)")
                ]))
            }
            guard let appQuery = obj["app"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !appQuery.isEmpty, appQuery.count <= 120 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("app_control(open_app) requires non-empty 'app' name or bundle identifier")
                ]))
            }
            let snap = gate.snapshot()
            guard snap.isDispatchOpen, snap.activeLeaseTaskId != nil else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Active VoiceDesk lease required to launch or activate an app")
                ]))
            }
            if PrivacyGuard.isPrivacyBlockedApp(ownerName: appQuery, windowTitle: nil) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Refusing to launch or focus privacy-protected credential app '\(appQuery)'")
                ]))
            }
            let launched = (appLauncher ?? Self.launchOrActivateApplication)(appQuery)
            guard launched.launched else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.notFound.rawValue),
                    "message": .string("Could not find or launch macOS application matching '\(appQuery)'")
                ]))
            }
            var payload: [String: JSONValue] = [
                "opened": .bool(true),
                "app": .string(launched.resolvedName ?? appQuery)
            ]
            if let pid = launched.pid {
                payload["pid"] = .int(Int(pid))
            }
            if let winAlias = launched.windowAlias {
                payload["window"] = .string(winAlias)
            }
            return makeMCPToolJSON(isError: false, value: .object(payload))

        default:
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("app_control op must be 'list', 'select', 'focus', or 'open_app'")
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

        if let simBound = selectedScopes.withLock({ $0[scope] }),
           simBound.windowId == -999 && options.enableSimulationScope {
            return makeMCPToolJSON(isError: false, value: .object([
                "rev": .int(simBound.rev),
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

        if let rec = scopeStore.record(scopeId: scope) {
            guard case .success = gate.authorizeRead(windowId: rec.windowId) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Window for scope is not authorized by the active lease")
                ]))
            }
            let backendToUse: ExecutionBackend = customBackend ?? liveBackend
            do {
                let scan = try backendToUse.scanScope(scope: scope, withinHandle: nil)
                let matched = scan.root.flatten().filter {
                    SelectorMatcher.matchesObserveQuery(snapshot: $0.snapshot, ref: $0.handle, query: query)
                }
                let allDicts = matched.map { $0.snapshot.summaryDictionary(ref: $0.handle) }
                let limitedDicts = Array(allDicts.prefix(50))
                let currentRev = scopeStore.record(scopeId: scope)?.rev ?? rec.rev

                var baseResult: [String: JSONValue] = [
                    "rev": .int(currentRev),
                    "items": .array(limitedDicts.map { .object($0) }),
                    "scan_complete": .bool(scan.isComplete)
                ]
                if matched.count > limitedDicts.count {
                    baseResult["truncated"] = .bool(true)
                    baseResult["total_matches"] = .int(matched.count)
                }
                if matched.isEmpty && VisionInspector.isVisualRequired(scan: scan) {
                    baseResult["code"] = .string(ExecutionErrorCode.visualRequired.rawValue)
                    baseResult["visual_required"] = .bool(true)
                }

                if let since = obj["since"]?.intValue, let prev = scopeStore.observedSnapshot(scopeId: scope, rev: since), prev.query == query {
                    // Diff by stable semantic fingerprints (role|subrole|text|title|placeholder|value + occurrence)
                    // because per-scan AX handles (`e_N`) are intentionally monotonic and ephemeral.
                    let prevTagged = Self.fingerprintObservedItems(prev.items)
                    let curTagged = Self.fingerprintObservedItems(allDicts)
                    let prevKeys = Set(prevTagged.map(\.key))
                    let curKeys = Set(curTagged.map(\.key))
                    let added = curTagged.filter { !prevKeys.contains($0.key) }.map(\.item)
                    let removedRefs: [JSONValue] = prevTagged
                        .filter { !curKeys.contains($0.key) }
                        .compactMap { $0.item["ref"]?.stringValue }
                        .sorted()
                        .map { .string($0) }
                    baseResult["base"] = .int(since)
                    baseResult["diff"] = .object([
                        "added": .array(added.map { .object($0) }),
                        "removed_refs": .array(removedRefs)
                    ])
                }
                scopeStore.storeObserved(scopeId: scope, rev: currentRev, query: query, items: allDicts)
                return makeMCPToolJSON(isError: false, value: .object(baseResult))
            } catch {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.staleScope.rawValue),
                    "message": .string("Scope window became stale or unreadable")
                ]))
            }
        }

        return makeMCPToolJSON(isError: true, value: .object([
            "code": .string(ExecutionErrorCode.staleScope.rawValue),
            "message": .string("Unknown or expired scope handle")
        ]))
    }

    private func handleAnnotate(args: JSONValue) -> JSONValue {
        guard let obj = args.objectValue, let op = obj["op"]?.stringValue else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("annotate requires object with op='show' or op='clear'")
            ]))
        }

        switch op {
        case "clear":
            if obj.count != 1 {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("annotate(clear) accepts no extra properties")
                ]))
            }
            overlayTracker.updateAnnotation(nil)
            return makeMCPToolJSON(isError: false, value: .object([
                "status": .string("cleared")
            ]))

        case "show":
            let allowedKeys: Set<String> = [
                "op", "scope", "rev", "ref", "vref", "where", "label", "style", "color", "duration_ms"
            ]
            for k in obj.keys where !allowedKeys.contains(k) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("unexpected property '\(k)' in annotate(show)")
                ]))
            }
            guard let scope = obj["scope"]?.stringValue, !scope.isEmpty, scope.count <= 64 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("annotate(show) requires scope (1..64 chars)")
                ]))
            }

            let style: AnnotationStyle
            if let rawStyle = obj["style"] {
                guard let s = rawStyle.stringValue, let parsed = AnnotationStyle(rawValue: s) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate style must be 'arrow', 'ring', or 'box'")
                    ]))
                }
                style = parsed
            } else {
                style = .arrow
            }

            let color: AnnotationColor
            if let rawColor = obj["color"] {
                guard let c = rawColor.stringValue, let parsed = AnnotationColor(rawValue: c) else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate color must be 'accent', 'amber', or 'green'")
                    ]))
                }
                color = parsed
            } else {
                color = .accent
            }

            let durationMs: Int
            if let rawDur = obj["duration_ms"] {
                guard let d = rawDur.intValue, d >= 1000, d <= 30_000 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate duration_ms must be an integer in 1000..30000")
                    ]))
                }
                durationMs = d
            } else {
                durationMs = 6000
            }

            var label: String?
            if let rawLabel = obj["label"] {
                guard let l = rawLabel.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !l.isEmpty, l.count <= 120 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate label must be 1..120 non-empty chars")
                    ]))
                }
                label = l
            }

            let targetKeysCount = (obj["ref"] != nil ? 1 : 0) + (obj["vref"] != nil ? 1 : 0) + (obj["where"] != nil ? 1 : 0)
            guard targetKeysCount == 1 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("annotate(show) requires exactly one target among 'ref', 'vref', or 'where'")
                ]))
            }

            guard let rec = scopeStore.record(scopeId: scope) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.staleScope.rawValue),
                    "message": .string("Unknown or expired scope handle")
                ]))
            }
            if let rawRev = obj["rev"] {
                guard let expectedRev = rawRev.intValue, expectedRev >= 1 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate rev must be an integer >= 1")
                    ]))
                }
                guard rec.rev == expectedRev else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.staleScope.rawValue),
                        "message": .string("Snapshot rev mismatch: expected \(rec.rev), got \(expectedRev)")
                    ]))
                }
            }

            if case .failure(let code) = gate.authorizeRead(windowId: rec.windowId) {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(code.rawValue),
                    "message": .string("Window for scope is not authorized by active lease")
                ]))
            }

            let backendToUse: ExecutionBackend = customBackend ?? liveBackend
            let resolvedRect: CGRect

            if let rawRef = obj["ref"] {
                guard let ref = rawRef.stringValue, !ref.isEmpty, ref.count <= 64 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate ref must be 1..64 chars")
                    ]))
                }
                if ref == "window" {
                    guard let winRect = backendToUse.windowFrame(scope: scope),
                          winRect.width >= 1, winRect.height >= 1 else {
                        return makeMCPToolJSON(isError: true, value: .object([
                            "code": .string(ExecutionErrorCode.staleScope.rawValue),
                            "message": .string("Unable to resolve target window frame")
                        ]))
                    }
                    resolvedRect = winRect
                } else {
                    var elemRect = backendToUse.elementFrame(handle: ref, scope: scope)
                    if elemRect == nil {
                        _ = try? backendToUse.scanScope(scope: scope, withinHandle: nil)
                        elemRect = backendToUse.elementFrame(handle: ref, scope: scope)
                    }
                    guard let rect = elemRect, rect.width >= 1, rect.height >= 1 else {
                        return makeMCPToolJSON(isError: true, value: .object([
                            "code": .string(ExecutionErrorCode.notFound.rawValue),
                            "message": .string("Element ref '\(ref)' not found or has no visible screen frame")
                        ]))
                    }
                    resolvedRect = rect
                }
            } else if let rawVref = obj["vref"] {
                guard options.stage >= .p3 || options.includeVisualInspect else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.denied.rawValue),
                        "message": .string("annotate(vref) requires Phase 3 (p3_vision)")
                    ]))
                }
                guard let vref = rawVref.stringValue, !vref.isEmpty, vref.count <= 64 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                        "message": .string("annotate vref must be 1..64 chars")
                    ]))
                }
                guard let winFrame = backendToUse.windowFrame(scope: scope),
                      winFrame.width > 0, winFrame.height > 0 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.staleScope.rawValue),
                        "message": .string("Unable to resolve window frame for visual coordinate mapping")
                    ]))
                }
                switch visualHandleStore.resolve(vref: vref, scope: scope, currentRev: rec.rev) {
                case .failure(let code):
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(code.rawValue),
                        "message": .string("Visual handle '\(vref)' not found or stale")
                    ]))
                case .success(let vHandle):
                    switch VisionCoordinateMapper.mapToScreenPoint(handle: vHandle, currentWindowFrame: winFrame) {
                    case .failure(let code):
                        return makeMCPToolJSON(isError: true, value: .object([
                            "code": .string(code.rawValue),
                            "message": .string("Window moved since visual inspection; re-run inspect_region")
                        ]))
                    case .success(let mapped):
                        resolvedRect = mapped.screenRect
                    }
                }
            } else if let rawWhere = obj["where"] {
                let selector: AXSelector
                switch PlanValidator.parseStandaloneSelector(rawWhere) {
                case .failure(let err):
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(err.code.rawValue),
                        "message": .string(err.reason)
                    ]))
                case .success(let sel):
                    selector = sel
                }
                let scan: AXScanTree
                do {
                    scan = try backendToUse.scanScope(scope: scope, withinHandle: selector.within)
                } catch {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.staleScope.rawValue),
                        "message": .string("Scope window became stale or unreadable")
                    ]))
                }
                let matches = SelectorMatcher.filter(root: scan.root, selector: selector)
                if matches.isEmpty {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.notFound.rawValue),
                        "message": .string("No element matched selector")
                    ]))
                }
                if matches.count > 1 {
                    let candidates: [JSONValue] = matches.prefix(3).map { node in
                        .object([
                            "ref": .string(node.handle),
                            "role": .string(node.snapshot.role),
                            "text": node.snapshot.text.map { .string(String($0.prefix(80))) } ?? .null
                        ])
                    }
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.ambiguous.rawValue),
                        "message": .string("Selector matched \(matches.count) elements; narrow selector or pass exact 'ref'"),
                        "total_matches": .int(matches.count),
                        "candidates": .array(candidates)
                    ]))
                }
                guard let rect = backendToUse.elementFrame(handle: matches[0].handle, scope: scope),
                      rect.width >= 1, rect.height >= 1 else {
                    return makeMCPToolJSON(isError: true, value: .object([
                        "code": .string(ExecutionErrorCode.insufficientEvidence.rawValue),
                        "message": .string("Matched element has no visible screen frame")
                    ]))
                }
                resolvedRect = rect
            } else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("Missing annotation target")
                ]))
            }

            let annId = "ann_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            let overlayRect = OverlayRect(resolvedRect)
            let winBounds = backendToUse.windowFrame(scope: scope).map { OverlayRect($0) }
            let annotation = ScreenAnnotationState(
                annotationId: annId,
                targetFrame: overlayRect,
                targetWindowId: rec.windowId,
                targetWindowFrame: winBounds,
                label: label,
                style: style,
                color: color,
                durationMs: durationMs
            )
            overlayTracker.updateAnnotation(annotation)
            var responseObj: [String: JSONValue] = [
                "status": .string("annotated"),
                "annotation_id": .string(annId),
                "style": .string(style.rawValue),
                "color": .string(color.rawValue),
                "duration_ms": .int(durationMs),
                "frame": .object([
                    "x": .double(overlayRect.x),
                    "y": .double(overlayRect.y),
                    "width": .double(overlayRect.width),
                    "height": .double(overlayRect.height)
                ])
            ]
            if let label {
                responseObj["label"] = .string(label)
            }
            return makeMCPToolJSON(isError: false, value: .object(responseObj))

        default:
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("annotate op must be 'show' or 'clear'")
            ]))
        }
    }

    private func handleInspectRegion(args: JSONValue) -> JSONValue {
        guard options.stage >= .p3 || options.includeVisualInspect else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("inspect_region requires Phase 3 (p3_vision); current stage is \(options.stage.capabilityName)")
            ]))
        }
        guard let obj = args.objectValue,
              let scope = obj["scope"]?.stringValue, !scope.isEmpty, scope.count <= 64,
              let rev = obj["rev"]?.intValue, rev >= 1,
              let ref = obj["ref"]?.stringValue, !ref.isEmpty, ref.count <= 64 else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("inspect_region requires scope, rev>=1, and ref")
            ]))
        }
        let allowedKeys: Set<String> = ["scope", "rev", "ref", "mode", "grid_overlay", "max_edge"]
        for k in obj.keys where !allowedKeys.contains(k) {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("unexpected property '\(k)' in inspect_region")
            ]))
        }
        let mode = obj["mode"]?.stringValue ?? "ocr"
        guard mode == "ocr" || mode == "crop" else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                "message": .string("inspect_region mode must be 'ocr' or 'crop'")
            ]))
        }
        let gridOverlay = obj["grid_overlay"]?.boolValue ?? true
        let maxEdge: Int
        if let rawEdge = obj["max_edge"] {
            guard let e = rawEdge.intValue, e >= 256, e <= 1024 else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.invalidPlan.rawValue),
                    "message": .string("inspect_region max_edge must be an integer in 256..1024")
                ]))
            }
            maxEdge = e
        } else {
            maxEdge = 1024
        }

        guard let rec = scopeStore.record(scopeId: scope) else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.staleScope.rawValue),
                "message": .string("Unknown or expired scope handle")
            ]))
        }
        guard rec.rev == rev else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.staleScope.rawValue),
                "message": .string("Snapshot rev mismatch: expected \(rec.rev), got \(rev)")
            ]))
        }
        let lease: TaskLease
        switch gate.authorizeRead(windowId: rec.windowId) {
        case .failure(let code):
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(code.rawValue),
                "message": .string("Window for scope is not authorized by active lease")
            ]))
        case .success(let l):
            lease = l
        }

        let backendToUse: ExecutionBackend = customBackend ?? liveBackend

        // Phase 3 100% Privacy & Sensitive Region Guard (BEFORE capturing any pixels!).
        if PrivacyGuard.isPrivacyBlockedApp(
            ownerName: backendToUse.windowOwnerName(scope: scope),
            windowTitle: backendToUse.windowTitle(scope: scope)
        ) {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("Refusing visual capture on privacy-protected app/window (password/auth manager)")
            ]))
        }
        if ref != "window", let snap = backendToUse.readSnapshot(forHandle: ref, scope: scope) {
            if snap.isSensitive || snap.role == "AXSecureTextField" {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.denied.rawValue),
                    "message": .string("Refusing visual inspection on sensitive secure text field")
                ]))
            }
        }
        // Fail-closed privacy scan: if AX cannot complete scanning the target region, refuse pixel capture.
        let privacyScan: AXScanTree
        do {
            privacyScan = try backendToUse.scanScope(scope: scope, withinHandle: ref == "window" ? nil : ref)
        } catch {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.staleScope.rawValue),
                "message": .string("Unable to verify region privacy via AX before capture; refusing fail-open screenshot")
            ]))
        }
        if PrivacyGuard.containsSensitiveField(in: privacyScan) {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("Refusing visual capture because target region contains an AXSecureTextField")
            ]))
        }
        if !privacyScan.isComplete {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("AX privacy scan was truncated; refusing visual capture without complete sensitive-field verification")
            ]))
        }

        if mode == "crop" && !lease.allowVisualCrop {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.denied.rawValue),
                "message": .string("mode='crop' requires explicit visual crop lease authorization; use mode='ocr' instead")
            ]))
        }

        guard let winFrame = backendToUse.windowFrame(scope: scope), winFrame.width > 0, winFrame.height > 0 else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.staleScope.rawValue),
                "message": .string("Unable to resolve logical window frame for visual coordinate mapping")
            ]))
        }

        guard let cgImage = backendToUse.captureRegionImage(scope: scope, ref: ref == "window" ? nil : ref) else {
            return makeMCPToolJSON(isError: true, value: .object([
                "code": .string(ExecutionErrorCode.visualRequired.rawValue),
                "message": .string("Unable to capture authorized region image (check Screen Recording permission or window visibility)")
            ]))
        }
        let regFrame = (ref == "window" ? nil : backendToUse.elementFrame(handle: ref, scope: scope)) ?? winFrame

        if mode == "ocr" {
            do {
                let lines = try (ocrProvider ?? VisionInspector.recognizeText)(cgImage)
                let handles = visualHandleStore.registerOCRHandles(
                    scope: scope,
                    rev: rec.rev,
                    lines: lines,
                    windowFrame: winFrame,
                    regionFrame: regFrame
                )
                let lineValues: [JSONValue] = zip(lines, handles).map { line, handle in
                    .object([
                        "vref": .string(handle.vref),
                        "text": .string(line.text),
                        "confidence": .double(line.confidence),
                        "box": .array(line.box.map { .double($0) })
                    ])
                }
                let fullText = lines.map(\.text).joined(separator: "\n")
                return makeMCPToolJSON(isError: false, value: .object([
                    "rev": .int(rec.rev),
                    "mode": .string("ocr"),
                    "ref": .string(ref),
                    "local_only": .bool(true),
                    "lines": .array(lineValues),
                    "text": .string(fullText)
                ]))
            } catch {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.insufficientEvidence.rawValue),
                    "message": .string("Local Vision OCR failed: \(error)")
                ]))
            }
        } else {
            let imageToEncode: CGImage
            var somRefs: [JSONValue] = []
            if gridOverlay {
                let som = VisionInspector.drawSoMGrid(cgImage, cols: 4, rows: 4, maxEdge: maxEdge)
                imageToEncode = som.annotated
                let registered = visualHandleStore.registerSoMGridHandles(
                    scope: scope,
                    rev: rec.rev,
                    cells: som.cells,
                    windowFrame: winFrame,
                    regionFrame: regFrame
                )
                somRefs = registered.map { rec in
                    .object([
                        "vref": .string(rec.vref),
                        "box": .array(rec.normalizedBox.map { .double($0) })
                    ])
                }
            } else {
                imageToEncode = cgImage
            }

            guard let encoded = VisionInspector.encodeCroppedPNG(imageToEncode, maxDimension: maxEdge) else {
                return makeMCPToolJSON(isError: true, value: .object([
                    "code": .string(ExecutionErrorCode.insufficientEvidence.rawValue),
                    "message": .string("Failed to encode cropped region PNG")
                ]))
            }
            var payload: [String: JSONValue] = [
                "rev": .int(rec.rev),
                "mode": .string("crop"),
                "ref": .string(ref),
                "grid_overlay": .bool(gridOverlay),
                "mime_type": .string(encoded.mimeType),
                "width": .int(encoded.width),
                "height": .int(encoded.height),
                "byte_count": .int(encoded.byteCount),
                "data_base64": .string(encoded.dataBase64)
            ]
            if !somRefs.isEmpty {
                payload["som_refs"] = .array(somRefs)
            }
            return makeMCPToolJSON(isError: false, value: .object(payload))
        }
    }

    private func handleAct(
        args: JSONValue,
        planId: String,
        isRequestCancelled: @escaping @Sendable () -> Bool,
        onRegisterRequestCancel: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) -> JSONValue {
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

        if options.enableSimulationScope && plan.scope == "w_sim_1" {
            return executeSimulatedPlan(
                plan: plan,
                entryGen: entryGen,
                isRequestCancelled: isRequestCancelled,
                onRegisterRequestCancel: onRegisterRequestCancel
            )
        }

        guard snap.isDispatchOpen, snap.activeLeaseSessionId != nil else {
            let report = PlanExecutionReport(
                status: .blocked,
                rev: plan.rev,
                completed: 0,
                failedStep: 1,
                code: snap.lastStopReason != nil ? .cancelled : .denied,
                effect: .none,
                detail: "No active task lease; refusing unverified MCP execution"
            )
            return encodeReportToolJSON(report, isError: true)
        }

        guard let boundRec = scopeStore.record(scopeId: plan.scope) else {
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
        guard case .success = gate.authorizeRead(windowId: boundRec.windowId) else {
            let report = PlanExecutionReport(
                status: .blocked,
                rev: boundRec.rev,
                completed: 0,
                failedStep: 1,
                code: .denied,
                effect: .none,
                detail: "Scope window not in active lease whitelist"
            )
            return encodeReportToolJSON(report, isError: true)
        }

        let report = planExecutor.execute(
            plan: plan,
            planId: planId,
            entryGen: entryGen,
            isRequestCancelled: isRequestCancelled,
            onRegisterRequestCancel: onRegisterRequestCancel
        )
        return encodeReportToolJSON(report, isError: report.status != .completed)
    }

    public var scopeStoreForTesting: ScopeStore { scopeStore }
    public var visualHandleStoreForTesting: VisualHandleStore { visualHandleStore }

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
            case .find, .findVisual, .assertUnique:
                completed = stepNo

            case .doOpen, .doClick, .doFill, .doScroll, .doSubmit:
                let isSearch: Bool
                if case .doSubmit(let intent) = step, intent == .search { isSearch = true } else { isSearch = false }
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

    private static func fingerprintObservedItems(_ items: [[String: JSONValue]]) -> [(key: String, item: [String: JSONValue])] {
        var counts: [String: Int] = [:]
        var tagged: [(key: String, item: [String: JSONValue])] = []
        tagged.reserveCapacity(items.count)
        for item in items {
            let base = [
                item["role"]?.stringValue ?? "",
                item["subrole"]?.stringValue ?? "",
                item["text"]?.stringValue ?? "",
                item["title"]?.stringValue ?? "",
                item["placeholder"]?.stringValue ?? "",
                item["value"]?.stringValue ?? ""
            ].joined(separator: "|")
            let occ = (counts[base] ?? 0) + 1
            counts[base] = occ
            tagged.append((key: "\(base)#\(occ)", item: item))
        }
        return tagged
    }

    private static func launchOrActivateApplication(matching query: String) -> (launched: Bool, resolvedName: String?, pid: pid_t?, windowAlias: String?) {
        DynamicAppResolver.launchOrActivateForMCP(matching: query)
    }

    private func requestIdKey(_ id: JSONValue) -> String {
        switch id {
        case .string(let s): return "s:\(s)"
        case .int(let i): return "i:\(i)"
        default: return (try? id.encodeString()) ?? "null"
        }
    }
}
