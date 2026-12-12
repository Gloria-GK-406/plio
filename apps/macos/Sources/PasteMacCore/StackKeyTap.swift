import AppKit
import Carbon.HIToolbox

enum PasteCommand {
    private static let marker = Int64.random(in: 1 ... .max)

    static func owns(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    static func events(_ key: Int) throws -> [CGEvent] {
        guard let source = CGEventSource(stateID: .privateState) else { throw PasteExecutor.Failure.eventUnavailable }
        return try [true, false].map { down in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down)
            else { throw PasteExecutor.Failure.eventUnavailable }
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            return event
        }
    }

    static func send(_ key: Int, to pid: pid_t) throws {
        for event in try events(key) { event.postToPid(pid) }
    }
}

struct StackKeyFilter {
    enum Action { case forward, interrupt, copy, paste, pasteAll, consume }
    private(set) var ownsPress = false

    mutating func route(_ event: CGEvent, enabled: Bool, allowPasteAll: Bool = true) -> Action {
        guard !PasteCommand.owns(event) else { return .forward }
        guard event.type == .keyDown || event.type == .keyUp else { return .interrupt }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if key == kVK_ANSI_V { return routeV(event, enabled: enabled, allowPasteAll: allowPasteAll) }
        guard enabled, event.type == .keyDown else { return .forward }
        return key == kVK_ANSI_C && modifiers(event) == .maskCommand ? .copy : .interrupt
    }

    private func modifiers(_ event: CGEvent) -> CGEventFlags {
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl, .maskSecondaryFn]
        return event.flags.intersection(modifiers)
    }

    private mutating func routeV(_ event: CGEvent, enabled: Bool, allowPasteAll: Bool) -> Action {
        if event.type == .keyUp {
            defer { ownsPress = false }
            return ownsPress ? .consume : .forward
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return ownsPress ? .consume : .forward
        }
        ownsPress = false
        guard enabled else { return .forward }
        let flags = modifiers(event)
        if flags == .maskCommand {
            ownsPress = true
            return .paste
        }
        if allowPasteAll && flags == [.maskControl, .maskAlternate, .maskCommand] {
            ownsPress = true
            return .pasteAll
        }
        return .interrupt
    }
}

/// A posted pair may still be waiting in Quartz when the queue finishes.
/// Keep the transport alive for its release and one quiet interval afterwards.
struct StackKeyDrain {
    private var pendingReleases = 0
    private var sawEvent = false

    mutating func didPostPaste() { pendingReleases += 1 }

    mutating func receive(_ event: CGEvent) {
        sawEvent = true
        if pendingReleases > 0, event.type == .keyUp, PasteCommand.owns(event),
           event.getIntegerValueField(.keyboardEventKeycode) == kVK_ANSI_V {
            pendingReleases -= 1
        }
    }

    mutating func canClose(by deadline: ContinuousClock.Instant, queued: @autoclosure () -> Bool) -> Bool {
        defer { sawEvent = false }
        return .now >= deadline || (pendingReleases == 0 && !sawEvent && !queued())
    }
}

/// One foreground process only. The callback is installed on the main run loop.
/// It never reads the pasteboard, the database or the contents of a keystroke.
@MainActor
final class StackKeyTap {
    @MainActor
    private final class Connection {
        let pid: pid_t
        private weak var owner: StackKeyTap?
        private var port: CFMachPort?
        var drain = StackKeyDrain()
        private var retirement: Task<Void, Never>?

        init?(pid: pid_t, owner: StackKeyTap) {
            self.pid = pid
            self.owner = owner
            let kinds: [CGEventType] = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            let mask = kinds.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            guard let tap = CGEvent.tapCreateForPid(
                pid: pid, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                callback: { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    let connection = Unmanaged<Connection>.fromOpaque(info).takeUnretainedValue()
                    let consumed = MainActor.assumeIsolated { connection.receive(type, event) }
                    return consumed ? nil : Unmanaged.passUnretained(event)
                }, userInfo: Unmanaged.passUnretained(self).toOpaque()
            ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return nil }
            port = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            guard isEnabled else { return nil }
        }

        var isEnabled: Bool { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

        func resume() -> Bool {
            guard isEnabled else { return false }
            retirement?.cancel()
            retirement = nil
            return true
        }

        // Check only the message count of our own port. A key may already be
        // queued in the kernel before its main-run-loop callback has run.
        private var hasQueuedEvent: Bool {
            guard let port, CGEvent.tapIsEnabled(tap: port) else { return false }
            var status = mach_port_status_t()
            let capacity = MemoryLayout<mach_port_status_t>.size / MemoryLayout<integer_t>.size
            var count = mach_msg_type_number_t(capacity)
            let result = withUnsafeMutablePointer(to: &status) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                    mach_port_get_attributes(mach_task_self_, CFMachPortGetPort(port),
                                             MACH_PORT_RECEIVE_STATUS, $0, &count)
                }
            }
            return result == KERN_SUCCESS && status.mps_msgcount > 0
        }

        private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
            drain.receive(event)
            guard retirement == nil, let owner else { return false }
            return owner.handle(type, event)
        }

        func retire() -> Bool {
            guard retirement == nil else { return false }
            // Forward immediately. A new session for this PID can cancel
            // retirement and reuse the tap until it is disabled.
            retirement = Task { @MainActor [self] in
                let deadline = ContinuousClock.now + .milliseconds(250)
                repeat {
                    do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
                    guard !Task.isCancelled else { return }
                } while !drain.canClose(by: deadline, queued: hasQueuedEvent)
                guard let port else { return }
                self.port = nil
                CGEvent.tapEnable(tap: port, enable: false)
                // A key may have entered the port just as it was disabled.
                try? await Task.sleep(for: .milliseconds(12))
                withExtendedLifetime(self) { CFMachPortInvalidate(port) }
            }
            return true
        }

        isolated deinit {
            if let port { CFMachPortInvalidate(port) }
        }
    }

    private var connection: Connection?
    private var filter = StackKeyFilter()
    private(set) var revision: UInt64 = 0
    private(set) var enabled = false
    var onPaste: (pid_t) -> Void = { _ in }
    var onPasteAll: (() -> Void)?
    var onCopy: () -> Void = {}
    var onDisabled: () -> Void = {}

    func arm(_ target: pid_t) -> Bool {
        if connection?.pid != target || connection?.resume() != true {
            stop()
            connection = Connection(pid: target, owner: self)
        }
        enabled = connection != nil
        return enabled
    }

    func didPostPaste() { connection?.drain.didPostPaste() }

    func disarm() {
        if enabled { revision &+= 1 }
        enabled = false
        // Let a held V finish, without claiming the next independent press.
        if !filter.ownsPress { stop() }
    }

    func stop() {
        guard connection?.retire() == true else { return }
        revision &+= 1
        enabled = false
        filter = StackKeyFilter()
    }

    isolated deinit { stop() }

    var currentTarget: pid_t? { enabled ? connection?.pid : nil }

    func requestPaste() {
        if enabled, let connection { onPaste(connection.pid) }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard type != .tapDisabledByTimeout && type != .tapDisabledByUserInput else {
            stop()
            onDisabled()
            return false
        }
        defer { if !enabled && !filter.ownsPress { stop() } }
        return perform(filter.route(event, enabled: enabled, allowPasteAll: onPasteAll != nil))
    }

    private func perform(_ action: StackKeyFilter.Action) -> Bool {
        switch action {
        case .paste:
            requestPaste()
            return true
        case .pasteAll:
            onPasteAll?()
            return true
        case .consume: return true
        case .interrupt: revision &+= 1
        case .copy:
            revision &+= 1
            onCopy()
        case .forward: break
        }
        return false
    }
}
