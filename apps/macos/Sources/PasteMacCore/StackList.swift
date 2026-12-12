import AppKit
import PasteCoreBridge
import SwiftUI

enum StackMotion {
    // Displacement sampled from a five-row reversal. All rows cross together.
    static let times: [NSNumber] = [0, 0.04, 0.078, 0.114, 0.148, 0.206, 0.246, 0.292,
                                    0.346, 0.394, 0.442, 0.482, 0.558, 0.66, 0.79, 1]
    static let travel: [CGFloat] = [0, 0.08, 0.235, 0.383, 0.5, 0.642, 0.768, 0.83,
                                    0.914, 0.943, 0.97, 0.988, 0.999, 1.004, 1.003, 1]

    static func scrollOffset(previous: CGRect, contentHeight: CGFloat, viewport: CGFloat,
                             followTail: Bool, wasAtBottom: Bool) -> CGFloat {
        let limit = max(0, contentHeight - viewport)
        if followTail || wasAtBottom { return limit }
        return min(limit, max(0, previous.minY))
    }

    static func destination(at y: CGFloat, frames: [CGRect], source: Int) -> Int {
        let insertion = frames.firstIndex { y < $0.midY } ?? frames.count
        return insertion > source ? insertion - 1 : insertion
    }

    @MainActor static func animate(_ view: NSView, key: String, from: CGFloat, to: CGFloat,
                                    duration: Double) {
        let motion = CABasicAnimation(keyPath: key)
        motion.fromValue = from
        motion.toValue = to
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.9, 0.3, 1)
        view.layer?.add(motion, forKey: key)
    }

    static let reflowDelay = 0.099
    static let reflowDuration = 0.195

    private static func centeredScale(_ scales: [CGFloat], layer: CALayer, size: CGSize) -> [NSValue] {
        // AppKit owns the layer anchor. Compensate for it without moving the hit area.
        let x = size.width * (0.5 - layer.anchorPoint.x)
        let y = min(size.height, StackLayout.maxRowsHeight) / 2 - size.height * layer.anchorPoint.y
        return scales.map { scale in
            var transform = CATransform3DMakeScale(scale, scale, 1)
            transform.m41 = x * (1 - scale)
            transform.m42 = y * (1 - scale)
            return NSValue(caTransform3D: transform)
        }
    }

    @MainActor static func enter(_ row: StackRow, scrolling: Bool) {
        guard let layer = row.layer else { return }
        let spring = CAKeyframeAnimation(keyPath: "transform")
        spring.values = centeredScale([0.81, 1.016, 0.996, 1], layer: layer, size: row.bounds.size)
        spring.keyTimes = [0, 0.52, 0.8, 1]
        let ease = CAMediaTimingFunction(controlPoints: 0.18, 0.8, 0.31, 1)
        spring.timingFunctions = [ease, CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        spring.duration = 0.278
        spring.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + (scrolling ? 0.036 : 0)
        spring.fillMode = .backwards
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = spring.duration * 0.52
        fade.timingFunction = ease
        fade.beginTime = spring.beginTime
        fade.fillMode = .backwards
        layer.add(spring, forKey: "stackEntrance")
        layer.add(fade, forKey: "opacity")
    }

    @MainActor static func shrink(_ row: StackRow) {
        guard let layer = row.layer else { row.removeFromSuperview(); return }
        let shrink = CAKeyframeAnimation(keyPath: "transform")
        shrink.values = centeredScale([1, 0.964, 0.78], layer: layer, size: row.bounds.size)
        shrink.keyTimes = [0, 0.25, 1]
        shrink.duration = 0.145
        shrink.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.13, 0.56, 1)
        layer.add(shrink, forKey: "stackExit")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = shrink.duration
            context.timingFunction = shrink.timingFunction
            row.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated { row.removeFromSuperview() }
        }
    }

    @MainActor static func closeGap(_ row: StackRow, by distance: CGFloat) {
        guard let layer = row.layer, abs(distance) >= 0.5 else { return }
        let shift = CABasicAnimation(keyPath: "position.y")
        shift.isAdditive = true
        shift.fromValue = distance
        shift.toValue = 0
        shift.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + reflowDelay
        shift.fillMode = .backwards
        shift.duration = reflowDuration
        shift.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.76, 0.26, 1)
        layer.add(shift, forKey: "stackReflow")
    }

    @MainActor static func reverse(_ row: StackRow, from: CGFloat, to: CGFloat, center: CGFloat,
                                  order: Int) {
        guard let layer = row.layer else { return }
        let movement = CAKeyframeAnimation(keyPath: "position.y")
        movement.isAdditive = true
        movement.keyTimes = times
        movement.values = travel.map { p -> CGFloat in
            if p <= 0.5 { return from + (center - from) * 2 * p - to }
            return (center - to) * 2 * (1 - p)
        }
        movement.duration = 0.5
        let depth = CABasicAnimation(keyPath: "zPosition")
        depth.fromValue = order
        depth.toValue = order
        depth.duration = movement.duration
        let fill = CAKeyframeAnimation(keyPath: "backgroundColor")
        let solid = NSColor.windowBackgroundColor.withAlphaComponent(1).cgColor
        fill.values = [NSColor.clear.cgColor, solid, solid, NSColor.clear.cgColor]
        fill.keyTimes = [0, 0.04, 0.42, 1]
        fill.duration = movement.duration
        layer.cornerRadius = 13
        layer.add(fill, forKey: "stackSurface")
        layer.add(depth, forKey: "stackOrder")
        layer.add(movement, forKey: "stackMove")
    }
}

final class StackList: NSScrollView {
    private let document: StackDocument
    private let images: ImageMemoryCache
    private var reversal: UInt64
    private var previousIDs = [UInt64]()
    private var scrollTask: Task<Void, Never>?
    private var scrollTarget: CGFloat?
    private(set) var closingGap = false

    init(controller: PasteStackController, images: ImageMemoryCache) {
        document = StackDocument(controller: controller)
        reversal = controller.session.reversal
        self.images = images
        super.init(frame: CGRect(x: 0, y: 0, width: StackLayout.listWidth, height: StackLayout.minRowHeight))
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .automatic
        documentView = document
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        document.refreshHover()
    }

    override func scrollWheel(with event: NSEvent) {
        cancelFollow()
        super.scrollWheel(with: event)
    }

    private func cancelFollow() {
        scrollTask?.cancel()
        scrollTask = nil
        scrollTarget = nil
    }

    // Move the real clip bounds so hovering and dragging follow the visible rows.
    // Each additional copy starts from the current position, even mid-flight.
    private func follow(to target: CGFloat, animated: Bool) {
        if animated && scrollTarget == target { return }
        cancelFollow()
        let start = contentView.bounds.minY
        guard start != target else { return }
        guard animated, target > start else {
            contentView.scroll(to: CGPoint(x: 0, y: target))
            reflectScrolledClipView(contentView)
            return
        }
        scrollTarget = target
        let began = CACurrentMediaTime()
        let curve = UnitCurve.bezier(startControlPoint: .init(x: 0.22, y: 0.67),
                                     endControlPoint: .init(x: 0.26, y: 1))
        scrollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let progress = min(1, (CACurrentMediaTime() - began) / 0.202)
                let y = start + (target - start) * curve.value(at: progress)
                self.contentView.scroll(to: CGPoint(x: 0, y: y))
                self.reflectScrolledClipView(self.contentView)
                if progress == 1 {
                    self.scrollTarget = nil
                    self.scrollTask = nil
                    return
                }
                do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
            }
        }
    }

    func updateRows() -> CGFloat {
        let session = document.controller.session
        let ids = session.entries.map(\.id)
        let reverse = reversal != session.reversal
        reversal = session.reversal
        let append = ids.count > previousIDs.count && ids.starts(with: previousIDs)
        let old = document.visibleRect
        let pinned = old.height > 0 && old.minY > 0 && old.maxY >= document.frame.height - 1
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window?.isVisible == true
        let previous = Dictionary(uniqueKeysWithValues: document.rows.map { ($0.id, $0) })
        let live = Set(ids)
        // A quick undo can put the same occurrence back before its exit finishes.
        let restored = subviews.compactMap { $0 as? StackRow }.filter { live.contains($0.id) }
        for row in restored {
            row.removeFromSuperview()
        }
        closingGap = false
        for row in document.rows where !live.contains(row.id) {
            row.retire()
            if animate && session.hasUndo && old.intersects(row.frame) {
                closingGap = true
                retireInPlace(row)
            } else {
                row.removeFromSuperview()
            }
        }
        var arrivals = Set<UInt64>()
        let rows = session.entries.enumerated().map { index, entry in
            let row = previous[entry.id] ?? StackRow(entry, controller: document.controller, images: images)
            if row.superview == nil { document.addRow(row) }
            if previous[entry.id]?.card == nil && entry.card != nil { arrivals.insert(entry.id) }
            row.configure(entry, index: index)
            return row
        }
        let gaps = CGFloat(max(0, rows.count - 1)) * StackLayout.gap
        let height = rows.reduce(gaps) { $0 + $1.measuredHeight }
        let viewport = min(StackLayout.maxRowsHeight, height)
        let continuing = scrollTarget != nil && ids == previousIDs && !reverse
        let following = (append && !previousIDs.isEmpty) || continuing
        var offset = StackMotion.scrollOffset(previous: old, contentHeight: height, viewport: viewport,
                                              followTail: following, wasAtBottom: pinned)
        if let tail = rows.last, tail.measuredHeight > viewport,
           following || (pinned && arrivals.contains(tail.id)) {
            offset = height - tail.measuredHeight
        }
        document.rows = rows
        let size = CGSize(width: StackLayout.listWidth, height: height)
        if document.frame.size != size { document.setFrameSize(size) }
        if viewport > 0, frame.height != viewport, !closingGap || viewport >= frame.height {
            setFrameSize(CGSize(width: size.width, height: viewport))
        }
        follow(to: offset, animated: animate && (following || (pinned && ids == previousIDs)))
        var y: CGFloat = 0
        for (index, row) in rows.enumerated() {
            let target = CGRect(x: 0, y: y, width: size.width, height: row.measuredHeight)
            let entering = arrivals.contains(row.id)
            let start = row.frame
            y += target.height + StackLayout.gap
            guard entering || start != target || reverse || closingGap || !restored.isEmpty else { continue }
            let delta = row.layer.map { layer in
                (layer.presentation()?.position.y ?? layer.position.y) - layer.position.y
            } ?? 0
            if start != target { row.frame = target }
            guard animate else { continue }
            let visible = CGRect(x: 0, y: offset, width: size.width, height: viewport)
            if reverse || closingGap || !restored.isEmpty || start.origin != target.origin {
                row.layer?.removeAnimation(forKey: "stackReflow")
            }
            if reverse {
                guard visible.intersects(target) || old.intersects(start) else { continue }
                StackMotion.reverse(row, from: start.midY + delta, to: target.midY, center: visible.midY,
                                    order: index + 1)
            } else if entering {
                row.layer?.removeAnimation(forKey: "opacity")
                if visible.intersects(target) { StackMotion.enter(row, scrolling: scrollTarget != nil) }
            } else if previous[row.id] == nil {
                // Hide short-lived “preparing” text. A ready row replaces this
                // opacity animation, including when the final height is unchanged.
                let pending = CAKeyframeAnimation(keyPath: "opacity")
                pending.values = [0, 0, 1]
                pending.keyTimes = [0, 0.6, 1]
                pending.duration = 0.2
                row.layer?.add(pending, forKey: "opacity")
            } else if closingGap {
                guard visible.intersects(target) || old.intersects(start) else { continue }
                // At the bottom the clip origin also changes, even for rows
                // whose document coordinates stayed exactly the same.
                let distance = (start.minY - old.minY) - (target.minY - offset)
                StackMotion.closeGap(row, by: distance + delta)
            } else if start.origin != target.origin && abs(old.minY - offset) < 1 {
                row.layer?.removeAnimation(forKey: "stackMove")
                StackMotion.animate(row, key: "transform.translation.y", from: start.minY + delta - target.minY,
                                    to: 0, duration: 0.21)
            }
        }
        document.refreshHover()
        if closingGap {
            // Re-evaluate a stationary pointer only after the next row arrives.
            Task { [weak document] in
                try? await Task.sleep(for: .seconds(StackMotion.reflowDelay + StackMotion.reflowDuration + 0.02))
                document?.refreshHover()
            }
        }
        previousIDs = ids
        return height
    }

    // Keep the outgoing view at its screen position even if the document
    // shrinks to zero or the clip view clamps to a new bottom edge.
    private func retireInPlace(_ row: StackRow) {
        let rect = row.convert(row.bounds, to: self)
        row.removeFromSuperview()
        addSubview(row, positioned: .above, relativeTo: contentView)
        row.frame = rect
        row.autoresizingMask = isFlipped ? .maxYMargin : .minYMargin
        StackMotion.shrink(row)
    }
}
