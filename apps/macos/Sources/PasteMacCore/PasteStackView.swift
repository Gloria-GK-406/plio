import AppKit
import PasteCoreBridge
import SwiftUI

struct PasteStackView: View {
    let controller: PasteStackController
    let list: StackList
    private var session: PasteStackSession { controller.session }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            ListHost(list: list)
                .frame(minHeight: 0, maxHeight: .infinity)
                .background(alignment: .top) {
                    if let message = session.emptyMessage {
                        Text(message)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: StackLayout.minRowHeight)
                            .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12)
                    .delay(session.entries.isEmpty ? StackMotion.reflowDelay : 0), value: session.entries.isEmpty)
                .clipShape(.rect(cornerRadius: 14))
            if !session.entries.isEmpty {
                if let notice = session.notice { status(notice) }
                if let reason = controller.manualReason { manualControls(reason) }
            }
        }
        .padding(.horizontal, StackLayout.inset)
        .padding(.bottom, StackLayout.inset)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(reduceTransparency ? Color(nsColor: .windowBackgroundColor) : .clear,
                    in: RoundedRectangle(cornerRadius: StackLayout.radius, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 2) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 20, height: 20)
                    .accessibilityHidden(true)
                Text("Stack").font(.system(size: 16, weight: .semibold))
                Spacer(minLength: 0)
            }
            .padding(.leading, 6)
            .overlay { StackTitleDragArea() }
            if session.phase == .paused {
                Button("继续", systemImage: "play.fill", action: controller.toggle)
                    .labelStyle(.iconOnly).controlSize(.small).buttonStyle(.bordered)
                    .help(session.notice ?? "继续收集与粘贴")
            }
            undoButton
            Menu {
                Button(controller.manualReason == nil ? "全部粘贴" : "全部复制", action: controller.pasteAll)
                    .keyboardShortcut(controller.pasteAllShortcutAvailable
                        ? KeyboardShortcut("v", modifiers: [.control, .option, .command]) : nil)
                    .disabled(!session.canSendAll || (!controller.armed && controller.manualReason == nil))
                Button("反转顺序", action: session.reverse)
                    .disabled(session.entries.count < 2 || session.delivery != nil)
                Divider()
                Toggle("以纯文本粘贴", isOn: Binding(get: { session.plain }, set: { _ in session.togglePlain() }))
                    .disabled(session.delivery != nil)
                Divider()
                Button(session.phase == .paused ? "继续收集与粘贴" : "暂停收集与粘贴",
                       action: controller.toggle).disabled(!session.isOpen)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold))
                    .frame(width: 30, height: 30).contentShape(Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("更多操作")
            Button(action: controller.dismiss) {
                Image(systemName: "xmark").font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30).contentShape(Circle())
            }
            .buttonStyle(.borderless).help("结束并清空队列").accessibilityLabel("结束 Paste Stack")
        }
        .frame(height: StackLayout.header)
    }

    private var undoButton: some View {
        let bounce = !reduceMotion && session.hasUndo
        return Button(action: session.restore) {
            Image(systemName: "arrow.uturn.backward")
                .font(.system(size: 15, weight: .medium))
                .keyframeAnimator(initialValue: 1.0, trigger: session.hasUndo) { content, scale in
                    content.scaleEffect(bounce ? scale : 1)
                } keyframes: { _ in
                    CubicKeyframe(1.25, duration: 0.174)
                    CubicKeyframe(0.93, duration: 0.214)
                    CubicKeyframe(1.0, duration: 0.18)
                }
                .frame(width: 30, height: 30).contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .opacity(session.canRestore ? 1 : 0)
        .animation(.easeOut(duration: reduceMotion ? 0.1 : 0.25), value: session.hasUndo)
        .allowsHitTesting(session.canRestore)
        .accessibilityHidden(!session.canRestore)
        .accessibilityLabel("放回上一条")
        .help("放回上一条")
    }

    private func status(_ message: String) -> some View {
        HStack {
            Text(message).lineLimit(1).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            if controller.armed, let request = session.retryableDelivery {
                Button("重试") { controller.retryHead(request) }.buttonStyle(.link)
            }
        }
        .font(.caption)
        .padding(.horizontal, 7)
        .frame(height: StackLayout.notice)
    }

    private func manualControls(_ reason: String) -> some View {
        HStack(spacing: 7) {
            Button(action: controller.showSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .help("打开设置")
            .accessibilityLabel("打开设置")
            Text(reason).lineLimit(1).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("复制队首", action: controller.copyHead)
                .disabled(session.entries.first?.card == nil || session.delivery != nil)
            if session.copied != nil {
                Button("下一条", action: session.advanceManually)
                    .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.small)
        .font(.caption)
        .padding(.horizontal, 5)
        .frame(height: StackLayout.controls)
    }
}

private struct ListHost: NSViewRepresentable {
    let list: StackList
    func makeNSView(context: Context) -> StackList { list }
    func updateNSView(_ view: StackList, context: Context) {}
}
