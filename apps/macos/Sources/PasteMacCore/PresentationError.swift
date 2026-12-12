import Foundation
import OSLog
import PasteCoreBridge

/// Only app-authored messages cross the presentation boundary. In particular,
/// UniFFI's LocalizedError uses String(reflecting:) and can include full paths,
/// database diagnostics and implementation details.
struct PresentationError: LocalizedError {
    enum Operation: String {
        case openDatabase = "无法打开剪贴板数据库，请检查数据目录和访问权限。"
        case readSettings = "无法读取设置，请稍后重试。"
        case saveSettings = "未能保存设置，请重试。"
        case shortcut = "未能保存快捷键，请重试。"
        case imageSearch = "未能更改图片文字搜索设置，请重试。"
        case clearHistory = "无法清空历史记录，请稍后重试。"
        case capture = "无法更改剪贴板记录状态，请重试。"
        case webPreview = "请稍后再试"
    }

    let message: String
    var errorDescription: String? { message }

    init(_ error: any Error, during operation: Operation) {
        Logger.paste.error("\(operation.rawValue, privacy: .public) \(String(reflecting: error), privacy: .private)")
        switch error {
        case PasteError.UnsupportedSchema:
            message = "当前版本的 Paste 无法打开这份剪贴板数据库。原数据已保留，请使用创建它的版本打开。"
        case let shortcut as HotkeyShortcut.Failure:
            message = shortcut.errorDescription ?? operation.rawValue
        case let settings as SettingsFailure:
            message = settings.errorDescription ?? operation.rawValue
        case let pin as HistoryClearAction.PinFailure:
            message = pin.errorDescription ?? operation.rawValue
        case let network as URLError where operation == .webPreview:
            switch network.code {
            case .notConnectedToInternet, .networkConnectionLost: message = "请检查网络连接"
            case .timedOut: message = "网页响应超时，请稍后再试"
            default: message = operation.rawValue
            }
        default:
            message = operation.rawValue
        }
    }
}

extension PanelEdit {
    func failureNotice(for error: any Error) -> HUDNotice {
        if case PasteError.NotFound = error {
            switch self {
            case .update, .deleteBoard, .orderBoards:
                return HUDNotice(message: "分组已不存在，请重新选择")
            case .rename, .deletePermanently, .removeReference(_, nil, _),
                 .batch(_, .removeFromHistory), .batch(_, .deletePermanently):
                return HUDNotice(message: "卡片已不存在，请重新选择")
            default:
                return HUDNotice(message: "卡片或分组已不存在，请重新选择")
            }
        }
        if case PasteError.InvalidInput = error {
            switch self {
            case let .create(name, _, _), let .update(_, .some(name), _):
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return HUDNotice(message: "分组名称不能为空") }
                if trimmed.unicodeScalars.count > 24 { return HUDNotice(message: "分组名称最多 24 字") }
            case let .rename(_, .some(title)) where title.unicodeScalars.count > 120:
                return HUDNotice(message: "卡片标题最多 120 字")
            case .removeReference(_, _, true): return .lastReferenceProtected
            case let .batch(_, .removeFromHistory(retained)) where !retained.isEmpty,
                 let .batch(_, .setPinboards(_, _, retained)) where !retained.isEmpty:
                return .lastReferenceProtected
            default: break
            }
        }
        let message: String = switch self {
        case .create: "未能新建分组，请重试"
        case .update(_, _, .some): "未能更改分组颜色，请重试"
        case .update: "未能重命名分组，请重试"
        case .deleteBoard: "未能删除分组，请重试"
        case .orderBoards: "未能保存分组顺序，请重试"
        case .pin, .batch(_, .setPinboards): "未能更新卡片所属分组，请重试"
        case .move, .batch(_, .move): "未能保存卡片顺序，请重试"
        case .rename: "未能保存卡片标题，请重试"
        case .removeReference(_, nil, _), .batch(_, .removeFromHistory): "未能从历史移除卡片，请重试"
        case .removeReference: "未能从分组移出卡片，请重试"
        case .deletePermanently, .batch(_, .deletePermanently): "未能删除卡片，请重试"
        }
        return HUDNotice(message: message)
    }
}
