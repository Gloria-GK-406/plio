import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum PreviewPopoverGeometry {
    private static let horizontalMargin: CGFloat = 16
    static let cornerRadius: CGFloat = 16
    static let arrowWidth: CGFloat = 28
    static let arrowHeight: CGFloat = 13
    static let headerHeight: CGFloat = 38
    static let footerHeight: CGFloat = 34
    static let chromeHeight: CGFloat = headerHeight + footerHeight + 2
    static let contentHorizontalInset: CGFloat = 8
    static let imagePadding: CGFloat = 10
    static let shadowInsetHorizontal: CGFloat = 26
    static let shadowInsetTop: CGFloat = 26
    static let shadowInsetBottom: CGFloat = 18

    struct Placement: Equatable {
        let windowFrame: CGRect
        let bubbleSize: CGSize
        let arrowX: CGFloat
        let imageDisplaySize: CGSize?
    }

    static func placement(
        visibleFrame: CGRect,
        anchorRect: CGRect?,
        parentFrame: CGRect,
        metadata: CardMetadata? = nil,
        backingScale: CGFloat = 2,
        selectedCardLift: CGFloat = 0
    ) -> Placement {
        let topMargin: CGFloat = 16
        let maxBubbleWidth = max(320, visibleFrame.width - horizontalMargin * 2)

        let anchorMidX = anchorRect?.midX ?? parentFrame.midX
        // Account for the selected card's upward hover/selection lift so the arrow tip rests right on its blue border.
        let anchorTopY = anchorRect.map { $0.maxY + selectedCardLift } ?? (parentFrame.maxY + 2)

        let availableAbove = visibleFrame.maxY - anchorTopY - arrowHeight - topMargin
        let maxBubbleHeight = max(chromeHeight + 1, availableAbove)

        let (bubbleWidth, bubbleHeight, imageDisplaySize) = preferredBubbleSize(
            metadata: metadata,
            visibleFrame: visibleFrame,
            maxBubbleWidth: maxBubbleWidth,
            maxBubbleHeight: maxBubbleHeight,
            availableAbove: availableAbove,
            backingScale: max(1, backingScale)
        )

        let (windowX, arrowX) = horizontalPosition(
            anchorMidX: anchorMidX, bubbleWidth: bubbleWidth, visibleFrame: visibleFrame
        )
        let minTipY = visibleFrame.minY + 12
        let maxTipY = max(minTipY, visibleFrame.maxY - bubbleHeight - arrowHeight - topMargin)
        let tipY = min(max(anchorTopY, minTipY), maxTipY).rounded()

        let windowFrame = CGRect(
            x: windowX,
            y: tipY - shadowInsetBottom,
            width: bubbleWidth + shadowInsetHorizontal * 2,
            height: bubbleHeight + arrowHeight + shadowInsetTop + shadowInsetBottom
        )
        return Placement(
            windowFrame: windowFrame,
            bubbleSize: CGSize(width: bubbleWidth, height: bubbleHeight),
            arrowX: arrowX,
            imageDisplaySize: imageDisplaySize
        )
    }

    static func horizontalPosition(
        anchorMidX: CGFloat, bubbleWidth: CGFloat, visibleFrame: CGRect
    ) -> (windowX: CGFloat, arrowX: CGFloat) {
        let minBubbleX = visibleFrame.minX + horizontalMargin
        let maxBubbleX = max(minBubbleX, visibleFrame.maxX - bubbleWidth - horizontalMargin)
        let bubbleMinX = min(max(anchorMidX - bubbleWidth / 2, minBubbleX), maxBubbleX).rounded()

        let minArrowX = cornerRadius + arrowWidth / 2 + 6
        let maxArrowX = max(minArrowX, bubbleWidth - cornerRadius - arrowWidth / 2 - 6)
        let arrowX = min(max(anchorMidX - bubbleMinX, minArrowX), maxArrowX).rounded()
        return (bubbleMinX - shadowInsetHorizontal, arrowX)
    }

    private static func preferredBubbleSize(
        metadata: CardMetadata?,
        visibleFrame: CGRect,
        maxBubbleWidth: CGFloat,
        maxBubbleHeight: CGFloat,
        availableAbove: CGFloat,
        backingScale: CGFloat
    ) -> (width: CGFloat, height: CGFloat, imageDisplaySize: CGSize?) {
        switch metadata {
        case let .image(pixelWidth, pixelHeight, _) where pixelWidth > 0 && pixelHeight > 0:
            let naturalW = CGFloat(pixelWidth) / backingScale
            let naturalH = CGFloat(pixelHeight) / backingScale
            let maxContentW = min(maxBubbleWidth, max(640, (visibleFrame.width * 0.74).rounded()))
            let maxContentH = min(maxBubbleHeight - chromeHeight, (visibleFrame.height * 0.56).rounded())
            let maxImageW = max(120, maxContentW - imagePadding * 2)
            let maxImageH = max(100, maxContentH - imagePadding * 2)

            let fitScale = min(maxImageW / naturalW, maxImageH / naturalH)
            let displayScale: CGFloat
            if fitScale < 1 {
                displayScale = fitScale
            } else {
                // Modestly enlarge small snippets while keeping distinct visual proportions per image.
                displayScale = min(fitScale, 1.35)
            }
            let displayW = max(24, (naturalW * displayScale).rounded())
            let displayH = max(24, (naturalH * displayScale).rounded())

            let contentW = min(maxContentW, max(340, displayW + imagePadding * 2))
            let contentH = min(maxContentH, max(148, displayH + imagePadding * 2))
            return (contentW.rounded(), (contentH + chromeHeight).rounded(), CGSize(width: displayW, height: displayH))

        case .image:
            return (min(560, maxBubbleWidth), min(maxBubbleHeight, 380), nil)

        case .link:
            let targetW = min(maxBubbleWidth, min(920, max(640, (visibleFrame.width * 0.62).rounded())))
            let targetH = min(maxBubbleHeight, min(600, max(440, (availableAbove * 0.86).rounded())))
            return (targetW.rounded(), targetH.rounded(), nil)

        case .files:
            return (min(560, maxBubbleWidth), min(maxBubbleHeight, 360), nil)

        case .color:
            return (min(440, maxBubbleWidth), min(maxBubbleHeight, 320), nil)

        case .text, .none:
            return (min(580, maxBubbleWidth), min(440, maxBubbleHeight), nil)
        }
    }
}

@MainActor @Observable
final class PreviewPanelController {
    private var window = PasteNonActivatingPanel(contentRect: .zero)
    private var loadTask: Task<Void, Never>?
    private var presentTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var scrollObserver: NSObjectProtocol?
    private var showGeneration: UInt64 = 0
    private var mouseDownLocation: NSPoint?
    private var handledExplicitAction = false
    private var isDismissing = false
    private(set) var detail: ItemDetail?
    private(set) var raster: ImageRaster?
    private(set) var bubbleScale: CGFloat = 1
    private(set) var arrowX: CGFloat = 0
    private(set) var linkActionTitle = PreviewPanelController.openTitle(for: nil)

    var isVisible: Bool { window.isVisible && !isDismissing }
    var windowFrame: CGRect { window.frame }

    // Follow the actual window after scrolling and edge clamping, excluding the shadow and arrow.
    var bubbleFrame: CGRect {
        let frame = window.frame
        let x = PreviewPopoverGeometry.shadowInsetHorizontal
        let bottom = PreviewPopoverGeometry.shadowInsetBottom + PreviewPopoverGeometry.arrowHeight
        return CGRect(x: frame.minX + x, y: frame.minY + bottom, width: frame.width - 2 * x,
                      height: frame.height - bottom - PreviewPopoverGeometry.shadowInsetTop)
    }

    var panelForTesting: PasteNonActivatingPanel { window }

    func applySharingType(_ sharingType: NSWindow.SharingType) {
        guard window.sharingType != sharingType else { return }
        window.sharingType = sharingType
        guard window.sharingType != sharingType else { return }
        let wasVisible = window.isVisible
        let parentWindow = window.parent
        let currentFrame = window.frame
        let oldContent = window.contentView
        window.contentView = nil
        parentWindow?.removeChildWindow(window)
        window.orderOut(nil)
        let replacement = PasteNonActivatingPanel(contentRect: currentFrame)
        replacement.sharingType = sharingType
        replacement.onCommandKey = window.onCommandKey
        replacement.interceptKey = window.interceptKey
        replacement.onBeforeMouseEvent = window.onBeforeMouseEvent
        replacement.onAfterMouseEvent = window.onAfterMouseEvent
        replacement.contentView = oldContent
        window = replacement
        if wasVisible, let parentWindow {
            parentWindow.addChildWindow(window, ordered: .above)
            window.level = .init(rawValue: parentWindow.level.rawValue + 1)
            window.orderFront(nil)
        }
    }

    private func configureInput(parent: NSPanel, model: PanelViewModel) {
        window.onCommandKey = (parent as? PasteNonActivatingPanel)?.onCommandKey
        window.interceptKey = { [weak model] event in
            guard [UInt16(kVK_Space), UInt16(kVK_Escape)].contains(event.keyCode) else { return false }
            model?.dispatch(.closePreview)
            return true
        }
        window.onBeforeMouseEvent = { [weak self] event in
            guard let self, event.type == .leftMouseDown else { return false }
            self.handledExplicitAction = false
            self.mouseDownLocation = event.locationInWindow
            return false
        }
        window.onAfterMouseEvent = { [weak self, weak model] event in
            self?.handleMouseUp(event, model: model)
        }
    }

    private func handleMouseUp(_ event: NSEvent, model: PanelViewModel?) {
        guard event.type == .leftMouseUp else { return }
        defer {
            mouseDownLocation = nil
            handledExplicitAction = false
        }
        guard !handledExplicitAction, isVisible, let start = mouseDownLocation else { return }
        if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) <= 5 {
            model?.dispatch(.closePreview)
        }
    }

    private func loadDetail(for card: CardSummary, model: PanelViewModel) {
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
                    if case let .image(path, _, _, _) = value {
                        let image = try await ImageRaster.load(URL(fileURLWithPath: path))
                        try Task.checkCancellation()
                        self?.raster = image
                    }
                    if case let .link(raw, _, _, _, _) = value {
                        let app = LinkWebPreviewView.previewableURL(from: raw).flatMap {
                            NSWorkspace.shared.urlForApplication(toOpen: $0)
                        }
                        self?.linkActionTitle = Self.openTitle(for: app)
                    }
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

    private func animatePresentation() {
        let generation = showGeneration
        presentTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, !Task.isCancelled, self.showGeneration == generation, self.isVisible else { return }
            withAnimation(.spring(duration: 0.28, bounce: 0.14)) {
                self.bubbleScale = 1.0
            }
            self.animateWindowAlpha(to: 1, duration: 0.10, timing: .easeOut)
            self.presentTask = nil
        }
    }

    func performInteractiveAction(_ action: () -> Void) {
        handledExplicitAction = true
        action()
    }

    func show(
        _ card: CardSummary,
        parent: NSPanel,
        model: PanelViewModel,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        hide(animated: false)
        showGeneration &+= 1
        let screen = parent.screen?.visibleFrame ?? parent.frame
        let scale = parent.backingScaleFactor > 0
            ? parent.backingScaleFactor
            : (parent.screen?.backingScaleFactor ?? 2)
        let source = parent.contentView.flatMap { Self.findCardSourceView(in: $0, cardID: card.id) }
        let anchorRect = source.map { parent.convertToScreen($0.convert($0.bounds, to: nil)) }
        let placement = PreviewPopoverGeometry.placement(
            visibleFrame: screen,
            anchorRect: anchorRect,
            parentFrame: parent.frame,
            metadata: card.metadata,
            backingScale: scale,
            selectedCardLift: reduceMotion ? 0 : GlassCardView.selectedLift
        )

        isDismissing = false
        arrowX = placement.arrowX
        bubbleScale = reduceMotion ? 1.0 : 0.18
        applySharingType(parent.sharingType)
        window.ignoresMouseEvents = false

        configureInput(parent: parent, model: model)

        let hosting = NSHostingView(
            rootView: PreviewModalView(
                card: card,
                controller: self,
                model: model,
                placement: placement
            ).modifier(PanelGlassWindowAppearance(window: window, deck: parent))
        )
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = hosting
        parent.addChildWindow(window, ordered: .above)
        window.level = .init(rawValue: parent.level.rawValue + 1)
        window.setFrame(placement.windowFrame, display: true)
        window.alphaValue = reduceMotion ? 1 : 0
        // Keep the bottom deck as key window so its Liquid Glass tint never dims when preview opens.
        window.orderFront(nil)

        if let source, let clip = source.enclosingScrollView?.contentView {
            trackCard(source, in: clip, model: model, bubbleWidth: placement.bubbleSize.width)
        }
        if !reduceMotion { animatePresentation() }

        loadDetail(for: card, model: model)
    }

    func hide(animated: Bool = false) {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        showGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        presentTask?.cancel()
        presentTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        mouseDownLocation = nil
        handledExplicitAction = false
        window.onBeforeMouseEvent = nil
        window.onAfterMouseEvent = nil

        guard animated, window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishHide()
            return
        }

        isDismissing = true
        window.ignoresMouseEvents = true
        withAnimation(.easeIn(duration: 0.14)) {
            bubbleScale = 0.18
        }
        animateWindowAlpha(to: 0, duration: 0.14, timing: .easeIn)
        let generation = showGeneration
        dismissTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !Task.isCancelled, self.showGeneration == generation else { return }
            self.finishHide()
        }
    }

    private func animateWindowAlpha(to value: CGFloat, duration: TimeInterval, timing: CAMediaTimingFunctionName) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: timing)
            window.animator().alphaValue = value
        }
    }

    private func finishHide() {
        isDismissing = false
        dismissTask = nil
        window.ignoresMouseEvents = false
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        window.alphaValue = 1
        window.contentView = nil
        detail = nil
        raster = nil
        linkActionTitle = Self.openTitle(for: nil)
        bubbleScale = 1.0
    }

    isolated deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        loadTask?.cancel()
        presentTask?.cancel()
        dismissTask?.cancel()
    }

    static func openTitle(for application: URL?) -> String {
        guard let application else { return "在浏览器打开" }
        let name = FileManager.default.displayName(atPath: application.path)
        let displayName = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        return "在 \(displayName == "Google Chrome" ? "Chrome" : displayName) 中打开"
    }

    private func trackCard(_ source: NSView, in clip: NSClipView, model: PanelViewModel, bubbleWidth: CGFloat) {
        // The preview freezes the strip. Keep the anchor in scroll coordinates so
        // a fast scroll can still dismiss it after the lazy stack recycles the view.
        let anchor = source.convert(source.bounds, to: clip)
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self, weak clip, weak model] _ in
            MainActor.assumeIsolated {
                guard let self, let clip, let parent = clip.window, self.isVisible else { return }
                guard !anchor.intersection(clip.bounds).isEmpty else {
                    model?.dispatch(.closePreview)
                    return
                }
                let rect = parent.convertToScreen(clip.convert(anchor, to: nil))
                let position = PreviewPopoverGeometry.horizontalPosition(
                    anchorMidX: rect.midX, bubbleWidth: bubbleWidth, visibleFrame: parent.screen?.visibleFrame ?? parent.frame
                )
                if self.arrowX != position.arrowX { self.arrowX = position.arrowX }
                if self.window.frame.minX != position.windowX {
                    self.window.setFrameOrigin(CGPoint(x: position.windowX, y: self.window.frame.minY))
                }
            }
        }
    }

    private static func findCardSourceView(in view: NSView, cardID: String) -> CardDragSource.SourceView? {
        if let source = view as? CardDragSource.SourceView, source.card?.card.id == cardID {
            return source
        }
        for subview in view.subviews {
            if let match = findCardSourceView(in: subview, cardID: cardID) {
                return match
            }
        }
        return nil
    }
}

private struct PreviewBubbleShape: Shape {
    let cornerRadius: CGFloat
    let arrowX: CGFloat
    let arrowWidth: CGFloat
    let arrowHeight: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, rect.width / 2, (rect.height - arrowHeight) / 2)
        let bodyBottom = rect.maxY - arrowHeight
        let clampedArrowX = min(max(r + arrowWidth / 2 + 4, arrowX), rect.maxX - r - arrowWidth / 2 - 4)
        let arrowLeft = clampedArrowX - arrowWidth / 2
        let arrowRight = clampedArrowX + arrowWidth / 2

        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: bodyBottom - r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: bodyBottom - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: arrowRight, y: bodyBottom))
        path.addQuadCurve(
            to: CGPoint(x: clampedArrowX + 2.5, y: rect.maxY - 1.5),
            control: CGPoint(x: arrowRight - 4.5, y: bodyBottom)
        )
        path.addQuadCurve(
            to: CGPoint(x: clampedArrowX - 2.5, y: rect.maxY - 1.5),
            control: CGPoint(x: clampedArrowX, y: rect.maxY + 1.5)
        )
        path.addQuadCurve(
            to: CGPoint(x: arrowLeft, y: bodyBottom),
            control: CGPoint(x: arrowLeft + 4.5, y: bodyBottom)
        )
        path.addLine(to: CGPoint(x: rect.minX + r, y: bodyBottom))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: bodyBottom - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

private struct PreviewModalView: View {
    let card: CardSummary
    let controller: PreviewPanelController
    let model: PanelViewModel
    let placement: PreviewPopoverGeometry.Placement

    @State private var isCloseHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectiveScale: CGFloat {
        reduceMotion ? 1.0 : controller.bubbleScale
    }

    private var arrowAnchor: UnitPoint {
        UnitPoint(x: controller.arrowX / placement.bubbleSize.width, y: 1)
    }

    private var totalBubbleSize: CGSize {
        CGSize(
            width: placement.bubbleSize.width,
            height: placement.bubbleSize.height + PreviewPopoverGeometry.arrowHeight
        )
    }

    private var bubbleShape: PreviewBubbleShape {
        PreviewBubbleShape(
            cornerRadius: PreviewPopoverGeometry.cornerRadius,
            arrowX: controller.arrowX,
            arrowWidth: PreviewPopoverGeometry.arrowWidth,
            arrowHeight: PreviewPopoverGeometry.arrowHeight
        )
    }

    var body: some View {
        bubbleContent
            .scaleEffect(effectiveScale, anchor: arrowAnchor)
            .padding(.horizontal, PreviewPopoverGeometry.shadowInsetHorizontal)
            .padding(.top, PreviewPopoverGeometry.shadowInsetTop)
            .padding(.bottom, PreviewPopoverGeometry.shadowInsetBottom)
    }

    private var bubbleContent: some View {
        ZStack {
            PanelGlassBackground(shape: bubbleShape)

            VStack(spacing: 0) {
                headerBar
                if !usesInsetFrame {
                    Divider().opacity(0.24)
                }
                Group {
                    if let detail = controller.detail {
                        content(detail)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !usesInsetFrame {
                    Divider().opacity(0.24)
                }
                footerBar
            }
            .padding(.bottom, PreviewPopoverGeometry.arrowHeight)
            .clipShape(bubbleShape)
        }
        .frame(width: totalBubbleSize.width, height: totalBubbleSize.height)
    }

    private var usesInsetFrame: Bool {
        card.kind == .image || card.kind == .link || card.kind == .text
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button {
                controller.performInteractiveAction {
                    model.dispatch(.closePreview)
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(isCloseHovered ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.70))
            }
            .buttonStyle(.plain)
            .onHover { isCloseHovered = $0 }
            .accessibilityLabel("关闭预览")

            Text(card.customTitle ?? card.kind.localizedLabel)
                .lineLimit(1)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            headerActions
        }
        .padding(.horizontal, 14)
        .frame(height: PreviewPopoverGeometry.headerHeight)
    }

    @ViewBuilder
    private var headerActions: some View {
        if card.kind.supportsEditing, model.multipleSelection == nil {
            actionPill("编辑") {
                controller.performInteractiveAction { model.requestEdit(cardID: card.id) }
            }
        }
        switch card.kind {
        case .link:
            actionPill(controller.linkActionTitle) {
                controller.performInteractiveAction {
                    model.openLink(cardID: card.id)
                }
            }
        case .files:
            actionPill("在 Finder 中显示") {
                controller.performInteractiveAction {
                    model.revealInFinder(cardID: card.id)
                }
            }
        case .text, .image, .color:
            EmptyView()
        }
    }

    private func actionPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.86))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
    }

    @ViewBuilder
    private func content(_ detail: ItemDetail) -> some View {
        switch detail {
        case .text(let text, let rich):
            ScrollView {
                Text(AttributedString(TextFormat.decode(text, rich: rich)))
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(
                Color(nsColor: .textBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .modifier(PreviewContentFrame())
        case .image:
            CheckerboardBackground(isDark: colorScheme == .dark, translucent: true)
                .overlay {
                    if let raster = controller.raster {
                        Image(decorative: raster.image, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: placement.imageDisplaySize?.width, maxHeight: placement.imageDisplaySize?.height)
                            .padding(PreviewPopoverGeometry.imagePadding)
                    }
                }
                .modifier(PreviewContentFrame())
        case .files(let files):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(files.enumerated()), id: \.offset) { index, file in
                        let path = file.displayPath(at: index)
                        HStack(spacing: 10) {
                            Image(
                                nsImage: NSWorkspace.shared.icon(
                                    for: UTType(filenameExtension: (path as NSString).pathExtension) ?? .item)
                            )
                            .resizable()
                            .frame(width: 24, height: 24)
                            Text(verbatim: path)
                                .font(.system(size: 12.5))
                                .textSelection(.enabled)
                            Spacer()
                            Text(file.exists ? "存在" : (file.image == nil ? "已失效" : "可粘贴已保存的图片"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(file.exists ? Color.secondary : Color.orange)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(16)
            }
        case .link(let url, let domain, _, let title, let hash):
            let metadata = latestLinkMetadata(fallbackTitle: title, fallbackHash: hash)
            LinkWebPreviewView(
                urlString: url,
                domain: domain,
                title: metadata.0,
                faviconURL: metadata.1.flatMap { model.dataSource.blobURL(for: $0) },
                onDismiss: { model.dispatch(.closePreview) }
            )
            .modifier(PreviewContentFrame())
        case .color(_, let color):
            let swatch = ColorSwatchFormatter(color: color)
            VStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(swatch.swiftUIColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
                    )
                HStack(spacing: 8) {
                    ForEach(swatch.copyValues, id: \.self) { value in
                        Button(value) {
                            controller.performInteractiveAction {
                                model.onCopyText(value)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .help("复制 \(value)")
                    }
                }
            }
            .padding(16)
        }
    }

    private func latestLinkMetadata(fallbackTitle: String?, fallbackHash: String?) -> (String?, String?) {
        let latest = model.cards.first { $0.id == card.id } ?? card
        if case .link(_, _, let newTitle, let newHash) = latest.metadata {
            return (newTitle ?? fallbackTitle, newHash ?? fallbackHash)
        }
        return (fallbackTitle, fallbackHash)
    }

    private var footerBar: some View {
        HStack {
            Text(footerMetadataText)
                .font(.system(size: 12, weight: .regular))
                .lineLimit(1)
            Spacer()
            if !card.sourceAppName.isEmpty {
                Text(card.sourceAppName)
                    .font(.system(size: 11.5, weight: .regular))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.primary.opacity(0.65))
        .padding(.horizontal, 14)
        .frame(height: PreviewPopoverGeometry.footerHeight)
    }

    private var footerMetadataText: String {
        switch controller.detail {
        case let .image(_, width, height, format):
            return "\(width) × \(height) · \(ByteCountFormatter.string(fromByteCount: Int64(card.byteSize), countStyle: .file)) · \(format.uppercased())"
        case let .files(files):
            return "共 \(files.count) 个文件"
        case let .color(_, color):
            return color.hex.uppercased()
        case let .link(url, _, _, _, _):
            return url
        case .text, .none:
            return summaryMetadataText
        }
    }

    private var summaryMetadataText: String {
        switch card.metadata {
        case let .text(characters, lines, _):
            return "\(characters) 个字符 · \(max(1, lines)) 行"
        case let .image(width, height, format):
            return "\(width) × \(height) · \(format.uppercased())"
        case let .link(domain, _, _, _):
            return domain
        case let .files(count, _):
            return "共 \(count) 个文件"
        case let .color(color):
            return color.hex.uppercased()
        }
    }
}

private struct PreviewContentFrame: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5))
            .padding(.horizontal, PreviewPopoverGeometry.contentHorizontalInset)
    }
}

private enum WebPreviewLoadState: Equatable {
    case loading
    case loaded
    case failed(String)
}

struct LinkWebPreviewView: View {
    let urlString: String
    let domain: String
    let title: String?
    let faviconURL: URL?
    let onDismiss: () -> Void

    @State private var loadState: WebPreviewLoadState = .loading

    private var webURL: URL? {
        Self.previewableURL(from: urlString)
    }

    static func previewableURL(from raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    var body: some View {
        ZStack {
            if let webURL, case let .failed(message) = loadState {
                fallbackView(url: webURL.absoluteString, failureMessage: message)
            } else if let webURL {
                PreviewWebView(url: webURL, loadState: $loadState, onClickDismiss: onDismiss)
                if case .loading = loadState {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在加载 \(domain)…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background { PanelGlassBackground(shape: RoundedRectangle(cornerRadius: 10)) }
                    .allowsHitTesting(false)
                }
            } else {
                fallbackView(url: urlString, failureMessage: nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fallbackView(url: String, failureMessage: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let faviconURL {
                    PreviewFavicon(url: faviconURL)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                Text(domain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if let title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            if let failureMessage, !failureMessage.isEmpty {
                Text("无法加载网页预览：\(failureMessage)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: url)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

final class PreviewClickWebView: WKWebView {
    var onClickDismiss: (() -> Void)?
    private var mouseDownPoint: NSPoint?

    convenience init(previewFrame: CGRect) {
        let config = WKWebViewConfiguration()
        // Keep WebKit's native platform/engine tokens and include the Safari
        // version expected by sites that reject an unversioned web view.
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        config.applicationNameForUserAgent = "Version/\(major).0 Safari/605.1.15"
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.suppressesIncrementalRendering = false

        self.init(frame: previewFrame, configuration: config)
        allowsBackForwardNavigationGestures = false
        allowsMagnification = false
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        guard let start = mouseDownPoint else { return }
        if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) <= 5 {
            onClickDismiss?()
        }
    }
}

private struct PreviewWebView: NSViewRepresentable {
    let url: URL
    @Binding var loadState: WebPreviewLoadState
    let onClickDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(loadState: $loadState)
    }

    func makeNSView(context: Context) -> PreviewClickWebView {
        let webView = PreviewClickWebView(previewFrame: .zero)
        webView.navigationDelegate = context.coordinator
        webView.onClickDismiss = onClickDismiss
        context.coordinator.loadedURL = url
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: PreviewClickWebView, context: Context) {
        webView.onClickDismiss = onClickDismiss
        if context.coordinator.loadedURL != url {
            context.coordinator.loadedURL = url
            loadState = .loading
            webView.stopLoading()
            webView.load(URLRequest(url: url))
        }
    }

    static func dismantleNSView(_ webView: PreviewClickWebView, coordinator: Coordinator) {
        webView.onClickDismiss = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var loadState: WebPreviewLoadState
        var loadedURL: URL?

        init(loadState: Binding<WebPreviewLoadState>) {
            _loadState = loadState
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            loadState = .loading
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            loadState = .loaded
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loadState = .loaded
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            handleFailure(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            handleFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            loadState = .failed("网页渲染进程已中断")
        }

        private func handleFailure(_ error: any Error) {
            if (error as? URLError)?.code == .cancelled {
                return
            }
            loadState = .failed(PresentationError(error, during: .webPreview).message)
        }
    }
}

private struct PreviewFavicon: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "globe").foregroundStyle(.secondary)
            }
        }
        .task(id: url) { image = await ImageMemoryCache.decodeImage(at: url) }
    }
}
