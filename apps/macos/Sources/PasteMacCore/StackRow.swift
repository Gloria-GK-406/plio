import AppKit
import PasteCoreBridge
import SwiftUI

/// The row is a drag surface, never a selectable list cell or text field.
@MainActor
final class StackRow: NSView {
    let id: UInt64
    private let controller: PasteStackController
    private let host: NSHostingView<StackRowBody>
    private var reading: Task<Void, Never>?
    private var readingID: String?
    private var text: String?
    private(set) var measuredHeight: CGFloat = 0
    private var removing = false
    var isReflowing: Bool { layer?.animation(forKey: "stackReflow") != nil }
    var card: CardSummary? { host.rootView.entry.card }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(_ entry: PasteStackSession.Entry, controller: PasteStackController, images: ImageMemoryCache) {
        id = entry.id
        self.controller = controller
        host = NSHostingView(rootView: StackRowBody(entry: entry, images: images, blobURL: controller.blobURL))
        super.init(frame: .zero)
        wantsLayer = true
        host.sizingOptions = [.intrinsicContentSize]
        addSubview(host)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func configure(_ entry: PasteStackSession.Entry, index: Int) {
        removing = false
        let session = controller.session
        let changed = card != entry.card || entry.isUnavailable != host.rootView.entry.isUnavailable
        if changed {
            reading?.cancel()
            readingID = nil
            text = nil
        }
        var body = host.rootView
        body.entry = entry
        body.fullText = text
        body.leading = index == 0 && session.phase == .running
        body.paused = session.phase == .paused
        if changed || measuredHeight == 0 || host.rootView.fullText != text ||
            body.leading != host.rootView.leading ||
            body.paused != host.rootView.paused {
            host.rootView = body
            measuredHeight = max(StackLayout.minRowHeight, ceil(host.intrinsicContentSize.height))
        }
        guard let card, readingID == nil, case let .text(characters, _, _) = card.metadata,
              characters > card.previewText.unicodeScalars.count else { return }
        readingID = card.id
        reading = Task { [weak self, engine = controller.engine] in
            guard case let .text(value, _) = try? await engine.readDetail(id: card.id),
                  !Task.isCancelled, let self, self.card?.id == card.id,
                  self.controller.session.references[self.id] == card.id, !self.removing else { return }
            self.text = value
            _ = self.controller.present()
        }
    }

    override func layout() {
        super.layout()
        host.frame = bounds
    }

    func retire() {
        removing = true
        reading?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !removing, !isReflowing, super.hitTest(point) != nil else { return nil }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let session = controller.session
        guard session.delivery == nil, let index = session.entries.firstIndex(where: { $0.id == id }) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, delta) in [("上移", -1), ("下移", 1)] {
            let action = CardMenuItem(title) { [id] in session.move(id, to: index + delta) }
            action.isEnabled = session.entries.indices.contains(index + delta)
            menu.addItem(action)
        }
        menu.addItem(.separator())
        menu.addItem(CardMenuItem("移除") { [id] in session.remove(id) })
        return menu
    }

    override func mouseDown(with event: NSEvent) { (superview as? StackDocument)?.press(self, event: event) }
    override func mouseDragged(with event: NSEvent) { (superview as? StackDocument)?.drag(event) }
    override func mouseUp(with event: NSEvent) { (superview as? StackDocument)?.releasePress() }
    isolated deinit { reading?.cancel() }
}

private struct StackRowBody: View {
    var entry: PasteStackSession.Entry
    let images: ImageMemoryCache
    let blobURL: (String) -> URL?
    var fullText: String?
    var leading = false
    var paused = false
    @State private var thumbnail: NSImage?

    var body: some View {
        content
            .font(.system(size: 14))
            .textSelection(.disabled)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, entry.card?.kind == .image ? 6 : 12)
            .padding(.trailing, entry.card?.kind == .image ? 6 : 32)
            .padding(.vertical, entry.card?.kind == .image ? 6 : 11)
            .frame(width: StackLayout.listWidth, alignment: .leading)
            .frame(minHeight: StackLayout.minRowHeight, alignment: .leading)
            .background(.primary.opacity(leading ? 0.105 : 0.045), in: .rect(cornerRadius: 13))
            .opacity(paused ? 0.62 : 1)
    }

    @ViewBuilder private var content: some View {
        if let card = entry.card {
            switch card.metadata {
            case .text:
                Text(verbatim: fullText ?? card.previewText).lineSpacing(3)
            case let .color(color):
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(ColorSwatchFormatter(color: color).swiftUIColor)
                        .frame(width: 24, height: 24)
                    Text(verbatim: card.previewText).monospaced()
                }
            case let .link(domain, _, title, hash):
                attachment(title: LinkLabel.headline(title, domain: domain, fallback: card.previewText),
                           subtitle: LinkLabel.domain(domain)) {
                    LinkFavicon(url: hash.flatMap(blobURL), images: images, side: 26)
                }
            case let .files(count, name):
                let format = (name as NSString).pathExtension.uppercased()
                attachment(title: name, subtitle: count > 1 ? "\(count) 个文件" : (format.isEmpty ? "文件" : format)) {
                    Image(systemName: "doc.fill").font(.system(size: 23)).foregroundStyle(.red).frame(width: 26)
                }
            case let .image(width, height, _):
                ZStack {
                    if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFill() }
                    else { Label("\(width) × \(height)", systemImage: "photo").foregroundStyle(.secondary) }
                }
                .frame(width: StackLayout.listWidth - 12, height: 99)
                .clipShape(.rect(cornerRadius: 11))
                .task(id: card.thumbnailPath) {
                    guard let path = card.thumbnailPath else { return }
                    let image = await images.loadImage(at: URL(fileURLWithPath: path))
                    if !Task.isCancelled { thumbnail = image }
                }
            }
        } else {
            Text(entry.isUnavailable ? "此项已失效" : "正在准备…").foregroundStyle(.secondary)
        }
    }

    private func attachment(title: String, subtitle: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 10) {
            icon()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).fontWeight(.medium)
                Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
