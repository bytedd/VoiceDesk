import Darwin
import Foundation

/// Shared default socket locations for VoiceDesk GUI, MCP control server and DSH bridge plugin.
public enum VoiceDeskPaths {
    public static var stateDirectory: String {
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_STATE_DIR"], !env.isEmpty {
            return env
        }
        return NSHomeDirectory() + "/.dsh/state/voicedesk"
    }

    public static var controlSocket: String {
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_CONTROL_SOCKET"], !env.isEmpty { return env }
        return stateDirectory + "/control.sock"
    }

    public static var bridgeSocket: String {
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_BRIDGE_SOCKET"], !env.isEmpty { return env }
        return stateDirectory + "/bridge.sock"
    }
}

public enum HostBridgeError: Error, LocalizedError, Sendable, Equatable {
    case connectionFailed(String)
    case invalidResponse(String)
    case remoteError(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return "Bridge connection failed: \(msg)"
        case .invalidResponse(let msg): return "Bridge invalid response: \(msg)"
        case .remoteError(let code, let msg): return "\(code): \(msg)"
        }
    }
}

public struct BridgeSessionItem: Sendable, Equatable {
    public let sessionId: String
    public let title: String?
    public let running: Bool

    public init(sessionId: String, title: String?, running: Bool) {
        self.sessionId = sessionId
        self.title = title
        self.running = running
    }
}

public struct HostBridgePromptResult: Sendable, Equatable {
    public let accepted: Bool
    public let sessionId: String
    public let requestId: String
    public let bindingExpiresAt: UInt64?
}

public struct BridgeModelSelection: Sendable, Equatable {
    public let provider: String
    public let model: String
    public let reasoningEffort: String?

    public init(provider: String, model: String, reasoningEffort: String? = nil) {
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

public struct BridgeModelItem: Sendable, Equatable, Identifiable {
    public let provider: String
    public let model: String
    public let name: String

    public var id: String { "\(provider)/\(model)" }

    public init(provider: String, model: String, name: String) {
        self.provider = provider
        self.model = model
        self.name = name
    }
}

public struct BridgeModelProvider: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let models: [BridgeModelItem]

    public init(id: String, name: String, models: [BridgeModelItem]) {
        self.id = id
        self.name = name
        self.models = models
    }
}

public struct HostBridgeModelState: Sendable, Equatable {
    public var sessionId: String
    public var current: BridgeModelSelection
    public var defaultSelection: BridgeModelSelection
    public let providers: [BridgeModelProvider]
    public let failures: [String]

    public init(
        sessionId: String,
        current: BridgeModelSelection,
        defaultSelection: BridgeModelSelection,
        providers: [BridgeModelProvider],
        failures: [String]
    ) {
        self.sessionId = sessionId
        self.current = current
        self.defaultSelection = defaultSelection
        self.providers = providers
        self.failures = failures
    }
}

public struct HostBridgeModelSelectionResult: Sendable, Equatable {
    public let sessionId: String
    public let selected: BridgeModelSelection
    public let defaultSelection: BridgeModelSelection
}

public struct BridgeAssistantReply: Sendable, Equatable {
    public let seq: Int
    public let text: String
    public let streaming: Bool
    public let updatedAt: UInt64?

    public init(seq: Int, text: String, streaming: Bool, updatedAt: UInt64? = nil) {
        self.seq = seq
        self.text = text
        self.streaming = streaming
        self.updatedAt = updatedAt
    }
}

public struct HostBridgeSessionState: Sendable, Equatable {
    public let sessionId: String
    public let cursor: Int
    public let active: Bool
    public let running: Bool
    public let queueCount: Int
    public let pendingInput: [String]
    public let assistantReply: BridgeAssistantReply?

    public init(
        sessionId: String,
        cursor: Int,
        active: Bool,
        running: Bool,
        queueCount: Int,
        pendingInput: [String],
        assistantReply: BridgeAssistantReply? = nil
    ) {
        self.sessionId = sessionId
        self.cursor = cursor
        self.active = active
        self.running = running
        self.queueCount = queueCount
        self.pendingInput = pendingInput
        self.assistantReply = assistantReply
    }

    public var isBusy: Bool { running || queueCount > 0 }
    public var needsInput: Bool { !pendingInput.isEmpty }
}

public enum HostBridgeStreamEvent: Sendable, Equatable {
    case ready(lastActiveSessionId: String?)
    case assistantDelta(sessionId: String, seq: Int, delta: String, text: String)
    case assistantDone(sessionId: String, seq: Int, text: String)
    case sessionSwitched(sessionId: String)
}

/// Owner-only Unix-socket client for `@voicedesk/dsh-bridge` (JSON lines over 0600 socket).
/// Maintains a persistent connection with 4KB buffered framing and transparent single-retry auto-reconnect.
public final class HostBridgeClient: @unchecked Sendable {
    private let socketPath: String
    private let timeoutSec: Int32
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var readBuffer = Data()

    public init(socketPath: String = VoiceDeskPaths.bridgeSocket, timeoutSec: Int32 = 3) {
        self.socketPath = socketPath
        self.timeoutSec = timeoutSec
    }

    deinit {
        disconnect()
    }

    public func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    public func listSessions() throws -> [BridgeSessionItem] {
        let obj = try request(["op": .string("list_sessions")])
        guard obj["ok"]?.boolValue == true, let arr = obj["items"]?.arrayValue else {
            throw remoteError(obj)
        }
        var items: [BridgeSessionItem] = []
        for entry in arr {
            guard let dict = entry.objectValue, let sid = dict["sessionId"]?.stringValue else { continue }
            items.append(BridgeSessionItem(
                sessionId: sid,
                title: dict["title"]?.stringValue,
                running: dict["running"]?.boolValue ?? false
            ))
        }
        return items
    }

    public func createSession(cwd: String? = nil, title: String? = nil) throws -> String {
        var fields: [String: JSONValue] = ["op": .string("create_session")]
        if let cwd { fields["cwd"] = .string(cwd) }
        if let title { fields["title"] = .string(title) }
        let obj = try request(fields, retryable: false)
        guard obj["ok"]?.boolValue == true, let sid = obj["sessionId"]?.stringValue else { throw remoteError(obj) }
        return sid
    }

    public func status() throws -> (bridgeReachable: Bool, bindingActive: Bool, authorizedSessionId: String?) {
        let obj = try request(["op": .string("status")])
        guard obj["ok"]?.boolValue == true else { throw remoteError(obj) }
        return (true, obj["bindingActive"]?.boolValue ?? false, obj["authorizedSessionId"]?.stringValue)
    }

    public func sessionState(sessionId: String? = nil) throws -> HostBridgeSessionState {
        var payload: [String: JSONValue] = ["op": .string("get_session_state")]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        let obj = try request(payload)
        return try Self.decodeSessionState(obj)
    }

    static func decodeSessionState(_ obj: [String: JSONValue]) throws -> HostBridgeSessionState {
        guard obj["ok"]?.boolValue == true,
              let sessionId = obj["sessionId"]?.stringValue,
              let cursor = obj["cursor"]?.intValue else {
            throw HostBridgeError.invalidResponse("invalid session state reply")
        }
        var reply: BridgeAssistantReply?
        if let replyObj = obj["assistantReply"]?.objectValue,
           let seq = replyObj["seq"]?.intValue,
           let text = replyObj["text"]?.stringValue,
           !text.isEmpty {
            reply = BridgeAssistantReply(
                seq: seq,
                text: text,
                streaming: replyObj["streaming"]?.boolValue ?? false,
                updatedAt: replyObj["updatedAt"]?.intValue.flatMap { $0 >= 0 ? UInt64($0) : nil }
            )
        }
        return HostBridgeSessionState(
            sessionId: sessionId,
            cursor: cursor,
            active: obj["active"]?.boolValue ?? false,
            running: obj["running"]?.boolValue ?? false,
            queueCount: obj["queueCount"]?.intValue ?? 0,
            pendingInput: (obj["pendingInput"]?.arrayValue ?? []).compactMap(\.stringValue),
            assistantReply: reply
        )
    }

    public static func decodeStreamEvent(_ line: String) -> HostBridgeStreamEvent? {
        guard let parsed = try? JSONValue.parse(line),
              let obj = parsed.objectValue,
              obj["ok"]?.boolValue == true,
              let type = obj["type"]?.stringValue else {
            return nil
        }
        switch type {
        case "ready":
            return .ready(lastActiveSessionId: obj["lastActiveSessionId"]?.stringValue)
        case "assistant_delta":
            guard let sid = obj["sessionId"]?.stringValue,
                  let seq = obj["seq"]?.intValue,
                  let delta = obj["delta"]?.stringValue,
                  let text = obj["text"]?.stringValue else { return nil }
            return .assistantDelta(sessionId: sid, seq: seq, delta: delta, text: text)
        case "assistant_done":
            guard let sid = obj["sessionId"]?.stringValue,
                  let seq = obj["seq"]?.intValue,
                  let text = obj["text"]?.stringValue else { return nil }
            return .assistantDone(sessionId: sid, seq: seq, text: text)
        case "session_switched":
            guard let sid = obj["sessionId"]?.stringValue else { return nil }
            return .sessionSwitched(sessionId: sid)
        default:
            return nil
        }
    }

    public func modelState(sessionId: String? = nil) throws -> HostBridgeModelState {
        var payload: [String: JSONValue] = ["op": .string("get_model_state")]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        let obj = try request(payload)
        return try Self.decodeModelState(obj)
    }

    @discardableResult
    public func selectModel(
        sessionId: String? = nil,
        selection: BridgeModelSelection
    ) throws -> HostBridgeModelSelectionResult {
        var payload: [String: JSONValue] = [
            "op": .string("select_model"),
            "provider": .string(selection.provider),
            "model": .string(selection.model)
        ]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            payload["reasoningEffort"] = .string(effort)
        }
        let obj = try request(payload)
        return try Self.decodeModelSelectionResult(obj)
    }

    @discardableResult
    public func restoreDefaultModel(sessionId: String? = nil) throws -> HostBridgeModelSelectionResult {
        var payload: [String: JSONValue] = ["op": .string("restore_default_model")]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        let obj = try request(payload)
        return try Self.decodeModelSelectionResult(obj)
    }

    static func decodeModelState(_ obj: [String: JSONValue]) throws -> HostBridgeModelState {
        guard obj["ok"]?.boolValue == true,
              let sessionId = obj["sessionId"]?.stringValue,
              let current = decodeSelection(obj["current"]?.objectValue),
              let defaultSelection = decodeSelection(obj["default"]?.objectValue) else {
            throw HostBridgeError.invalidResponse("invalid model state reply")
        }
        let groups = obj["groups"]?.arrayValue ?? []
        let providers = groups.compactMap { entry -> BridgeModelProvider? in
            guard let group = entry.objectValue,
                  let id = group["id"]?.stringValue,
                  let name = group["name"]?.stringValue else { return nil }
            let models = (group["models"]?.arrayValue ?? []).compactMap { modelEntry -> BridgeModelItem? in
                guard let model = modelEntry.objectValue,
                      let modelId = model["id"]?.stringValue,
                      let modelName = model["name"]?.stringValue else { return nil }
                return BridgeModelItem(provider: id, model: modelId, name: modelName)
            }
            return BridgeModelProvider(id: id, name: name, models: models)
        }
        let failures = (obj["failures"]?.arrayValue ?? []).compactMap { entry in
            entry.objectValue?["name"]?.stringValue
        }
        return HostBridgeModelState(
            sessionId: sessionId,
            current: current,
            defaultSelection: defaultSelection,
            providers: providers,
            failures: failures
        )
    }

    static func decodeModelSelectionResult(_ obj: [String: JSONValue]) throws -> HostBridgeModelSelectionResult {
        guard obj["ok"]?.boolValue == true,
              let sessionId = obj["sessionId"]?.stringValue,
              let selected = decodeSelection(obj["selected"]?.objectValue),
              let defaultSelection = decodeSelection(obj["default"]?.objectValue) else {
            throw HostBridgeError.invalidResponse("invalid model selection reply")
        }
        return HostBridgeModelSelectionResult(
            sessionId: sessionId,
            selected: selected,
            defaultSelection: defaultSelection
        )
    }

    private static func decodeSelection(_ obj: [String: JSONValue]?) -> BridgeModelSelection? {
        guard let provider = obj?["provider"]?.stringValue,
              let model = obj?["model"]?.stringValue else { return nil }
        return BridgeModelSelection(
            provider: provider,
            model: model,
            reasoningEffort: obj?["reasoningEffort"]?.stringValue
        )
    }

    @discardableResult
    public func bindAndPrompt(
        sessionId: String? = nil,
        requestId: String,
        text: String,
        taskId: String? = nil,
        delivery: String = "queue",
        ttlMs: Int = 120_000
    ) throws -> HostBridgePromptResult {
        var payload: [String: JSONValue] = [
            "op": .string("bind_and_prompt"),
            "requestId": .string(requestId),
            "text": .string(text),
            "delivery": .string(delivery),
            "ttlMs": .int(ttlMs)
        ]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        if let taskId { payload["taskId"] = .string(taskId) }
        let obj = try request(payload)
        guard obj["ok"]?.boolValue == true else { throw remoteError(obj) }
        return HostBridgePromptResult(
            accepted: obj["accepted"]?.boolValue ?? false,
            sessionId: obj["sessionId"]?.stringValue ?? sessionId ?? "",
            requestId: obj["requestId"]?.stringValue ?? requestId,
            bindingExpiresAt: obj["bindingExpiresAt"]?.intValue.map { UInt64($0) }
        )
    }

    @discardableResult
    public func cancelSession(sessionId: String? = nil) throws -> Bool {
        var payload: [String: JSONValue] = ["op": .string("cancel_session")]
        if let sessionId, !sessionId.isEmpty { payload["sessionId"] = .string(sessionId) }
        let obj = try request(payload)
        guard obj["ok"]?.boolValue == true else { throw remoteError(obj) }
        return obj["accepted"]?.boolValue ?? false
    }

    private func remoteError(_ obj: [String: JSONValue]) -> HostBridgeError {
        HostBridgeError.remoteError(
            code: obj["code"]?.stringValue ?? "BRIDGE_ERROR",
            message: obj["message"]?.stringValue ?? "bridge returned failure"
        )
    }

    private func request(_ fields: [String: JSONValue], retryable: Bool = true) throws -> [String: JSONValue] {
        let line = try JSONValue.object(fields).encodeString()
        let responseLine = try sendLine(line, retryable: retryable)
        let parsed = try JSONValue.parse(responseLine)
        guard let obj = parsed.objectValue else {
            throw HostBridgeError.invalidResponse("expected JSON object reply")
        }
        return obj
    }

    private func closeLocked() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
    }

    private func connectLocked() throws {
        closeLocked()
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else {
            throw HostBridgeError.connectionFailed("socket() errno=\(errno)")
        }

        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeoutSec), tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(s)
            throw HostBridgeError.connectionFailed("socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = UInt8(bitPattern: byte)
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(s, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            close(s)
            throw HostBridgeError.connectionFailed("connect errno=\(err) path=\(socketPath)")
        }
        fd = s
    }

    private enum SendLineFailure: Error {
        case writeNotCommitted(HostBridgeError)
        case readTimeout(HostBridgeError)
        case postWriteBroken(HostBridgeError)

        var underlying: HostBridgeError {
            switch self {
            case .writeNotCommitted(let e), .readTimeout(let e), .postWriteBroken(let e): return e
            }
        }
    }

    private func sendLine(_ line: String, retryable: Bool = true) throws -> String {
        lock.lock()
        defer { lock.unlock() }

        let hadExisting = (fd >= 0)
        if !hadExisting {
            try connectLocked()
        }
        do {
            return try sendLineLocked(line)
        } catch let failure as SendLineFailure {
            closeLocked()
            // Never auto-retry when a read timed out after write succeeded (peer may have already executed the request),
            // and never auto-retry non-idempotent operations after bytes were already written.
            let canRetry: Bool
            switch failure {
            case .writeNotCommitted:
                canRetry = hadExisting
            case .postWriteBroken:
                canRetry = hadExisting && retryable
            case .readTimeout:
                canRetry = false
            }
            guard canRetry else { throw failure.underlying }
            try connectLocked()
            do {
                return try sendLineLocked(line)
            } catch let retryFailure as SendLineFailure {
                closeLocked()
                throw retryFailure.underlying
            }
        } catch {
            closeLocked()
            throw error
        }
    }

    private func sendLineLocked(_ line: String) throws -> String {
        guard fd >= 0 else {
            throw SendLineFailure.writeNotCommitted(.connectionFailed("socket not connected"))
        }
        guard let outData = (line + "\n").data(using: .utf8) else {
            throw HostBridgeError.invalidResponse("encoding failed")
        }
        try outData.withUnsafeBytes { rawPtr in
            var offset = 0
            while offset < rawPtr.count {
                let n = write(fd, rawPtr.baseAddress!.advanced(by: offset), rawPtr.count - offset)
                if n <= 0 {
                    let err = errno
                    if n < 0 && err == EINTR { continue }
                    if offset == 0 {
                        throw SendLineFailure.writeNotCommitted(.connectionFailed("write errno=\(err)"))
                    }
                    throw SendLineFailure.postWriteBroken(.connectionFailed("write errno=\(err)"))
                }
                offset += n
            }
        }

        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = readBuffer.firstIndex(of: 0x0A) {
                let lineData = readBuffer.subdata(in: 0..<nl)
                readBuffer.removeSubrange(0...nl)
                guard let str = String(data: lineData, encoding: .utf8) else {
                    throw HostBridgeError.invalidResponse("non-UTF8 reply")
                }
                return str
            }
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(chunk, count: n)
            } else if n == 0 {
                throw SendLineFailure.postWriteBroken(.connectionFailed("connection closed before reply"))
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                    throw SendLineFailure.readTimeout(.connectionFailed("read timeout errno=\(err)"))
                }
                throw SendLineFailure.postWriteBroken(.connectionFailed("read errno=\(err)"))
            }
        }
    }
}

/// Persistent push-stream subscriber for `@voicedesk/dsh-bridge` (`op: "subscribe_events"`).
/// Streams real-time assistant text deltas and active-session switches without polling lag.
public final class HostBridgeEventSubscriber: @unchecked Sendable {
    private let socketPath: String
    private let onEvent: @Sendable (HostBridgeStreamEvent) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var activeFd: Int32 = -1

    public init(
        socketPath: String = VoiceDeskPaths.bridgeSocket,
        onEvent: @escaping @Sendable (HostBridgeStreamEvent) -> Void
    ) {
        self.socketPath = socketPath
        self.onEvent = onEvent
    }

    public func start() {
        lock.lock()
        stopped = false
        lock.unlock()
        let sub = self
        DispatchQueue.global(qos: .userInteractive).async { @Sendable in
            sub.runLoop()
        }
    }

    public func stop() {
        lock.lock()
        stopped = true
        let fd = activeFd
        activeFd = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func runLoop() {
        while !isStopped() {
            guard let s = Self.connectUnblocked(at: socketPath) else {
                Thread.sleep(forTimeInterval: 0.45)
                continue
            }
            lock.lock()
            if stopped {
                lock.unlock()
                close(s)
                break
            }
            activeFd = s
            lock.unlock()

            let subCmd = Data("{\"op\":\"subscribe_events\"}\n".utf8)
            let sent = subCmd.withUnsafeBytes { rawPtr -> Bool in
                guard let base = rawPtr.baseAddress else { return false }
                return write(s, base, rawPtr.count) == rawPtr.count
            }
            if sent {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while !isStopped() {
                    let n = read(s, &chunk, chunk.count)
                    if n > 0 {
                        buffer.append(chunk, count: n)
                        if buffer.count > 1_048_576 {
                            buffer.removeAll(keepingCapacity: false)
                            break
                        }
                        while let nl = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: 0..<nl)
                            buffer.removeSubrange(0...nl)
                            if lineData.isEmpty { continue }
                            if let line = String(data: lineData, encoding: .utf8),
                               let ev = HostBridgeClient.decodeStreamEvent(line) {
                                onEvent(ev)
                            }
                        }
                    } else if n == 0 {
                        break
                    } else if errno != EINTR {
                        break
                    }
                }
            }

            lock.lock()
            let fdToClose: Int32
            if activeFd == s {
                activeFd = -1
                fdToClose = s
            } else {
                fdToClose = -1
            }
            lock.unlock()
            if fdToClose >= 0 {
                close(fdToClose)
            }
            if !isStopped() {
                Thread.sleep(forTimeInterval: 0.35)
            }
        }
    }

    private static func connectUnblocked(at path: String) -> Int32? {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(s)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = UInt8(bitPattern: byte)
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(s, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            close(s)
            return nil
        }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return s
    }
}
