import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class PreviewPanelController {
    private let window = PasteNonActivatingPanel(contentRect: .zero)
    private var loadTask: Task<Void, Never>?
    private(set) var detail: ItemDetail?
    var isVisible: Bool { window.isVisible }

    func show(_ card: CardSummary, parent: NSPanel, model: PanelViewModel) {
        hide()
        let screen = parent.screen?.visibleFrame ?? parent.frame
        let size = CGSize(width: min(700, screen.width - 32), height: min(470, screen.height - 32))
        window.setFrame(
            NSRect(
                x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                width: size.width, height: size.height), display: false)
        window.onCommandKey = (parent as? PasteNonActivatingPanel)?.onCommandKey
        window.interceptKey = { [weak model] event in
            guard [UInt16(kVK_Space), UInt16(kVK_Escape)].contains(event.keyCode) else { return false }
            model?.dispatch(.closePreview)
            return true
        }
        let glass = NSGlassEffectView()
        glass.cornerRadius = 22
        glass.contentView = NSHostingView(
            rootView: PreviewModalView(card: card, controller: self, model: model))
        window.contentView = glass
        parent.addChildWindow(window, ordered: .above)
        window.level = .init(rawValue: parent.level.rawValue + 1)
        window.makeKeyAndOrderFront(nil)
        loadTask = Task { [weak self] in
            do {
                repeat {
                    let value: ItemDetail
                    if card.kind == .files {
                        value = .files(files: try await model.fileStatus(for: card.id).refresh())
                    } else {
                        value = try await model.dataSource.loadItemDetail(id: card.id)
                    }
                    try Task.checkCancellation()
                    self?.detail = value
                    guard card.kind == .files else { return }
                    try await Task.sleep(for: FileAvailability.freshness)
                } while !Task.isCancelled
            } catch {
                guard !Task.isCancelled else { return }
                model.dispatch(.closePreview)
                model.presentHUD(.init(message: "无法读取该条记录"))
            }
        }
    }

    func hide() {
        loadTask?.cancel()
        loadTask = nil
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        window.contentView = nil
        detail = nil
    }
}

private struct PreviewModalView: View {
    let card: CardSummary
    let controller: PreviewPanelController
    let model: PanelViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(card.kind.chineseLabel, systemImage: card.kind.symbolName).font(.title2.bold())
                Spacer()
                Button {
                    model.dispatch(.closePreview)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain).accessibilityLabel("关闭预览")
            }
            if let detail = controller.detail {
                content(detail)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func content(_ detail: ItemDetail) -> some View {
        switch detail {
        case .text(let text, _):
            textContent(text)
        case .image(let path, let width, let height, let format):
            PreviewImage(url: URL(fileURLWithPath: path))
            Text(
                "\(width) × \(height) · \(ByteCountFormatter.string(fromByteCount: Int64(card.byteSize), countStyle: .file)) · \(format.uppercased())"
            )
        case .files(let files):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                        HStack {
                            Image(
                                nsImage: NSWorkspace.shared.icon(
                                    for: UTType(filenameExtension: (file.path as NSString).pathExtension) ?? .item)
                            )
                            .resizable().frame(width: 24, height: 24)
                            Text(verbatim: file.path).textSelection(.enabled)
                            Spacer()
                            Text(file.exists ? "存在" : "已失效").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        case .link(let url, let domain, _, let title, let hash):
            linkContent(url: url, domain: domain, title: title, hash: hash)
        case .color(_, let color):
            let swatch = ColorSwatchFormatter(color: color)
            RoundedRectangle(cornerRadius: 12).fill(swatch.swiftUIColor)
            HStack {
                ForEach(swatch.copyValues, id: \.self) { value in
                    Button(value) { model.onCopyText(value) }.help("复制 \(value)")
                }
            }
        }
    }
    @ViewBuilder private func textContent(_ text: String) -> some View {
        ScrollView {
            Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack {
            if case .text(let characters, let lines, let rich) = card.metadata {
                Text("\(characters) 字 · \(max(1, lines)) 行")
                if let rich { Text(rich == .rtf ? "RTF" : "HTML") }
            }
            Spacer()
            Button("粘贴纯文本") { model.pasteCard(id: card.id, plainText: true) }
            Button("粘贴") { model.pasteCard(id: card.id) }
        }
    }

    @ViewBuilder private func linkContent(url: String, domain: String, title: String?, hash: String?)
        -> some View
    {
        let latest = model.cards.first { $0.id == card.id } ?? card
        let metadata: (String?, String?) =
            if case .link(_, _, let newTitle, let newHash) = latest.metadata {
                (newTitle ?? title, newHash ?? hash)
            } else { (title, hash) }
        HStack {
            if let hash = metadata.1, let url = model.dataSource.blobURL(for: hash) {
                PreviewImage(url: url).frame(width: 28, height: 28)
            }
            Text(domain).foregroundStyle(.secondary)
        }
        if let title = metadata.0 { Text(verbatim: title).font(.title2) }
        ScrollView {
            Text(verbatim: url).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        Button("在浏览器打开") { model.openLink(cardID: card.id) }
    }

}

private struct PreviewImage: View {
    let url: URL
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) { image = await ImageMemoryCache.decodeImage(at: url) }
    }
}
