import AppKit
import PasteCoreBridge
import SwiftUI

enum ModalAnchor: Hashable {
    case create, deck(DeckSelection), card(String)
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
        case let .createPinboard(cardID): cardID.map(ModalAnchor.card) ?? .create
        case let .editPinboard(board), let .confirmDeletePinboard(board): .deck(.pinboard(id: board.id))
        case let .renameCard(id, _): .card(id)
        }
    }

    var heading: String {
        switch self {
        case .createPinboard: "新建分组"
        case .editPinboard: "编辑分组"
        case .confirmDeletePinboard: "删除分组？"
        case .renameCard: "重命名卡片"
        }
    }
}

struct PanelModalOverlayView: View {
    let model: PanelViewModel
    let modal: PanelModal
    @State private var name: String
    @State private var color: PinboardColor
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(model: PanelViewModel, modal: PanelModal) {
        self.model = model
        self.modal = modal
        var initialName = ""
        var initialColor = PinboardColor.next(in: model.pinboards)
        switch modal {
        case let .editPinboard(board): initialName = board.name; initialColor = board.color
        case let .renameCard(_, title): initialName = title ?? ""
        default: break
        }
        _name = State(initialValue: initialName)
        _color = State(initialValue: initialColor)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var editsBoard: Bool {
        switch modal {
        case .createPinboard, .editPinboard: true
        default: false
        }
    }
    private var lengthLimit: Int { editsBoard ? 24 : 120 }
    private var exceedsLimit: Bool { trimmed.unicodeScalars.count > lengthLimit }
    private var valid: Bool { !exceedsLimit && (!editsBoard || !trimmed.isEmpty) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(modal.heading).font(.headline)
            if case let .confirmDeletePinboard(board) = modal {
                Text("将从「\(board.name)」移出 \(board.itemCount) 张卡片。仅保存在此分组的卡片会被删除，历史与其他分组中的卡片会保留。")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                ModalTextField(text: $name, placeholder: editsBoard ? "分组名称（最多 24 字）" : "留空恢复默认标题",
                               submit: submit, cancel: close)
                    .frame(height: 25)
                if exceedsLimit {
                    Text(editsBoard ? "分组名称最多 24 字" : "卡片标题最多 120 字")
                        .font(.caption).foregroundStyle(.red)
                }
                if editsBoard {
                    HStack(spacing: 0) {
                        ForEach(PinboardColor.palette, id: \.self) { choice in
                            Button { color = choice } label: {
                                Circle().fill(choice.tint).frame(width: 17, height: 17)
                                    .overlay {
                                        if choice == color {
                                            Circle().strokeBorder(.primary.opacity(0.65), lineWidth: 1.5)
                                                .frame(width: 23, height: 23)
                                            Image(systemName: "checkmark").font(.caption2.bold())
                                                .foregroundStyle(choice == .yellow ? Color.black : Color.white)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityLabel(choice.label)
                            .accessibilityAddTraits(color == choice ? .isSelected : [])
                        }
                    }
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
        guard valid else { return }
        close()
        switch modal {
        case let .createPinboard(id): model.createPinboard(name: trimmed, color: color, pinCardID: id)
        case let .editPinboard(board): model.updatePinboard(board, name: trimmed, color: color)
        case let .confirmDeletePinboard(board): model.deletePinboard(board)
        case let .renameCard(id, _): model.renameCard(id: id, title: trimmed.isEmpty ? nil : trimmed)
        }
    }
}

private struct ModalTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusableSearchTextField {
        let field = FocusableSearchTextField(string: text)
        field.isSearchInteractive = true
        field.wantsFocus = true
        field.usesSingleLineMode = true
        field.placeholderString = placeholder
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
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
