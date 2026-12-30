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
    public let allowVisualCrop: Bool?
    public let requireSideEffectConfirmation: Bool?
    public let allowDynamicStandardWindows: Bool?
    public let confirmationId: String?
    public let planHash: String?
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
        allowVisualCrop: Bool? = nil,
        requireSideEffectConfirmation: Bool? = nil,
        allowDynamicStandardWindows: Bool? = nil,
        confirmationId: String? = nil,
        planHash: String? = nil,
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
        self.allowVisualCrop = allowVisualCrop
        self.requireSideEffectConfirmation = requireSideEffectConfirmation
        self.allowDynamicStandardWindows = allowDynamicStandardWindows
        self.confirmationId = confirmationId
        self.planHash = planHash
        self.ttlMs = ttlMs
    }
}

public struct ControlReply: Sendable, Codable {
    public let ok: Bool
    public let error: String?
    public let gate: GateSnapshot
    public let closeLatencyMs: Double?
    public let pendingConfirmation: SideEffectConfirmationRequest?
    public let overlayState: ExecutionOverlayState?
    public let annotationState: ScreenAnnotationState?

    public init(
        ok: Bool,
        error: String?,
        gate: GateSnapshot,
        closeLatencyMs: Double?,
        pendingConfirmation: SideEffectConfirmationRequest? = nil,
        overlayState: ExecutionOverlayState? = nil,
        annotationState: ScreenAnnotationState? = nil
    ) {
        self.ok = ok
        self.error = error
        self.gate = gate
        self.closeLatencyMs = closeLatencyMs
        self.pendingConfirmation = pendingConfirmation
        self.overlayState = overlayState
        self.annotationState = annotationState
    }
}

/// Owner-authenticated (`getpeereid == getuid()`, mode `0600`) Unix domain socket control channel.
/// Enforces disconnect-to-stop (`断连即停`): if a lease-holding control connection drops, `CancellationGate` trips immediately.
public final class LocalControlServer: Sendable {
    public let socketPath: String
    private let gate: CancellationGate
    private let confirmationLedger: SideEffectConfirmationLedger
    private let overlayTracker: ExecutionOverlayTracker
    private let listenFdLock = OSAllocatedUnfairLock<Int32>(initialState: -1)
    private let activeClientFds = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])
    private let subscriberFds = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])
    private let connIdSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let leaseOwnerConnId = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private let observerTokens = OSAllocatedUnfairLock<(UUID?, UUID?)>(initialState: (nil, nil))
    private let pushQueue = DispatchQueue(label: "voicedesk.control.push", qos: .userInteractive)

    public init(
        socketPath: String,
        gate: CancellationGate,
        confirmationLedger: SideEffectConfirmationLedger = SideEffectConfirmationLedger(),
        overlayTracker: ExecutionOverlayTracker = ExecutionOverlayTracker()
    ) {
        self.socketPath = socketPath
        self.gate = gate
        self.confirmationLedger = confirmationLedger
        self.overlayTracker = overlayTracker
    }

    public func start() throws {
        signal(SIGPIPE, SIG_IGN)
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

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
        let overlayTok = overlayTracker.addObserver { [weak self] in
            self?.broadcastStatus()
        }
        let confirmTok = confirmationLedger.addObserver { [weak self] in
            self?.broadcastStatus()
        }
        observerTokens.withLock { $0 = (overlayTok, confirmTok) }
        DispatchQueue.global(qos: .userInteractive).async { @Sendable in
            serverRef.acceptLoop(listenFd: fd)
        }
    }

    public func stop() {
        let (overlayTok, confirmTok) = observerTokens.withLock { current -> (UUID?, UUID?) in
            let old = current
            current = (nil, nil)
            return old
        }
        if let overlayTok { overlayTracker.removeObserver(overlayTok) }
        if let confirmTok { confirmationLedger.removeObserver(confirmTok) }

        let fd = listenFdLock.withLock { current -> Int32 in
            let old = current
            current = -1
            return old
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        subscriberFds.withLock { $0.removeAll() }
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

    /// Immediately pushes the latest gate/overlay/confirmation snapshot to all subscribed clients.
    public func broadcastStatus() {
        let hasSubs = subscriberFds.withLock { !$0.isEmpty }
        guard hasSubs else { return }
        let reply = ControlReply(
            ok: true,
            error: nil,
            gate: gate.snapshot(),
            closeLatencyMs: nil,
            pendingConfirmation: confirmationLedger.pendingRequest(),
            overlayState: overlayTracker.snapshot(),
            annotationState: overlayTracker.annotationSnapshot()
        )
        guard var framed = try? JSONEncoder().encode(reply) else { return }
        framed.append(0x0A)
        let payload = framed
        let serverRef = self
        pushQueue.async {
            // Re-read subscriberFds on pushQueue so closed FDs (barrier-drained before close) are never written.
            let targets = serverRef.subscriberFds.withLock { Array($0) }
            for sfd in targets {
                let ok = Self.writeAll(fd: sfd, data: payload)
                if !ok {
                    _ = serverRef.subscriberFds.withLock { $0.remove(sfd) }
                }
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return true }
            var offset = 0
            while offset < rawPtr.count {
                let n = write(fd, base.advanced(by: offset), rawPtr.count - offset)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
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
            var one: Int32 = 1
            setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var sndTimeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))

            let connId = connIdSeq.withLock { seq -> UInt64 in seq &+= 1; return seq }
            _ = activeClientFds.withLock { $0.insert(clientFd) }
            let serverRef = self
            DispatchQueue.global(qos: .userInteractive).async { @Sendable in
                serverRef.handleClient(clientFd: clientFd, connId: connId)
            }
        }
    }

    private func handleClient(clientFd: Int32, connId: UInt64) {
        var isSubscriber = false
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxBufferBytes = 1_048_576

        defer {
            let wasSubscriber = subscriberFds.withLock { $0.remove(clientFd) != nil }
            if wasSubscriber || isSubscriber {
                // Barrier-drain pushQueue before closing clientFd so no in-flight write hits a recycled FD.
                pushQueue.sync {}
            }
            let stillTracked = activeClientFds.withLock { $0.remove(clientFd) != nil }
            close(clientFd)
            let ownedActiveLease = leaseOwnerConnId.withLock { owner -> Bool in
                guard owner == connId else { return false }
                owner = nil
                return true
            }
            if stillTracked && ownedActiveLease {
                confirmationLedger.invalidateAll()
                overlayTracker.clear()
                _ = gate.trip(reason: .controlChannelDisconnected)
            }
        }

        while true {
            let n = read(clientFd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk, count: n)
                if buffer.count > maxBufferBytes {
                    break
                }
                while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<newlineIdx)
                    buffer.removeSubrange(0...newlineIdx)
                    if lineData.isEmpty { continue }
                    let (reply, subscribed) = processLine(lineData, connId: connId)
                    if subscribed {
                        isSubscriber = true
                        _ = subscriberFds.withLock { $0.insert(clientFd) }
                    }
                    if var framed = try? JSONEncoder().encode(reply) {
                        framed.append(0x0A)
                        let payload = framed
                        if isSubscriber {
                            let serverRef = self
                            pushQueue.async {
                                guard serverRef.subscriberFds.withLock({ $0.contains(clientFd) }) else { return }
                                _ = Self.writeAll(fd: clientFd, data: payload)
                            }
                        } else {
                            _ = Self.writeAll(fd: clientFd, data: payload)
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

    private func processLine(_ data: Data, connId: UInt64) -> (ControlReply, Bool) {
        let cmd: ControlCommand
        do {
            cmd = try JSONDecoder().decode(ControlCommand.self, from: data)
        } catch {
            return (ControlReply(ok: false, error: "invalid control JSON", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
        }

        switch cmd.op {
        case "status":
            return (ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot(),
                annotationState: overlayTracker.annotationSnapshot()
            ), false)

        case "subscribe":
            return (ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot(),
                annotationState: overlayTracker.annotationSnapshot()
            ), true)

        case "clear_annotation":
            overlayTracker.updateAnnotation(nil)
            return (ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot(),
                annotationState: nil
            ), false)

        case "cancel", "pause_ptt":
            let reason = cmd.reason ?? (cmd.op == "pause_ptt" ? .pushToTalkInterrupt : .userStopButton)
            let currentPhase = overlayTracker.snapshot().phase
            let wasActive = (currentPhase == .executing || currentPhase == .awaitingConfirmation)
            confirmationLedger.invalidateAll()
            overlayTracker.updateAnnotation(nil)
            if cmd.op == "cancel" || wasActive {
                overlayTracker.update(ExecutionOverlayState(
                    phase: .interrupted,
                    summary: reason == .humanInputTakeover ? "已由用户接管暂停" : "已停止执行"
                ))
            }
            let res = gate.trip(reason: reason)
            leaseOwnerConnId.withLock { $0 = nil }
            return (ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: Double(res.closeLatencyNs) / 1_000_000.0,
                overlayState: overlayTracker.snapshot(),
                annotationState: nil
            ), false)

        case "grant_lease":
            guard let taskId = cmd.taskId, !taskId.isEmpty else {
                return (ControlReply(ok: false, error: "grant_lease requires taskId", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
            }
            let grantSessionId = (cmd.sessionId?.isEmpty == false) ? cmd.sessionId! : "*"
            let lease = TaskLease(
                taskId: taskId,
                sessionId: grantSessionId,
                taskGeneration: cmd.taskGeneration ?? gate.currentGeneration(),
                allowedWindowIds: Set(cmd.allowedWindowIds ?? []),
                allowIsolatedWrite: cmd.allowIsolatedWrite ?? false,
                allowIsolatedSearchSubmit: cmd.allowIsolatedSearchSubmit ?? false,
                allowVisualCrop: cmd.allowVisualCrop ?? false,
                requireSideEffectConfirmation: cmd.requireSideEffectConfirmation ?? false,
                allowDynamicStandardWindows: cmd.allowDynamicStandardWindows ?? false,
                ttlMs: cmd.ttlMs ?? 15_000
            )
            confirmationLedger.invalidateAll()
            overlayTracker.clear()
            gate.grantLease(lease)
            leaseOwnerConnId.withLock { $0 = connId }
            return (ControlReply(
                ok: true,
                error: nil,
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot()
            ), false)

        case "renew_lease":
            guard let taskId = cmd.taskId, !taskId.isEmpty else {
                return (ControlReply(ok: false, error: "renew_lease requires taskId", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
            }
            let renewSessionId = (cmd.sessionId?.isEmpty == false) ? cmd.sessionId! : "*"
            let ok = gate.renewLease(taskId: taskId, sessionId: renewSessionId, ttlMs: cmd.ttlMs ?? 15_000)
            if ok { leaseOwnerConnId.withLock { $0 = connId } }
            return (ControlReply(
                ok: ok,
                error: ok ? nil : "renew_lease rejected: no matching open lease",
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot()
            ), false)

        case "approve_confirmation":
            guard let confId = cmd.confirmationId, !confId.isEmpty,
                  let planHash = cmd.planHash, !planHash.isEmpty else {
                return (ControlReply(ok: false, error: "approve_confirmation requires confirmationId and planHash", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
            }
            let ok = confirmationLedger.approve(confirmationId: confId, planHash: planHash)
            return (ControlReply(
                ok: ok,
                error: ok ? nil : "confirmation invalid, expired, or planHash mismatch",
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot()
            ), false)

        case "reject_confirmation":
            guard let confId = cmd.confirmationId, !confId.isEmpty else {
                return (ControlReply(ok: false, error: "reject_confirmation requires confirmationId", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
            }
            let ok = confirmationLedger.reject(confirmationId: confId)
            return (ControlReply(
                ok: ok,
                error: ok ? nil : "confirmation not pending",
                gate: gate.snapshot(),
                closeLatencyMs: nil,
                pendingConfirmation: confirmationLedger.pendingRequest(),
                overlayState: overlayTracker.snapshot()
            ), false)

        default:
            return (ControlReply(ok: false, error: "unknown control op '\(cmd.op)'", gate: gate.snapshot(), closeLatencyMs: nil, overlayState: overlayTracker.snapshot()), false)
        }
    }
}

/// Client for sending sub-millisecond out-of-band control signals to `LocalControlServer`.
/// Uses 4KB buffered framing to avoid per-byte read syscalls.
public final class LocalControlClient: @unchecked Sendable {
    private var fd: Int32 = -1
    private var readBuffer = Data()
    private let lock = NSLock()

    public init() {}

    public func connectSocket(at path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 { close(fd); fd = -1 }
        readBuffer.removeAll(keepingCapacity: false)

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
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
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
            var offset = 0
            while offset < rawPtr.count {
                let written = write(fd, base.advanced(by: offset), rawPtr.count - offset)
                if written <= 0 {
                    if written < 0 && errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE)
                }
                offset += written
            }
        }

        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = readBuffer.firstIndex(of: 0x0A) {
                let lineData = readBuffer.subdata(in: 0..<nl)
                readBuffer.removeSubrange(0...nl)
                return try JSONDecoder().decode(ControlReply.self, from: lineData)
            }
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(chunk, count: n)
            } else if n == 0 {
                throw POSIXError(.ECONNRESET)
            } else if errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    public func disconnect() {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
    }

    deinit {
        disconnect()
    }
}

/// Dedicated push-event subscriber for `LocalControlServer` (`op: "subscribe"`).
/// Delivers real-time overlay and confirmation state updates (< 2ms) without polling overhead.
public final class LocalControlEventSubscriber: @unchecked Sendable {
    private let socketPath: String
    private let onEvent: @Sendable (ControlReply) -> Void
    private let stateLock = OSAllocatedUnfairLock<(stopped: Bool, activeFd: Int32)>(initialState: (false, -1))

    public init(socketPath: String, onEvent: @escaping @Sendable (ControlReply) -> Void) {
        self.socketPath = socketPath
        self.onEvent = onEvent
    }

    public func start() {
        stateLock.withLock { $0.stopped = false }
        let sub = self
        DispatchQueue.global(qos: .userInteractive).async { @Sendable in
            sub.runLoop()
        }
    }

    public func stop() {
        let fd = stateLock.withLock { state -> Int32 in
            state.stopped = true
            let old = state.activeFd
            state.activeFd = -1
            return old
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    deinit {
        stop()
    }

    private func runLoop() {
        let decoder = JSONDecoder()
        while !stateLock.withLock({ $0.stopped }) {
            guard let s = Self.connectUnblocked(at: socketPath) else {
                Thread.sleep(forTimeInterval: 0.35)
                continue
            }
            let shouldAbort = stateLock.withLock { state -> Bool in
                if state.stopped { return true }
                state.activeFd = s
                return false
            }
            if shouldAbort {
                close(s)
                break
            }

            let subCmd = Data("{\"op\":\"subscribe\"}\n".utf8)
            let sent = subCmd.withUnsafeBytes { rawPtr -> Bool in
                guard let base = rawPtr.baseAddress else { return false }
                return write(s, base, rawPtr.count) == rawPtr.count
            }
            if sent {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while !stateLock.withLock({ $0.stopped }) {
                    let n = read(s, &chunk, chunk.count)
                    if n > 0 {
                        buffer.append(chunk, count: n)
                        while let nl = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: 0..<nl)
                            buffer.removeSubrange(0...nl)
                            if lineData.isEmpty { continue }
                            if let reply = try? decoder.decode(ControlReply.self, from: lineData) {
                                onEvent(reply)
                            }
                        }
                    } else if n == 0 {
                        break
                    } else if errno != EINTR {
                        break
                    }
                }
            }

            let fdToClose = stateLock.withLock { state -> Int32 in
                if state.activeFd == s {
                    state.activeFd = -1
                    return s
                }
                return -1
            }
            if fdToClose >= 0 { close(fdToClose) }
            if !stateLock.withLock({ $0.stopped }) {
                Thread.sleep(forTimeInterval: 0.25)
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
