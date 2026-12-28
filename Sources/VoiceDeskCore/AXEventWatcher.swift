import ApplicationServices
import Foundation
import os

/// Token returned by `AXEventWatcher.register` to unregister a single wakeup listener.
public struct AXWatchToken: Sendable, Hashable {
    let id: UUID
    let pid: pid_t
}

/// Real macOS `AXObserver` event-driven watcher running on a dedicated background `CFRunLoop` thread.
/// Subscribes to key Accessibility change notifications on target PIDs/windows and wakes `PlanExecutor`
/// immediately upon UI changes instead of relying purely on fixed polling.
public final class AXEventWatcher: @unchecked Sendable {
    private static let watchedNotifications: [String] = [
        kAXValueChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXCreatedNotification as String,
        kAXFocusedUIElementChangedNotification as String,
        kAXLayoutChangedNotification as String,
        kAXSelectedChildrenChangedNotification as String
    ]

    private final class PidSubscription {
        let pid: pid_t
        let observer: AXObserver
        let runLoopSource: CFRunLoopSource
        var listeners: [UUID: @Sendable () -> Void] = [:]

        init(pid: pid_t, observer: AXObserver, runLoopSource: CFRunLoopSource) {
            self.pid = pid
            self.observer = observer
            self.runLoopSource = runLoopSource
        }
    }

    private let lock = NSLock()
    private var subscriptions: [pid_t: PidSubscription] = [:]
    private var runLoop: CFRunLoop?
    private let readySem = DispatchSemaphore(value: 0)
    private var thread: Thread?

    public init() {
        let t = Thread { [weak self] in
            guard let self else { return }
            let rl = CFRunLoopGetCurrent()
            // Keep run loop alive with a dummy timer far in the future.
            var ctx = CFRunLoopTimerContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
            let timer = CFRunLoopTimerCreate(
                kCFAllocatorDefault,
                CFAbsoluteTimeGetCurrent() + 60 * 60 * 24 * 365,
                60 * 60 * 24 * 365,
                0,
                0,
                { _, _ in },
                &ctx
            )
            CFRunLoopAddTimer(rl, timer, .defaultMode)
            self.lock.lock()
            self.runLoop = rl
            self.lock.unlock()
            self.readySem.signal()
            CFRunLoopRun()
        }
        t.name = "VoiceDesk.AXEventWatcher"
        t.qualityOfService = .userInitiated
        self.thread = t
        t.start()
        _ = readySem.wait(timeout: .now() + .seconds(2))
    }

    deinit {
        stopAll()
    }

    /// Registers a wakeup callback for AX change notifications on `(pid, element)`.
    /// Returns nil if Accessibility is not trusted or `AXObserverCreate` fails (caller safely falls back to backoff).
    public func register(
        pid: pid_t,
        element: AXUIElement,
        onEvent: @escaping @Sendable () -> Void
    ) -> AXWatchToken? {
        guard AXIsProcessTrusted(), pid > 0 else { return nil }
        lock.lock()
        guard let rl = runLoop else {
            lock.unlock()
            return nil
        }

        let tokenId = UUID()
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if let existing = subscriptions[pid] {
            for notif in Self.watchedNotifications {
                _ = AXObserverAddNotification(existing.observer, element, notif as CFString, refcon)
            }
            existing.listeners[tokenId] = onEvent
            lock.unlock()
            return AXWatchToken(id: tokenId, pid: pid)
        }

        var observerRef: AXObserver?
        let createErr = AXObserverCreate(pid, axObserverCallback, &observerRef)
        guard createErr == .success, let observer = observerRef else {
            lock.unlock()
            return nil
        }

        var registeredAny = false
        let appElement = AXUIElementCreateApplication(pid)
        for notif in Self.watchedNotifications {
            let errWin = AXObserverAddNotification(observer, element, notif as CFString, refcon)
            if errWin == .success || errWin == .notificationAlreadyRegistered {
                registeredAny = true
            }
            let errApp = AXObserverAddNotification(observer, appElement, notif as CFString, refcon)
            if errApp == .success || errApp == .notificationAlreadyRegistered {
                registeredAny = true
            }
        }
        guard registeredAny else {
            lock.unlock()
            return nil
        }

        let source = AXObserverGetRunLoopSource(observer)
        let sub = PidSubscription(pid: pid, observer: observer, runLoopSource: source)
        sub.listeners[tokenId] = onEvent
        subscriptions[pid] = sub
        lock.unlock()

        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
            CFRunLoopAddSource(rl, source, .defaultMode)
        }
        CFRunLoopWakeUp(rl)
        return AXWatchToken(id: tokenId, pid: pid)
    }

    public func unregister(_ token: AXWatchToken) {
        lock.lock()
        guard let sub = subscriptions[token.pid] else {
            lock.unlock()
            return
        }
        sub.listeners.removeValue(forKey: token.id)
        let shouldTearDown = sub.listeners.isEmpty
        var sourceToRemove: CFRunLoopSource?
        let rl = runLoop
        if shouldTearDown {
            subscriptions.removeValue(forKey: token.pid)
            sourceToRemove = sub.runLoopSource
        }
        lock.unlock()

        if let rl, let sourceToRemove {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopRemoveSource(rl, sourceToRemove, .defaultMode)
            }
            CFRunLoopWakeUp(rl)
        }
    }

    public func stopAll() {
        lock.lock()
        let rl = runLoop
        let sources = subscriptions.values.map(\.runLoopSource)
        subscriptions.removeAll()
        runLoop = nil
        lock.unlock()

        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
                for src in sources {
                    CFRunLoopRemoveSource(rl, src, .defaultMode)
                }
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
        }
    }

    fileprivate func handleAXNotification(element: AXUIElement) {
        var pid: pid_t = 0
        let hasPid = AXUIElementGetPid(element, &pid) == .success

        let callbacks: [@Sendable () -> Void]
        lock.lock()
        if hasPid, let sub = subscriptions[pid] {
            callbacks = Array(sub.listeners.values)
        } else {
            callbacks = subscriptions.values.flatMap { $0.listeners.values }
        }
        lock.unlock()

        for cb in callbacks {
            cb()
        }
    }
}

private func axObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let watcher = Unmanaged<AXEventWatcher>.fromOpaque(refcon).takeUnretainedValue()
    watcher.handleAXNotification(element: element)
}
