import Foundation
import Observation
import PasteCoreBridge

/// One display snapshot per card. Paste and drag load fresh details directly from the engine.
@MainActor @Observable
final class FileAvailability {
    static let freshness = Duration.seconds(3)
    private let id: String
    private let source: any PanelDataSource
    private var files: [FileReference]?
    @ObservationIgnored private var checkedAt: ContinuousClock.Instant?
    @ObservationIgnored private var pending: Task<[FileReference], Error>?

    init(id: String, source: any PanelDataSource) {
        self.id = id
        self.source = source
    }

    var hasMissingFiles: Bool { files?.contains { !$0.exists && $0.image == nil } == true }

    @discardableResult
    func refresh(maxAge: Duration = FileAvailability.freshness) async throws -> [FileReference] {
        if let pending { return try await pending.value }
        if let checkedAt, checkedAt.duration(to: .now) < maxAge, let files { return files }
        let request = Task {
            defer { pending = nil; checkedAt = .now }
            do {
                guard case let .files(current) = try await source.loadItemDetail(id: id) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                files = current
                return current
            } catch {
                if let files { return files }
                throw error
            }
        }
        pending = request
        return try await request.value
    }
}
