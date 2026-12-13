import AppKit
import Carbon.HIToolbox
import PasteCoreBridge

private final class DraftTextView: NSTextView {
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.writablePasteboardTypes + [.pasteSelfOrigin]
    }

    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .pasteSelfOrigin { return board.setData(Data(), forType: type) }
        return super.writeSelection(to: board, type: type)
    }
}

@MainActor
final class ContentEditor: NSObject, NSTextViewDelegate {
    let window = PasteNonActivatingPanel(contentRect: .zero)
    let textView: NSTextView = DraftTextView(usingTextLayoutManager: true)
    let saveButton = NSButton(title: "保存", target: nil, action: nil)
    let message = NSTextField(labelWithString: "")
    private(set) var formatButtons: [NSButton] = []
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let source: any ContentEditing
    enum Event {
        case historyChanged
        case finished(CardSummary?)
    }

    private let onEvent: (ContentEditor, Event) -> Void
    private let link: Bool
    private var original: NSAttributedString?
    private var version: ContentVersion?
    private var load: Task<Void, Never>?

    init(card: CardSummary, source: any ContentEditing, parent: NSPanel, onEvent: @escaping (ContentEditor, Event) -> Void) {
        self.source = source
        self.onEvent = onEvent
        link = card.kind == .link
        super.init()
        configure(parent: parent)
        load = Task { [weak self] in
            do {
                let content = try await source.loadEditable(id: card.id)
                try Task.checkCancellation()
                self?.display(content)
            } catch {
                guard !Task.isCancelled, let self else { return }
                if case PasteError.NotFound = error { onEvent(self, .historyChanged) }
                message.stringValue = "无法读取该条记录，请取消后重试"
            }
        }
    }

    private func configure(parent: NSPanel) {
        let size = CGSize(width: 390, height: link ? 170 : 283)
        let frame = PanelLayoutGeometry.hudFrame(for: parent.screen?.visibleFrame ?? parent.frame,
                                                 size: size, avoidingPanelFrame: parent.frame)
        window.setFrame(frame, display: false)
        window.title = link ? "编辑链接" : "编辑文本"
        window.hasShadow = true
        window.isMovable = true
        window.isMovableByWindowBackground = true
        window.sharingType = parent.sharingType
        window.interceptKey = { [weak self] event in self?.handle(event) ?? false }
        window.onCommandKey = window.interceptKey
        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
        glass.cornerRadius = 17
        let body = NSView(frame: glass.bounds)
        addToolbar(to: body)
        addTextView(to: body)
        glass.contentView = body
        window.contentView = glass
        window.initialFirstResponder = textView
        parent.addChildWindow(window, ordered: .above)
        window.level = PanelLayoutGeometry.hudWindowLevel
        window.makeKeyAndOrderFront(nil)
    }

    private func addToolbar(to body: NSView) {
        let y = body.bounds.height - 33
        cancelButton.frame = NSRect(x: 8, y: y, width: 60, height: 27)
        saveButton.frame = NSRect(x: 322, y: y, width: 60, height: 27)
        for button in [cancelButton, saveButton] {
            button.target = self
            button.bezelStyle = .rounded
            body.addSubview(button)
        }
        cancelButton.action = #selector(cancel)
        saveButton.action = #selector(save)
        saveButton.bezelColor = .controlAccentColor
        saveButton.isEnabled = false
        guard !link else { return }
        for (index, format) in TextFormat.allCases.enumerated() {
            let icon = NSImage(systemSymbolName: format.rawValue, accessibilityDescription: format.label)!
            let button = NSButton(image: icon, target: self, action: #selector(formatClicked))
            button.bezelStyle = .accessoryBarAction
            button.isBordered = false
            button.toolTip = format.label
            button.frame = NSRect(x: 120 + index * 39, y: Int(y), width: 33, height: 27)
            formatButtons.append(button)
            body.addSubview(button)
        }
    }

    private func addTextView(to body: NSView) {
        let scroll = NSScrollView(frame: NSRect(x: 5, y: 5, width: 380, height: body.bounds.height - 44))
        scroll.hasVerticalScroller = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.masksToBounds = true
        textView.frame = scroll.contentView.bounds
        textView.isEditable = false
        textView.isRichText = !link
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.setAccessibilityLabel(window.title)
        scroll.documentView = textView
        body.addSubview(scroll)
        message.frame = NSRect(x: 14, y: 10, width: 360, height: 18)
        message.textColor = .systemRed
        message.backgroundColor = .textBackgroundColor
        message.font = .systemFont(ofSize: 12)
        body.addSubview(message)
    }

    private func display(_ content: EditableContent) {
        version = content.version
        let initial: NSAttributedString
        switch content.detail {
        case let .text(text, rich): initial = TextFormat.decode(text, rich: rich)
        case let .link(url, _, _, _, _): initial = TextFormat.decode(url, rich: nil)
        default: return
        }
        original = initial
        textView.textStorage?.setAttributedString(initial)
        applyTextColor()
        textView.isEditable = true
        textView.setSelectedRange(NSRange(location: link ? initial.length : 0, length: 0))
        textView.delegate = self
        updateFormats()
    }

    func dismiss() {
        load?.cancel()
        window.orderOut(nil)
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if Int(event.keyCode) == kVK_Escape {
            cancel()
            return true
        }
        return PastePanelController.handleTextEditing(event, editor: textView) || command(event)
    }

    private func command(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.shortcutFlags == .command else { return false }
        switch Int(event.keyCode) {
        case kVK_ANSI_E: window.makeFirstResponder(textView)
        case kVK_ANSI_S: save()
        case kVK_ANSI_B: toggle(.bold)
        case kVK_ANSI_I: toggle(.italic)
        case kVK_ANSI_U: toggle(.underline)
        default: return false
        }
        return true
    }

    private var selectionStyles: Set<TextFormat> {
        let range = textView.selectedRange()
        let attributes = range.length == 0 ? textView.typingAttributes :
            textView.attributedString().attributes(at: range.location, effectiveRange: nil)
        return TextFormat.styles(attributes)
    }

    func textViewDidChangeSelection(_ notification: Notification) { updateFormats() }

    private func updateFormats() {
        let selected = selectionStyles
        for (format, button) in zip(TextFormat.allCases, formatButtons) {
            button.state = selected.contains(format) ? .on : .off
            button.contentTintColor = button.state == .on ? .controlAccentColor : .labelColor
        }
    }

    @objc private func formatClicked(_ button: NSButton) {
        guard let index = formatButtons.firstIndex(of: button) else { return }
        toggle(TextFormat.allCases[index])
    }

    private func toggle(_ format: TextFormat) {
        guard !link, textView.isEditable, !textView.hasMarkedText() else { return }
        let selection = textView.selectedRange()
        var current = selectionStyles
        if selection.length == 0 {
            current.formSymmetricDifference([format])
            textView.typingAttributes = TextFormat.attributes(current)
        } else {
            let selected = textView.attributedString().attributedSubstring(from: selection)
            let changed = TextFormat.normalized(selected, toggle: format, enabled: !current.contains(format))
            textView.insertText(changed, replacementRange: selection)
            textView.setSelectedRange(selection)
        }
        window.makeFirstResponder(textView)
        updateFormats()
    }

    // Keep the adaptive foreground out of text storage, undo and exported RTF.
    private func applyTextColor() {
        guard let layout = textView.textLayoutManager else { return }
        layout.addRenderingAttribute(.foregroundColor, value: NSColor.textColor, for: layout.documentRange)
    }

    func textDidChange(_ notification: Notification) {
        applyTextColor()
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        message.stringValue = validationMessage(text)
        message.drawsBackground = !message.stringValue.isEmpty
        saveButton.isEnabled = message.stringValue.isEmpty && changed(text)
    }

    private func changed(_ trimmed: String) -> Bool {
        guard let original else { return false }
        if link { return trimmed != original.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard textView.string.utf16.elementsEqual(original.string.utf16) else { return true }
        return !TextFormat.normalized(textView.attributedString()).isEqual(to: original)
    }

    private func validationMessage(_ text: String) -> String {
        if text.isEmpty { return "内容不能为空" }
        guard link else { return "" }
        guard let url = LinkWebPreviewView.previewableURL(from: text),
              url.host?.isEmpty == false,
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              (0...65535).contains(url.port ?? 0) else { return "请输入完整的 http 或 https 网址" }
        return ""
    }

    @objc private func cancel() {
        if cancelButton.isEnabled { onEvent(self, .finished(nil)) }
    }

    @objc private func save() {
        guard saveButton.isEnabled, !textView.hasMarkedText(), let version else { return }
        let text = textView.string
        setSaving(true)
        Task {
            do {
                let rich = link ? nil : try TextFormat.payload(TextFormat.normalized(textView.attributedString()))
                let card = try await source.editItem(version: version, text: text, rich: rich)
                onEvent(self, .finished(card))
            } catch {
                if case PasteError.EditConflict = error { onEvent(self, .historyChanged) }
                setSaving(false)
                message.stringValue = Self.failure(error)
                message.drawsBackground = true
                window.makeFirstResponder(textView)
            }
        }
    }

    private func setSaving(_ saving: Bool) {
        cancelButton.isEnabled = !saving
        saveButton.isEnabled = !saving
        textView.isEditable = !saving
        for button in formatButtons { button.isEnabled = !saving }
    }

    static func failure(_ error: Error) -> String {
        switch error {
        case TextFormat.EncodingError.lossy: "含有无法无损保存的字符，请检查正文"
        case PasteError.EditConflict: "卡片已更改或删除，请重新打开"
        case PasteError.DuplicateContent: "已有相同内容的卡片"
        case PasteError.ContentTooLarge: "内容超出单条记录大小限制"
        case PasteError.InvalidInput: "请检查内容或网址"
        default: "未能保存更改，请重试"
        }
    }
}
