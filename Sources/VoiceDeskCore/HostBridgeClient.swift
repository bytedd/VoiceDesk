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
