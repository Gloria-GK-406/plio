import AppKit
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers

struct GlassCardView: View {
    let card: CardSummary
    let shortcutNumber: Int?
    let isSelected: Bool
    let dataSource: any PanelDataSource
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onSelect: () -> Void
    let onPaste: (_ plainText: Bool) -> Void
    let onPreview: () -> Void
    let onOpenLink: () -> Void
    let onRevealInFinder: () -> Void
    let onDelete: () -> Void
    let visible: Bool
    let onDragOutside: () -> Void
    let onMissing: () -> Void
    let fileStatus: FileAvailability?

    @State private var appIcon: NSImage?
    @State private var thumbnailImage: NSImage?
    @State private var faviconImage: NSImage?
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 0) {
            headerBand
            cardBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footerBar
        }
        .frame(width: 220, height: 202)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(selectionOverlay)
        .shadow(color: cardShadowColor, radius: cardShadowRadius, y: isSelected ? 6 : 3)
        .offset(y: cardVerticalOffset)
        .animation(.snappy(duration: 0.18), value: isSelected)
        .animation(.snappy(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            CardDragSource(card: card, source: dataSource, onSelect: onSelect, onDoubleClick: { onPaste(false) },
                           onMissing: onMissing, onExit: onDragOutside, menu: contextMenu)
        }
        .task(id: visible && card.kind == .files ? card.id : nil) {
            guard visible, let fileStatus else { return }
            while !Task.isCancelled {
                _ = try? await fileStatus.refresh()
                do { try await Task.sleep(for: FileAvailability.freshness) } catch { return }
            }
        }
        .task(id: "\(card.sourceAppId)-\(iconRevision)") {
            appIcon = await imageCache.loadAppIcon(bundleID: card.sourceAppId, diskCache: appIcons)
        }
        .task(id: card.thumbnailPath) {
            await loadThumbnail()
        }
        .task(id: linkFaviconHash) {
            await loadFavicon()
        }
    }

    private var cardShadowColor: Color {
        if isSelected { return Color.accentColor.opacity(0.28) }
        return Color.black.opacity(isHovered ? 0.16 : 0.10)
    }

    private var cardShadowRadius: CGFloat {
        if isSelected { return 14 }
        return isHovered ? 10 : 6
    }

    private var cardVerticalOffset: CGFloat {
        if isSelected { return -4 }
        return isHovered ? -2 : 0
    }

    private func loadThumbnail() async {
        guard let path = card.thumbnailPath else {
            thumbnailImage = nil
            return
        }
        thumbnailImage = await imageCache.loadImage(at: URL(fileURLWithPath: path))
    }

    private func loadFavicon() async {
        guard let hash = linkFaviconHash, let url = dataSource.blobURL(for: hash) else {
            faviconImage = nil
            return
        }
        faviconImage = await imageCache.loadImage(at: url)
    }

    private var headerBand: some View {
        let palette = CardAccentPalette.gradient(sourceAppID: card.sourceAppId, kind: card.kind)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(card.kind.chineseLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(RelativeTimeFormatter.format(epochMs: card.updatedAt))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            appIconSquircle
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing))
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.24)).frame(height: 0.5)
        }
    }

    private var appIconSquircle: some View {
        Group {
            if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: card.kind.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.white.opacity(0.22))
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.white.opacity(0.32), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.22), radius: 3, y: 1.5)
    }

    @ViewBuilder
    private var cardBody: some View {
        switch card.metadata {
        case let .text(characters, lines, richFormat):
            textBody(characters: characters, lines: lines, richFormat: richFormat)
        case let .image(width, height, format):
            imageBody(width: width, height: height, format: format)
        case let .link(domain, path, title, _):
            linkBody(domain: domain, path: path, title: title)
        case let .files(count, firstName):
            filesBody(count: count, firstName: firstName)
        case let .color(color):
            colorBody(color)
        }
    }

    private func textBody(characters: UInt64, lines: UInt64, richFormat: RichFormat?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.previewText)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .lineLimit(5)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if let richFormat {
                    Text(richFormat == .rtf ? "RTF" : "HTML")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Text("\(characters) 字 · \(max(1, lines)) 行")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 6)
    }

    private func imageBody(width: UInt32, height: UInt32, format: String) -> some View {
        VStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary.opacity(0.45))
                if let thumbnailImage {
                    Image(nsImage: thumbnailImage)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: 88)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 88)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack {
                Text("\(width) × \(height)")
                Spacer()
                Text(format.uppercased())
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 5)
    }

    private func linkBody(domain: String, path: String, title: String?) -> some View {
        let headline = (title?.isEmpty == false ? title! : domain)
        let cleanPath = path == "/" ? "" : path
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                linkFaviconBadge
                Text(domain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(headline)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
            if !cleanPath.isEmpty {
                Text(cleanPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 6)
    }

    private var linkFaviconBadge: some View {
        Group {
            if let faviconImage {
                Image(nsImage: faviconImage)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 18, height: 18)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func filesBody(count: UInt64, firstName: String) -> some View {
        let missing = fileStatus?.hasMissingFiles == true
        let displayName = firstName.isEmpty ? card.previewText : firstName
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                fileTypeIcon(for: displayName, count: count)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if count > 1 {
                        Text("+\(count - 1) 个文件")
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .saturation(missing ? 0 : 1)
            .opacity(missing ? 0.55 : 1)
            Spacer(minLength: 0)
            Text(missing ? "文件已失效" : (count > 1 ? "共 \(count) 个项目" : "本地文件引用"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func fileTypeIcon(for fileName: String, count: UInt64) -> some View {
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
        } else {
            Image(systemName: count > 1 ? "doc.on.doc.fill" : "doc.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func colorBody(_ color: ColorMetadata) -> some View {
        let swatch = ColorSwatchFormatter(color: color)
        return VStack(alignment: .leading, spacing: 4) {
            Text(swatch.hexLabel)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
            Spacer(minLength: 2)
            Text(swatch.rgbLabel)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .opacity(0.9)
            Text(swatch.hslLabel)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .opacity(0.84)
        }
        .foregroundStyle(swatch.foregroundColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(swatch.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
        )
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    private var footerBar: some View {
        HStack(spacing: 6) {
            Text(card.sourceAppName.isEmpty ? "剪贴板" : card.sourceAppName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let shortcutNumber {
                Text("⌘\(shortcutNumber)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .foregroundStyle(isSelected ? .white : .secondary)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
    }

    private var selectionOverlay: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(
                isSelected ? Color.accentColor : Color.white.opacity(0.28),
                lineWidth: isSelected ? 2 : 0.75
            )
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(CardMenuItem("粘贴") { onPaste(false) })
        if card.kind != .image {
            menu.addItem(CardMenuItem("粘贴为纯文本") { onPaste(true) })
        }
        menu.addItem(CardMenuItem("预览", action: onPreview))
        if card.kind == .link { menu.addItem(CardMenuItem("在浏览器中打开", action: onOpenLink)) }
        if card.kind == .files { menu.addItem(CardMenuItem("在 Finder 中显示", action: onRevealInFinder)) }
        menu.addItem(.separator())
        menu.addItem(CardMenuItem("删除", action: onDelete))
        return menu
    }

    private var linkFaviconHash: String? {
        guard case let .link(_, _, _, hash) = card.metadata else { return nil }
        return hash
    }
}

enum CardAccentPalette {
    private static let knownApps: [String: (Color, Color)] = [
        "com.apple.Safari": (Color(red: 0.12, green: 0.52, blue: 0.96), Color(red: 0.08, green: 0.38, blue: 0.84)),
        "com.apple.Terminal": (Color(red: 0.16, green: 0.20, blue: 0.28), Color(red: 0.10, green: 0.13, blue: 0.19)),
        "com.apple.dt.Xcode": (Color(red: 0.13, green: 0.45, blue: 0.92), Color(red: 0.10, green: 0.31, blue: 0.76)),
        "com.apple.mail": (Color(red: 0.18, green: 0.58, blue: 0.96), Color(red: 0.12, green: 0.42, blue: 0.86)),
        "com.apple.Notes": (Color(red: 0.90, green: 0.62, blue: 0.10), Color(red: 0.78, green: 0.47, blue: 0.06)),
        "com.apple.finder": (Color(red: 0.16, green: 0.56, blue: 0.95), Color(red: 0.11, green: 0.41, blue: 0.82)),
        "com.apple.MobileSMS": (Color(red: 0.15, green: 0.72, blue: 0.38), Color(red: 0.09, green: 0.56, blue: 0.29)),
        "com.microsoft.VSCode": (Color(red: 0.12, green: 0.50, blue: 0.86), Color(red: 0.08, green: 0.36, blue: 0.72)),
        "com.google.Chrome": (Color(red: 0.22, green: 0.52, blue: 0.92), Color(red: 0.16, green: 0.39, blue: 0.78)),
        "company.thebrowser.Browser": (Color(red: 0.42, green: 0.36, blue: 0.92), Color(red: 0.30, green: 0.24, blue: 0.78)),
        "com.tinyspeck.slackmacgap": (Color(red: 0.46, green: 0.20, blue: 0.52), Color(red: 0.34, green: 0.13, blue: 0.40)),
        "com.figma.Desktop": (Color(red: 0.55, green: 0.32, blue: 0.92), Color(red: 0.40, green: 0.22, blue: 0.78))
    ]

    static func gradient(sourceAppID: String, kind: ItemKind) -> [Color] {
        if let pair = knownApps[sourceAppID] {
            return [pair.0, pair.1]
        }
        if !sourceAppID.isEmpty {
            let hash = sourceAppID.utf8.reduce(UInt64(5381)) { ($0 &* 33) ^ UInt64($1) }
            let hue = Double(hash % 360) / 360.0
            return [
                Color(hue: hue, saturation: 0.68, brightness: 0.74),
                Color(hue: hue, saturation: 0.74, brightness: 0.58)
            ]
        }
        switch kind {
        case .text: return [Color(red: 0.24, green: 0.48, blue: 0.88), Color(red: 0.16, green: 0.36, blue: 0.74)]
        case .image: return [Color(red: 0.52, green: 0.34, blue: 0.88), Color(red: 0.38, green: 0.23, blue: 0.74)]
        case .link: return [Color(red: 0.12, green: 0.56, blue: 0.82), Color(red: 0.08, green: 0.42, blue: 0.68)]
        case .files: return [Color(red: 0.86, green: 0.52, blue: 0.16), Color(red: 0.72, green: 0.39, blue: 0.10)]
        case .color: return [Color(red: 0.84, green: 0.28, blue: 0.52), Color(red: 0.68, green: 0.19, blue: 0.41)]
        }
    }
}

struct ColorSwatchFormatter {
    let copyValues: [String]
    let hexLabel: String
    let rgbLabel: String
    let hslLabel: String
    let swiftUIColor: Color
    let foregroundColor: Color

    init(color: ColorMetadata) {
        let (r, g, b, a) = Self.rgba(from: color.rgba)
        hexLabel = color.hex.uppercased()
        rgbLabel = Self.formatRGB(r: r, g: g, b: b, a: a)
        hslLabel = Self.formatHSL(color.hsl)
        copyValues = [hexLabel, "RGB(\(r), \(g), \(b))",
                      String(format: "RGBA(%d, %d, %d, %.3f)", r, g, b, Double(a) / 255),
                      hslLabel.replacingOccurrences(of: "°", with: "")]
        swiftUIColor = Color(
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
        let luminance = 0.2126 * Self.linearize(r) + 0.7152 * Self.linearize(g) + 0.0722 * Self.linearize(b)
        foregroundColor = luminance > 0.42 ? Color(red: 0.06, green: 0.09, blue: 0.16) : .white
    }

    private static func rgba(from data: Data) -> (Int, Int, Int, Int) {
        let bytes = Array(data)
        return (
            bytes.indices.contains(0) ? Int(bytes[0]) : 0,
            bytes.indices.contains(1) ? Int(bytes[1]) : 0,
            bytes.indices.contains(2) ? Int(bytes[2]) : 0,
            bytes.indices.contains(3) ? Int(bytes[3]) : 255
        )
    }

    private static func formatRGB(r: Int, g: Int, b: Int, a: Int) -> String {
        guard a < 255 else { return "RGB(\(r), \(g), \(b))" }
        return String(format: "RGBA(%d, %d, %d, %.2f)", r, g, b, Double(a) / 255.0)
    }

    private static func formatHSL(_ hsl: [Float]) -> String {
        let h = hsl.indices.contains(0) ? Int(hsl[0].rounded()) : 0
        let s = hsl.indices.contains(1) ? Int((hsl[1] * 100).rounded()) : 0
        let l = hsl.indices.contains(2) ? Int((hsl[2] * 100).rounded()) : 0
        return "HSL(\(h)°, \(s)%, \(l)%)"
    }

    private static func linearize(_ channel: Int) -> Double {
        let srgb = Double(channel) / 255.0
        return srgb <= 0.03928 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
    }
}

enum RelativeTimeFormatter {
    static func format(epochMs: Int64, now: Date = .now) -> String {
        let seconds = max(0, Int(now.timeIntervalSince1970) - Int(epochMs / 1000))
        switch seconds {
        case ..<45: return "刚刚"
        case 45..<3600: return "\(max(1, seconds / 60)) 分钟前"
        case 3600..<86_400: return "\(seconds / 3600) 小时前"
        case 86_400..<172_800: return "昨天"
        default: return "\(seconds / 86_400) 天前"
        }
    }
}
