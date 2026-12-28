import Darwin
import Foundation
import os

public struct ControlCommand: Sendable, Codable {
    public let op: String
    public let reason: StopReason?
    public let taskId: String?
    public let sessionId: String?
    public let taskGeneration: UInt64?
    public let allowedWindowIds: [Int]?
    public let allowIsolatedWrite: Bool?
    public let allowIsolatedSearchSubmit: Bool?
    public let ttlMs: UInt64?

    public init(
        op: String,
        reason: StopReason? = nil,
        taskId: String? = nil,
        sessionId: String? = nil,
        taskGeneration: UInt64? = nil,
        allowedWindowIds: [Int]? = nil,
        allowIsolatedWrite: Bool? = nil,
        allowIsolatedSearchSubmit: Bool? = nil,
        ttlMs: UInt64? = nil
    ) {
        self.op = op
        self.reason = reason
        self.taskId = taskId
        self.sessionId = sessionId
        self.taskGeneration = taskGeneration
        self.allowedWindowIds = allowedWindowIds
        self.allowIsolatedWrite = allowIsolatedWrite
        self.allowIsolatedSearchSubmit = allowIsolatedSearchSubmit
        self.ttlMs = ttlMs
    }
}

public struct ControlReply: Sendable, Codable {
    public let ok: Bool
    public let error: String?
    public let gate: GateSnapshot
    public let closeLatencyMs: Double?
}

/// Owner-authenticated (`getpeereid == getuid()`, mode `0600`) Unix domain socket control channel.
/// Enforces disconnect-to-stop (`断连即停`): if a lease-holding control connection drops, `CancellationGate` trips immediately.
public final class LocalControlServer: Sendable {
    public let socketPath: String
    private let gate: CancellationGate
    private let listenFdLock = OSAllocatedUnfairLock<Int32>(initialState: -1)
    private let activeClientFds = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])

    public init(socketPath: String, gate: CancellationGate) {
        self.socketPath = socketPath
        self.gate = gate
    }

    public func start() throws {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxSunPath else {
            close(fd)
            throw CocoaError(.fileWriteInvalidFileName)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = UInt8(bitPattern: byte)
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }

        chmod(socketPath, S_IRUSR | S_IWUSR) // 0600 owner-only
        guard listen(fd, 8) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        listenFdLock.withLock { $0 = fd }
        let serverRef = self
        DispatchQueue.global(qos: .userInteractive).async { @Sendable in
            serverRef.acceptLoop(listenFd: fd)
        }
    }

    public func stop() {
        let fd = listenFdLock.withLock { current -> Int32 in
            let old = current
            current = -1
            return old
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        let clients = activeClientFds.withLock { set -> [Int32] in
            let list = Array(set)
            set.removeAll()
            return list
        }
        for cfd in clients {
            Darwin.shutdown(cfd, SHUT_RDWR)
            close(cfd)
        }
        unlink(socketPath)
    }

    private func acceptLoop(listenFd: Int32) {
        let ownerUid = getuid()
        while true {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFd, sockPtr, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                break
            }

            var peerUid: uid_t = 0
            var peerGid: gid_t = 0
            if getpeereid(clientFd, &peerUid, &peerGid) != 0 || peerUid != ownerUid {
                close(clientFd)
                continue
            }

            _ = activeClientFds.withLock { $0.insert(clientFd) }
            let serverRef = self
            DispatchQueue.global(qos: .userInteractive).async { @Sendable in
                serverRef.handleClient(clientFd: clientFd)
            }
        }
    }

    private func handleClient(clientFd: Int32) {
        var grantedLeaseOnThisConnection = false
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        defer {
            let stillTracked = activeClientFds.withLock { $0.remove(clientFd) != nil }
            close(clientFd)
            // Disconnect-to-stop (`断连即停`): if a lease-holding control peer disconnects unexpectedly, trip immediately.
            if stillTracked && grantedLeaseOnThisConnection {
                _ = gate.trip(reason: .controlChannelDisconnected)
            }
        }

        while true {
            let n = read(clientFd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk, count: n)
                while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<newlineIdx)
                    buffer.removeSubrange(0...newlineIdx)
                    if lineData.isEmpty { continue }
                    let reply = processLine(lineData, grantedLeaseFlag: &grantedLeaseOnThisConnection)
                    if let out = try? JSONEncoder().encode(reply) {
                        var framed = out
                        framed.append(0x0A)
                        framed.withUnsafeBytes { rawPtr in
                            if let base = rawPtr.baseAddress {
                                _ = write(clientFd, base, framed.count)
                            }
                        }
                    }
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
    }

    private func processLine(_ data: Data, grantedLeaseFlag: inout Bool) -> ControlReply {
        let cmd: ControlCommand
        do {
            cmd = try JSONDecoder().decode(ControlCommand.self, from: data)
        } catch {
            return ControlReply(ok: false, error: "invalid control JSON", gate: gate.snapshot(), closeLatencyMs: nil)
        }

        switch cmd.op {
        case "status":
            return ControlReply(ok: true, error: nil, gate: gate.snapshot(), closeLatencyMs: nil)

        case "cancel", "pause_ptt":
            let reason = cmd.reason ?? (cmd.op == "pause_ptt" ? .pushToTalkInterrupt : .userStopButton)
            let res = gate.trip(reason: reason)
            grantedLeaseFlag = false
            return ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: Double(res.closeLatencyNs) / 1_000_000.0
            )

        case "grant_lease":
            guard let taskId = cmd.taskId, !taskId.isEmpty,
                  let sessionId = cmd.sessionId, !sessionId.isEmpty else {
                return ControlReply(ok: false, error: "grant_lease requires taskId and sessionId", gate: gate.snapshot(), closeLatencyMs: nil)
            }
            let lease = TaskLease(
                taskId: taskId,
                sessionId: sessionId,
                taskGeneration: cmd.taskGeneration ?? gate.currentGeneration(),
                allowedWindowIds: Set(cmd.allowedWindowIds ?? []),
                allowIsolatedWrite: cmd.allowIsolatedWrite ?? false,
                allowIsolatedSearchSubmit: cmd.allowIsolatedSearchSubmit ?? false,
                ttlMs: cmd.ttlMs ?? 15_000
            )
            gate.grantLease(lease)
            grantedLeaseFlag = true
            return ControlReply(ok: true, error: nil, gate: gate.snapshot(), closeLatencyMs: nil)

        default:
            return ControlReply(ok: false, error: "unknown control op '\(cmd.op)'", gate: gate.snapshot(), closeLatencyMs: nil)
        }
    }
}

/// Client for sending sub-millisecond out-of-band control signals to `LocalControlServer`.
public final class LocalControlClient: @unchecked Sendable {
    private var fd: Int32 = -1
    private let lock = NSLock()

    public init() {}

    public func connectSocket(at path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 { close(fd); fd = -1 }

        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(s)
            throw CocoaError(.fileReadInvalidFileName)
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
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .ECONNREFUSED)
        }
        fd = s
    }

    public func send(_ command: ControlCommand) throws -> ControlReply {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else {
            throw POSIXError(.ENOTCONN)
        }
        var payload = try JSONEncoder().encode(command)
        payload.append(0x0A)
        try payload.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            let written = write(fd, base, payload.count)
            if written != payload.count {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE)
            }
        }

        var buf = Data()
        var byte: UInt8 = 0
        while true {
            let n = read(fd, &byte, 1)
            if n == 1 {
                if byte == 0x0A { break }
                buf.append(byte)
            } else if n == 0 {
                throw POSIXError(.ECONNRESET)
            } else if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return try JSONDecoder().decode(ControlReply.self, from: buf)
    }

    public func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    deinit {
        disconnect()
    }
}
