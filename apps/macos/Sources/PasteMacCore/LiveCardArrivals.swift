import Observation

struct LiveCardArrival: Equatable, Sendable {
    enum Kind: Sendable { case inserted, bumped }

    static let duration: Duration = .milliseconds(510)
    let nonce: UInt64
    let kind: Kind
    let start: ContinuousClock.Instant

    // LazyHStack may remount a card partway through a sweep.
    func progress(at now: ContinuousClock.Instant) -> Double {
        min(1, max(0, (now - start) / Self.duration))
    }
}

typealias MatchedCapture = (id: String, kind: LiveCardArrival.Kind)

/// Layout responds to new events only. Removing an effect or refreshing the
/// surrounding cards never changes the animation trigger.
@MainActor
@Observable
final class LiveCardArrivals {
    private(set) var revision: UInt64 = 0
    private(set) var active: [String: LiveCardArrival] = [:]
    @ObservationIgnored private var expiry: Task<Void, Never>?

    isolated deinit { expiry?.cancel() }

    func present(_ captures: [MatchedCapture], in ids: @autoclosure () -> [String]) {
        if !active.isEmpty {
            let retained = Set(ids())
            active = active.filter { retained.contains($0.key) }
        }
        guard !captures.isEmpty else { return }
        let now = ContinuousClock.now
        // The newest card gets the highest z-index, including during a burst.
        for (id, kind) in captures.reversed() {
            revision &+= 1
            active[id] = LiveCardArrival(nonce: revision, kind: kind, start: now)
        }
        scheduleExpiry()
    }

    func remove(id: String) {
        active[id] = nil
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
        active.removeAll()
    }

    private func scheduleExpiry() {
        guard expiry == nil else { return }
        expiry = Task { [weak self] in
            while let first = self?.active.values.map(\.start).min() {
                let deadline = first + LiveCardArrival.duration
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self else { return }
                let now = ContinuousClock.now
                active = active.filter { $0.value.progress(at: now) < 1 }
            }
            self?.expiry = nil
        }
    }
}
