import AppKit
import SwiftUI

/// Owns the persistent `NSTextField` mounted inside the panel so the very first printable
/// keystroke in browsing mode can synchronously enable, focus, and forward the raw
/// `NSEvent` through `NSTextInputContext` (preserving Chinese IME pinyin composition).
@MainActor
@Observable final class SearchFieldBridge {
    var caretOffset: CGFloat = 0
    var capsuleFrame: CGRect = .zero
    var suggestionsFrame: CGRect = .zero
    let field: FocusableSearchTextField

    init() {
        field = FocusableSearchTextField(string: "")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13, weight: .regular)
        field.textColor = .labelColor
        field.lineBreakMode = .byTruncatingHead
        field.usesSingleLineMode = true
        field.isSearchInteractive = false
        field.applyInteractiveState()
    }

    @discardableResult
    func focus(in window: NSWindow) -> NSTextView? {
        field.isSearchInteractive = true
        field.wantsFocus = true
        window.contentView?.layoutSubtreeIfNeeded()
        guard field.window === window,
              window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else {
            return nil
        }
        let end = (field.stringValue as NSString).length
        editor.selectedRange = NSRange(location: end, length: 0)
        return editor
    }

    @discardableResult
    func focusAndForward(event: NSEvent, in window: NSWindow, query: String) -> Bool {
        synchronizeText(query)
        guard let editor = focus(in: window) else { return false }
        if let context = editor.inputContext, context.handleEvent(event) {
            return true
        }
        editor.keyDown(with: event)
        return true
    }

    func synchronizeText(_ text: String) {
        let editor = field.currentEditor() as? NSTextView
        guard editor?.hasMarkedText() != true, field.stringValue != text else { return }
        field.stringValue = text
        editor?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    func resignFocus(in window: NSWindow) {
        field.wantsFocus = false
        field.isSearchInteractive = false
        let editor = field.currentEditor()
        if window.firstResponder === field || (editor != nil && window.firstResponder === editor) {
            window.makeFirstResponder(nil)
        }
    }
}

@MainActor
final class FocusableSearchTextField: NSTextField {
    var isSearchInteractive = false {
        didSet {
            guard isSearchInteractive != oldValue else { return }
            applyInteractiveState()
        }
    }
    var wantsFocus = false
    var selectsAllOnFocus = false

    override var acceptsFirstResponder: Bool {
        isSearchInteractive && super.acceptsFirstResponder
    }

    override var canBecomeKeyView: Bool {
        isSearchInteractive && super.canBecomeKeyView
    }

    func applyInteractiveState() {
        isEditable = isSearchInteractive
        isSelectable = isSearchInteractive
        refusesFirstResponder = !isSearchInteractive
        if !isSearchInteractive {
            wantsFocus = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard wantsFocus, isSearchInteractive, window != nil else { return }
        Task { @MainActor [weak self] in
            self?.syncFocusIfNeeded()
        }
    }

    func syncFocusIfNeeded() {
        guard let window else { return }
        let currentlyFocused = isCurrentlyFocused(in: window)
        let shouldFocus = wantsFocus && isSearchInteractive
        if shouldFocus, !currentlyFocused {
            focusEditor(in: window)
        } else if !shouldFocus, currentlyFocused {
            window.makeFirstResponder(nil)
        }
    }

    private func isCurrentlyFocused(in window: NSWindow) -> Bool {
        if window.firstResponder === self { return true }
        guard let editor = currentEditor() else { return false }
        return window.firstResponder === editor
    }

    private func focusEditor(in window: NSWindow) {
        window.makeFirstResponder(self)
        guard let activeEditor = currentEditor() else { return }
        let end = (stringValue as NSString).length
        activeEditor.selectedRange = selectsAllOnFocus
            ? NSRange(location: 0, length: end)
            : NSRange(location: end, length: 0)
    }
}

/// AppKit `NSTextField` bridge with explicit Chinese IME (`hasMarkedText()`) protection.
/// While IME composition is active, `Enter`, `Tab`, `Esc`, arrow keys, and `Backspace`
/// are left to AppKit's input manager so candidate selection never triggers paste or token actions.
struct SearchTokenField: NSViewRepresentable {
    let bridge: SearchFieldBridge
    let currentText: () -> String
    let isFocused: Bool
    let hasHighlightedSuggestion: Bool
    let onTextChange: (String) -> Void
    let onMoveSuggestion: (Int) -> Void
    let onMoveSelection: (Int) -> Void
    let onCommitSuggestion: (Bool) -> Void
    let onConfirmPrimary: (_ modifiers: NSEvent.ModifierFlags, _ hasMarkedText: Bool) -> Void
    let onBackspaceWhenEmpty: (Bool) -> Void
    let onEscape: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> FocusableSearchTextField {
        let field = bridge.field
        field.delegate = context.coordinator
        field.isSearchInteractive = isFocused
        field.wantsFocus = isFocused
        return field
    }

    func updateNSView(_ nsView: FocusableSearchTextField, context: Context) {
        context.coordinator.parent = self
        nsView.delegate = context.coordinator
        nsView.isSearchInteractive = isFocused
        nsView.wantsFocus = isFocused

        // AppKit owns the live buffer, including the interval before the
        // delegate publishes an edit. Only explicit search commands may replace
        // it. When mounting, read the current query instead of the render snapshot.
        if nsView.currentEditor() == nil {
            bridge.synchronizeText(currentText())
        }
        nsView.syncFocusIfNeeded()
        context.coordinator.observeEditor(nsView.currentEditor())
        context.coordinator.scheduleCaretUpdate()
    }

    static func dismantleNSView(_ nsView: FocusableSearchTextField, coordinator: Coordinator) {
        coordinator.observeEditor(nil)
        if nsView.delegate === coordinator {
            nsView.delegate = nil
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchTokenField

        init(parent: SearchTokenField) {
            self.parent = parent
        }

        private weak var observedEditor: NSText?

        func observeEditor(_ editor: NSText?) {
            guard editor !== observedEditor else { return }
            NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification, object: observedEditor)
            observedEditor = editor
            if let editor {
                NotificationCenter.default.addObserver(self, selector: #selector(scheduleCaretUpdate),
                    name: NSTextView.didChangeSelectionNotification, object: editor)
            }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            observeEditor(parent.bridge.field.currentEditor())
            scheduleCaretUpdate()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            observeEditor(nil)
        }

        @objc func scheduleCaretUpdate() {
            // Wait for AppKit to position/scroll the field editor after the input or layout change.
            Task { @MainActor [weak self] in
                guard let bridge = self?.parent.bridge, let window = bridge.field.window,
                      let editor = bridge.field.currentEditor() as? NSTextView else { return }
                let range = NSRange(location: editor.selectedRange().location, length: 0)
                let screenRect = editor.firstRect(forCharacterRange: range, actualRange: nil)
                let rect = bridge.field.convert(window.convertFromScreen(screenRect), from: nil)
                let x = min(max(0, rect.minX), bridge.field.bounds.width)
                if bridge.caretOffset != x { bridge.caretOffset = x }
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            scheduleCaretUpdate()
            guard let field = obj.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return
            }
            parent.onTextChange(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if handleEditingCommand(commandSelector, isEmpty: textView.string.isEmpty) {
                return true
            }
            return handleNavigationCommand(commandSelector)
        }

        private var hasTextNavigationModifier: Bool {
            guard let flags = NSApp.currentEvent?.modifierFlags else { return false }
            return !flags.intersection([.shift, .option, .command, .control]).isEmpty
        }

        private func handleEditingCommand(_ selector: Selector, isEmpty: Bool) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                let modifiers: NSEvent.ModifierFlags = if let event = NSApp.currentEvent, event.type == .keyDown {
                    event.modifierFlags
                } else {
                    selector == #selector(NSResponder.insertLineBreak(_:)) ? .shift : []
                }
                parent.onConfirmPrimary(modifiers, false)
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onCommitSuggestion(false)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape(false)
                return true
            case #selector(NSResponder.deleteBackward(_:)) where isEmpty:
                parent.onBackspaceWhenEmpty(false)
                return true
            default:
                return false
            }
        }

        private func handleNavigationCommand(_ selector: Selector) -> Bool {
            let canSwitchCards = !parent.hasHighlightedSuggestion && !hasTextNavigationModifier
            switch selector {
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveSuggestion(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveSuggestion(-1)
                return true
            case #selector(NSResponder.moveLeft(_:)) where canSwitchCards:
                parent.onMoveSelection(-1)
                return true
            case #selector(NSResponder.moveRight(_:)) where canSwitchCards:
                parent.onMoveSelection(1)
                return true
            default:
                return false
            }
        }
    }
}
