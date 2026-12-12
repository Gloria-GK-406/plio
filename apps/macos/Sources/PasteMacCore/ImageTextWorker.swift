import Foundation
import OSLog
import PasteCoreBridge

/// The monitor already samples policy every 200 ms. Pull bounded work on that cadence,
/// including after another handle changes eligibility or a previous batch was interrupted.
@MainActor
final class ImageTextWorker {
    private let indexBatch: @Sendable () async throws -> Void
    private let onIndexChanged: @MainActor () -> Void
    private var revision: Int64
    private var task: Task<Void, Never>?
    private var retryDelay = Duration.zero

    init(initialRevision: Int64, indexBatch: @escaping @Sendable () async throws -> Void,
         onIndexChanged: @escaping @MainActor () -> Void) {
        revision = initialRevision
        self.indexBatch = indexBatch
        self.onIndexChanged = onIndexChanged
    }

    func poll(_ state: MonitorState) {
        // Each committed addition advances the revision. A reset also invalidates the current search.
        if revision != state.imageTextRevision {
            revision = state.imageTextRevision
            onIndexChanged()
        }
        guard state.settings.imageTextSearch, !state.paused else { cancel(); return }
        guard task == nil else { return }
        task = Task(priority: .utility) {
            defer { task = nil }
            do {
                try await indexBatch()
                retryDelay = .zero
            } catch {
                guard !Task.isCancelled else { return }
                await backOff(after: error)
            }
        }
    }

    func cancel() {
        task?.cancel()
        retryDelay = .zero
    }

    private func backOff(after error: any Error) async {
        if retryDelay == .zero {
            Logger.paste.error("Image text storage error, will retry: \(error.localizedDescription)")
        }
        retryDelay = max(.milliseconds(250), min(retryDelay * 2, .seconds(30)))
        try? await Task.sleep(for: retryDelay)
    }
}
