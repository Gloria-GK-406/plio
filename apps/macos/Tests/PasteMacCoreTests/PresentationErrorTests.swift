import Foundation
import PasteCoreBridge
import Testing
@testable import PasteMacCore

struct PresentationErrorTests {
    private static let diagnostic = "ParseError: SQLite /private/example/clipboard.sqlite3"
    private static let internalError = PasteError.Storage(message: diagnostic)

    @Test func friendlyMessagesNeverIncludeBackendDiagnostics() {
        let foreign = NSError(domain: "ParseError", code: 42, userInfo: [
            NSLocalizedDescriptionKey: Self.diagnostic
        ])
        for error: any Error in [Self.internalError, foreign, PasteError.Io(message: Self.diagnostic)] {
            for operation: PresentationError.Operation in [.openDatabase, .readSettings, .saveSettings, .shortcut, .imageSearch,
                                                            .clearHistory, .capture, .webPreview] {
                let presented = PresentationError(error, during: operation)
                #expect(presented.localizedDescription == operation.rawValue)
            }
            let update = PanelEdit.update(id: "b", name: nil, color: .gray)
            #expect(update.failureNotice(for: error).message == "未能更改分组颜色，请重试")
            let batch = PanelEdit.batch(ids: ["a", "b"], action: .deletePermanently)
            #expect(batch.failureNotice(for: error).message == "未能删除卡片，请重试")
        }
    }

    @Test func unsupportedDatabaseExplainsHowToAccessTheOriginalData() {
        let error = PasteError.UnsupportedSchema(message: Self.diagnostic)
        let presented = PresentationError(error, during: .openDatabase)
        #expect(presented.localizedDescription == "当前版本的 Paste 无法打开这份剪贴板数据库。原数据已保留，请使用创建它的版本打开。")
    }

    @Test func actionableHintsComeFromKnownConditions() {
        let invalid = PasteError.InvalidInput(message: Self.diagnostic)
        let missing = PasteError.NotFound(message: Self.diagnostic)
        let edit = PanelEdit.update(id: "b", name: " ", color: nil)
        #expect(edit.failureNotice(for: invalid).message == "分组名称不能为空")
        #expect(edit.failureNotice(for: missing).message == "分组已不存在，请重新选择")
        let batch = PanelEdit.batch(ids: ["a", "b"], action: .removeFromHistory(requireRetained: ["a"]))
        #expect(batch.failureNotice(for: invalid) == .lastReferenceProtected)
        #expect(batch.failureNotice(for: missing).message == "卡片已不存在，请重新选择")
        let network = PresentationError(URLError(.notConnectedToInternet), during: .webPreview)
        #expect(network.message == "请检查网络连接")
        let hotkey = PresentationError(HotkeyShortcut.Failure.invalidShortcut, during: .shortcut)
        #expect(hotkey.message.contains("⌘"))
    }

    @Test @MainActor func initialCardAndGroupReadsOnlyExposeSafeText() async throws {
        let source = ControlledDataSource()
        source.queryHandler = { _ in throw Self.internalError }
        source.listPinboardsHandler = { throw Self.internalError }
        let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
        var notices = [HUDNotice]()
        model.onShowHUD = { notices.append($0) }
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.lastQueryError != nil && !notices.isEmpty }
        #expect(model.lastQueryError == "无法加载卡片，请重试")
        #expect(notices == [.init(message: "无法读取分组，请稍后重试")])
    }
}
