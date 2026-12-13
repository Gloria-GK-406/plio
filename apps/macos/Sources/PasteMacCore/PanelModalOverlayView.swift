import AppKit
import PasteCoreBridge
import SwiftUI

enum ModalAnchor: Hashable {
    case create, deck(DeckSelection), card(String), cardTitle(String)
}

struct ModalAnchors: PreferenceKey {
    static let defaultValue: [ModalAnchor: Anchor<CGRect>] = [:]
    static func reduce(value: inout [ModalAnchor: Anchor<CGRect>], nextValue: () -> [ModalAnchor: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

extension View {
    func modalAnchor(_ key: ModalAnchor) -> some View {
        anchorPreference(key: ModalAnchors.self, value: .bounds) { [key: $0] }
    }
}

extension PanelModal {
    var anchor: ModalAnchor {
        switch self {
        case let .batch(batch): batch.ids.last.map(ModalAnchor.card) ?? .create
        case .createPinboard, .editContent: .create
        case let .editPinboard(board), let .confirmDeletePinboard(board): .deck(.pinboard(id: board.id))
        case let .renameCard(id, _): .cardTitle(id)
        }
    }
}

struct PanelModalOverlayView: View {
    let model: PanelViewModel
    let modal: PanelModal
    @State private var name: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(model: PanelViewModel, modal: PanelModal) {
        self.model = model
        self.modal = modal
        if case let .editPinboard(board) = modal { _name = State(initialValue: board.name) }
        else { _name = State(initialValue: "") }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var exceedsLimit: Bool { trimmed.unicodeScalars.count > 24 }
    private var valid: Bool { !exceedsLimit && !trimmed.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case let .confirmDeletePinboard(board) = modal {
                Text("删除分组？").font(.headline)
                Text("将从「\(board.name)」移出 \(board.itemCount) 张卡片。仅保存在此分组的卡片会被删除，历史与其他分组中的卡片会保留。")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("重命名分组").font(.headline)
                ModalTextField(text: $name, placeholder: "分组名称（最多 24 字）",
                               submit: submit, cancel: close)
                    .frame(height: 25)
                if exceedsLimit {
                    Text("分组名称最多 24 字")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                Spacer()
                Button("取消", action: close)
                if case .confirmDeletePinboard = modal {
                    Button("删除", role: .destructive, action: submit).keyboardShortcut(.defaultAction)
                } else {
                    Button("保存", action: submit).buttonStyle(.borderedProminent).disabled(!valid)
                }
            }
        }
        .padding(16)
        .frame(width: 290)
        .background {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            // Form fields sit directly above other text. Keep contrast even without glass compositing.
            PanelGlassBackground(shape: shape)
                .background(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.92), in: shape)
        }
    }

    private func close() { model.dispatch(.closeModal) }

    private func submit() {
        switch modal {
        case let .editPinboard(board) where valid:
            close()
            model.updatePinboard(board, name: trimmed, color: nil)
        case let .confirmDeletePinboard(board):
            close()
            model.deletePinboard(board)
        default: return
        }
    }
}

struct ModalTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let submit: () -> Void
    let cancel: () -> Void
    enum InlineStyle {
        case pinboard
        case cardTitle(size: CGFloat, header: DeckCardLayout.Header)
    }
    var inline: InlineStyle?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusableSearchTextField {
        let field = FocusableSearchTextField(string: text)
        field.isSearchInteractive = true
        field.wantsFocus = true
        field.usesSingleLineMode = true
        field.placeholderString = placeholder
        if let inline {
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.selectsAllOnFocus = true
            switch inline {
            case .pinboard:
                field.font = .systemFont(ofSize: 13)
                field.setAccessibilityLabel("分组名称")
            case let .cardTitle(size, header):
                field.font = .systemFont(ofSize: size, weight: .semibold)
                field.textColor = header == .inline ? .labelColor : .white
                // Match the caret and selection to the white title on colored and image headers.
                if header != .inline { field.appearance = NSAppearance(named: .darkAqua) }
                field.setAccessibilityLabel("卡片标题")
                field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
        }
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: FocusableSearchTextField, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ModalTextField
        init(_ parent: ModalTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.insertTab(_:)) where parent.inline != nil: parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
