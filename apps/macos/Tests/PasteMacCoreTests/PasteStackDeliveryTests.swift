import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor @Suite(.serialized)
struct PasteStackDeliveryTests {
    // Consume only synthetic V events addressed to this test process, downstream
    // of the production filter. No application receives a real paste command.
    private func observePastes(_ received: NSMutableArray) throws -> CFMachPort {
        _ = NSApplication.shared
        let pid = ProcessInfo.processInfo.processIdentifier
        let port = CGEvent.tapCreateForPid(
            pid: pid, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue),
            callback: { _, type, event, context in
                guard let context, event.getIntegerValueField(.keyboardEventKeycode) == kVK_ANSI_V
                else { return Unmanaged.passUnretained(event) }
                let key = type == .keyDown ? "down" : "up"
                let origin = PasteCommand.owns(event) ? "stack" : "ordinary"
                Unmanaged<NSMutableArray>.fromOpaque(context).takeUnretainedValue().add("\(origin)-\(key)")
                return nil
            }, userInfo: Unmanaged.passUnretained(received).toOpaque()
        )
        let observer = try #require(port)
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, observer, 0), .commonModes)
        return observer
    }

    private func sendV(down: Bool, repeating: Bool = false, flags: CGEventFlags = .maskCommand) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down))
        event.flags = flags
        if repeating { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        #expect(!PasteCommand.owns(event))
        event.postToPid(ProcessInfo.processInfo.processIdentifier)
    }

    @Test(.enabled(if: AXIsProcessTrusted() && CGPreflightPostEventAccess()))
    func finalRetryDeliversTheSameKeyPairAsANonfinalPaste() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let tap = StackKeyTap()
        let received = NSMutableArray()
        let observer = try observePastes(received)
        defer { tap.stop(); CFMachPortInvalidate(observer) }
        tap.onPaste = { _ in Issue.record("自己的按键不能再次触发粘贴") }
        for last in [false, true, false, true] {
            received.removeAllObjects()
            try #require(tap.arm(pid))
            try PasteCommand.send(kVK_ANSI_V, to: pid)
            tap.didPostPaste()
            // A retry from the floating panel has no outstanding physical V key.
            if last {
                tap.disarm()
                try sendV(down: true)
                try sendV(down: false)
            }
            #expect(tap.enabled == !last)
            let expected = ["stack-down", "stack-up"] + (last ? ["ordinary-down", "ordinary-up"] : [])
            try await waitUntil { (received as? [String])?.last == expected.last }
            #expect(received as? [String] == expected, "末条 = \(last)")
        }
    }

    @Test(.enabled(if: AXIsProcessTrusted() && CGPreflightPostEventAccess()))
    func heldPressConsumesRepeatsAndReleaseButNotTheFollowingPaste() async throws {
        let tap = StackKeyTap()
        let pid = ProcessInfo.processInfo.processIdentifier
        let received = NSMutableArray()
        let observer = try observePastes(received)
        defer { tap.stop(); CFMachPortInvalidate(observer) }
        var requests = [pid_t]()
        tap.onPaste = { requests.append($0) }
        try #require(tap.arm(pid))
        let version = tap.revision
        try #require(tap.arm(pid))
        #expect(tap.revision == version)
        try sendV(down: true)
        try await waitUntil { requests.count == 1 }
        try PasteCommand.send(kVK_ANSI_V, to: pid)
        tap.didPostPaste()
        tap.disarm()
        #expect(!tap.enabled)
        try sendV(down: true, repeating: true)
        try sendV(down: false)
        try sendV(down: true)
        try sendV(down: false)
        try await waitUntil { received.count >= 4 }
        #expect(requests == [pid])
        #expect(received as? [String] == ["stack-down", "stack-up", "ordinary-down", "ordinary-up"])
    }

    @Test(.enabled(if: AXIsProcessTrusted() && CGPreflightPostEventAccess()))
    func immediateRearmKeepsBothTheLastDeliveryAndTheNewShortcut() async throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let tap = StackKeyTap()
        let received = NSMutableArray()
        let observer = try observePastes(received)
        defer { tap.stop(); CFMachPortInvalidate(observer) }
        var requests = [pid_t]()
        tap.onPaste = { requests.append($0) }
        try #require(tap.arm(pid))
        try PasteCommand.send(kVK_ANSI_V, to: pid)
        tap.didPostPaste()
        let version = tap.revision
        tap.stop()
        #expect(!tap.enabled)
        #expect(tap.revision != version)
        try #require(tap.arm(pid))
        try sendV(down: true)
        try sendV(down: false)
        try await waitUntil { received.count == 2 && requests.count == 1 }
        try await Task.sleep(for: .milliseconds(60))
        try sendV(down: true)
        try sendV(down: false)
        try await waitUntil { requests.count == 2 }
        #expect(requests == [pid, pid])
        #expect(received as? [String] == ["stack-down", "stack-up"])
    }

    @Test func drainWaitsForEachTaggedVReleaseAndAQuietInterval() throws {
        var drain = StackKeyDrain()
        let deadline = ContinuousClock.now + .seconds(10)
        func finished(queued: Bool = false) -> Bool { drain.canClose(by: deadline, queued: queued) }
        let paste = try PasteCommand.events(kVK_ANSI_V)
        let copy = try PasteCommand.events(kVK_ANSI_C)
        let ordinaryUp = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false))
        // A previous, unrelated tagged release cannot bank credit for a future post.
        drain.receive(paste[1])
        #expect(!finished())
        #expect(finished())
        drain.didPostPaste()
        drain.didPostPaste()
        for other in [paste[0], copy[1], ordinaryUp, paste[1]] {
            drain.receive(other)
            #expect(!finished())
            #expect(!finished())
        }
        drain.receive(paste[1])
        #expect(!finished())
        #expect(!finished(queued: true))
        #expect(finished())
        drain.didPostPaste()
        #expect(!finished())
        let timedOut = drain.canClose(by: .now, queued: true)
        #expect(timedOut)
    }

    @Test func filterOwnsOneExactPressIncludingRepeatsAndRelease() throws {
        var keys = StackKeyFilter()
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true))
        down.flags = .maskCommand
        #expect(keys.route(down, enabled: false) == .forward)
        for extra: CGEventFlags in [.maskControl, .maskAlternate, .maskShift, .maskSecondaryFn] {
            down.flags = [.maskCommand, extra]
            #expect(keys.route(down, enabled: true) == .interrupt)
        }
        down.flags = [.maskCommand, .maskAlphaShift]
        #expect(keys.route(down, enabled: true) == .paste)
        for event in try PasteExecutor.commandVEvents() {
            #expect(keys.route(event, enabled: true) == .forward)
        }
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(keys.route(down, enabled: true) == .consume)
        #expect(keys.route(down, enabled: false) == .consume)
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false))
        up.flags = []
        #expect(keys.route(up, enabled: false) == .consume)
        #expect(keys.route(up, enabled: true) == .forward)
        #expect(keys.route(down, enabled: true) == .forward)
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        #expect(keys.route(down, enabled: false) == .forward)
        #expect(keys.route(down, enabled: true) == .paste)
    }

    @Test func pasteAllRequiresExactModifiersAndOwnsOnlyOnePress() throws {
        var keys = StackKeyFilter()
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true))
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false))
        let all: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]
        down.flags = all
        #expect(keys.route(down, enabled: false) == .forward)
        #expect(keys.route(down, enabled: true, allowPasteAll: false) == .interrupt)
        #expect(keys.route(up, enabled: true) == .forward)
        for extra: CGEventFlags in [.maskShift, .maskSecondaryFn] {
            down.flags = all.union(extra)
            #expect(keys.route(down, enabled: true) == .interrupt)
        }
        down.flags = all.union(.maskAlphaShift)
        #expect(keys.route(down, enabled: true) == .pasteAll)
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(keys.route(down, enabled: false) == .consume)
        up.flags = []
        #expect(keys.route(up, enabled: false) == .consume)
        #expect(!keys.ownsPress)
    }

    @Test(.enabled(if: AXIsProcessTrusted() && CGPreflightPostEventAccess()))
    func pasteAllTapSeparatesBatchFromSingleAndPassesThroughWhenUnavailable() async throws {
        let tap = StackKeyTap()
        let pid = ProcessInfo.processInfo.processIdentifier
        let received = NSMutableArray()
        let observer = try observePastes(received)
        defer { tap.stop(); CFMachPortInvalidate(observer) }
        var actions = [String]()
        tap.onPaste = { _ in actions.append("one") }
        try #require(tap.arm(pid))
        let flags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        try sendV(down: true, flags: flags)
        try sendV(down: false)
        try await waitUntil { received.count == 2 }
        tap.onPasteAll = { actions.append("all") }
        try sendV(down: true, flags: flags)
        try sendV(down: true, repeating: true, flags: flags)
        try sendV(down: false)
        try sendV(down: true)
        try sendV(down: false)
        try await waitUntil { actions.count == 2 }
        #expect(actions == ["all", "one"])
        #expect(received as? [String] == ["ordinary-down", "ordinary-up"])
    }

    @Test func focusChangesAndCopyAreForwardedAndInterruptPendingPaste() throws {
        var keys = StackKeyFilter()
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: true))
        #expect(keys.route(key, enabled: true) == .interrupt)
        key.setIntegerValueField(.keyboardEventKeycode, value: Int64(kVK_ANSI_C))
        key.flags = .maskCommand
        #expect(keys.route(key, enabled: true) == .copy)
        key.flags = [.maskCommand, .maskShift]
        #expect(keys.route(key, enabled: true) == .interrupt)
        key.type = .leftMouseDown
        #expect(keys.route(key, enabled: true) == .interrupt)
    }

    @Test func deliveredOnlyAfterTargetedPostAndManualCopyNeverCommits() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let engine = store.engine
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: .init(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A")) else {
            Issue.record("缺少测试卡片"); return
        }
        var effects = [String]()
        let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                     frontmostPID: { 42 }, sendToTarget: { pid in
            effects.append("\(pid) " + (board.string(forType: .string) ?? ""))
        })
        let sent = try await executor.pasteStack(id: card.id, target: 42, version: board.changeCount,
                                                  isCurrent: { true }, onSent: { effects.append("sent") })
        #expect(sent == .pasted)
        #expect(effects == ["42 A", "sent"])
        #expect(try await monitor.poll() == nil)
        let manual = try await executor.pasteStack(id: card.id, target: nil, version: board.changeCount,
                                                    isCurrent: { true }, onSent: { Issue.record("手动复制未确认") })
        #expect(manual == .copied)
        #expect(effects == ["42 A", "sent"])
        #expect(board.string(forType: .string) == "A")
        #expect(board.types?.contains(.pasteSelfOrigin) == true)
    }

    @Test func staleDeliveryNeverOverwritesClipboard() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: try store.engine.getSettings())
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "stale"))
        else { Issue.record("缺少测试卡片"); return }
        for reason in ["new copy", "focus", "cancel", "permission"] {
            let version = board.changeCount
            var pid: pid_t = 42
            var trusted = true
            var current = true
            let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor, isTrusted: { trusted },
                                         frontmostPID: { pid }, readDetail: { _ in
                if reason == "new copy" {
                    board.clearContents()
                    board.setString("external", forType: .string)
                }
                if reason == "focus" { pid += 1 }
                if reason == "cancel" { current = false }
                if reason == "permission" { trusted = false }
                return .text(text: "stale", rich: nil)
            }, sendToTarget: { _ in Issue.record("发送到了错误的目标") })
            do {
                _ = try await executor.pasteStack(id: card.id, target: 42, version: version, isCurrent: { current },
                                                  onSent: { Issue.record("未成功发送，不应出队") })
                Issue.record("过期请求应当失败")
            } catch is CancellationError { }
            catch PasteExecutor.Failure.clipboardChanged { }
            #expect(board.string(forType: .string) == "external")
            _ = try await monitor.poll()
        }
    }

    @Test func onlyOpaqueFocusIdentityIsReadWithWindowFallbackForUnsupportedControls() {
        let element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let identity = StackFocus(element: element)
        var keys = [String]()
        let direct = StackFocus.resolve { key, value in
            keys.append(key)
            value = element
            return .success
        }
        #expect(direct == identity)
        #expect(keys == [kAXFocusedUIElementAttribute])
        for reason in [AXError.attributeUnsupported, .noValue] {
            keys = []
            let window = StackFocus.resolve { key, value in
                keys.append(key)
                if key == kAXFocusedUIElementAttribute { return reason }
                value = element
                return .success
            }
            #expect(window == identity)
            #expect(keys == [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
        }
        #expect(StackFocus.resolve { _, _ in .attributeUnsupported } == nil)
        #expect(StackFocus.resolve { _, _ in .cannotComplete } == nil)
        #expect(StackFocus.resolve { _, _ in .success } == nil)
        #expect(StackFocus.resolve { _, value in
            value = "not an element" as CFString
            return .success
        } == nil)
    }

    @Test func programmaticFocusChangeWithinOneApplicationCancelsBeforeWrite() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let engine = store.engine
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A"))
        else { Issue.record("缺少测试卡片"); return }
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: .init(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        let first = StackFocus(element: "first" as CFString)
        let second = StackFocus(element: "second" as CFString)
        let version = board.changeCount
        for after in [second, nil] {
            var focused: StackFocus? = first
            let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                         frontmostPID: { 42 }, readDetail: { _ in
                focused = after
                return .text(text: "A", rich: nil)
            }, readStackFocus: { pid in
                #expect(pid == 42)
                return focused
            }, sendToTarget: { _ in Issue.record("不能发送到另一个输入框") })
            await #expect(throws: CancellationError.self) {
                try await executor.pasteStack(id: card.id, target: 42, version: version, isCurrent: { true },
                                              onSent: { Issue.record("焦点变更后不能推进队列") })
            }
            #expect(board.changeCount == version)
        }
    }

    @Test func focusIsCheckedAgainAfterWritingButNeverForManualCopy() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let engine = store.engine
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A"))
        else { Issue.record("缺少测试卡片"); return }
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: .init(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        let original = board.changeCount
        var reads = 0
        let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                     frontmostPID: { 42 }, readStackFocus: { _ in
            reads += 1
            return StackFocus(element: (board.changeCount == original ? "field A" : "field B") as CFString)
        }, sendToTarget: { _ in Issue.record("不能发送到切换后的输入框") })
        let outcome = try await executor.pasteStack(id: card.id, target: 42, version: original,
                                                    isCurrent: { true }, onSent: { Issue.record("切换焦点后不能出队") })
        #expect(outcome == .copiedTargetChanged)
        #expect(board.string(forType: .string) == "A")
        #expect(reads == 3)
        let copied = try await executor.pasteStack(id: card.id, target: nil, version: board.changeCount,
                                                   isCurrent: { true }, onSent: { Issue.record("手动复制不能出队") })
        #expect(copied == .copied)
        #expect(reads == 3)
    }

    @Test func deletionDuringPreparationCancelsBeforeWriteAndPostingFailureOnlyCopies() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let engine = store.engine
        guard case let .inserted(a) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "early")),
              case let .inserted(b) = try engine.ingest(snapshot: .init(sourceAppId: "b", sourceAppName: "B", text: "later"))
        else { Issue.record("缺少测试卡片"); return }
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: .init(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                     frontmostPID: { 42 }, readDetail: { id in
            let result = try engine.loadItemDetail(id: id)
            if id == a.id { try engine.deleteItemPermanently(id: id) }
            return result
        }, sendToTarget: { _ in throw PasteExecutor.Failure.eventUnavailable })
        let original = board.changeCount
        do {
            _ = try await executor.pasteStack(id: a.id, target: 42, version: original,
                                              isCurrent: { true }, onSent: { Issue.record("已删除内容不能推进队列") })
            Issue.record("在途删除应当取消发送")
        } catch is CancellationError {}
        #expect(board.changeCount == original)
        let outcome = try await executor.pasteStack(id: b.id, target: 42, version: board.changeCount,
                                                    isCurrent: { true }, onSent: { Issue.record("发键失败时不能推进队列") })
        #expect(outcome == .copied)
        #expect(board.string(forType: .string) == "later")
    }
}
