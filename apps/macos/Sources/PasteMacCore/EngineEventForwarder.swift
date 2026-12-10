import Foundation
import PasteCoreBridge
import Synchronization

@MainActor
public protocol EngineEventReceiver: AnyObject {
    func engineDidUpdateItem(_ card: CardSummary)
    func engineDidChangeHistory()
}

/// Bridges Rust `EngineEventListener` callbacks to a `@MainActor` receiver via a weak reference,
/// preventing Swift ↔ Rust reference cycles even while `PasteEngine` retains the listener.
public final class EngineEventForwarder: EngineEventListener, @unchecked Sendable {
    private struct WeakBox: @unchecked Sendable {
        weak var receiver: (any EngineEventReceiver)?
    }

    private let box = Mutex(WeakBox())
    private let passthrough: (any EngineEventListener)?

    public init(receiver: (any EngineEventReceiver)? = nil, passthrough: (any EngineEventListener)? = nil) {
        self.passthrough = passthrough
        box.withLock { $0.receiver = receiver }
    }

    public func attach(_ receiver: (any EngineEventReceiver)?) {
        box.withLock { $0.receiver = receiver }
    }

    public func onItemUpdated(card: CardSummary) {
        passthrough?.onItemUpdated(card: card)
        guard let target = box.withLock({ $0.receiver }) else { return }
        Task { @MainActor [weak target] in
            target?.engineDidUpdateItem(card)
        }
    }

    public func onHistoryChanged() {
        passthrough?.onHistoryChanged()
        guard let target = box.withLock({ $0.receiver }) else { return }
        Task { @MainActor [weak target] in
            target?.engineDidChangeHistory()
        }
    }
}
