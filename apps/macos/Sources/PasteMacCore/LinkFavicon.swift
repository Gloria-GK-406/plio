import SwiftUI

enum LinkLabel {
    static func domain(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func headline(_ title: String?, domain host: String, fallback: String) -> String {
        guard let title, !title.isEmpty else { return fallback }
        // Avoid repeating the domain on both lines of the card.
        for suffix in [" - " + domain(host), " | " + domain(host)] where title.lowercased().hasSuffix(suffix) {
            let short = title.dropLast(suffix.count)
            if !short.isEmpty { return String(short) }
        }
        return title
    }
}

/// History and Stack only read icons persisted by the link preview worker.
struct LinkFavicon: View {
    let url: URL?
    let images: ImageMemoryCache
    let side: CGFloat
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        Group {
            if let loaded, loaded.url == url {
                Image(nsImage: loaded.image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "globe")
                    .font(.system(size: side * 0.65, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url, let image = await images.loadImage(at: url), !Task.isCancelled else { return }
            loaded = (url, image)
        }
    }
}
