import AppKit

@MainActor
public final class ImageMemoryCache {
    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    public init(countLimit: Int = 256, totalCostLimit: Int = 64 * 1024 * 1024) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    public func cachedImage(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    public func loadImage(at url: URL, key: String? = nil) async -> NSImage? {
        let cacheKey = key ?? url.path
        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }
        if let task = inFlight[cacheKey] {
            return await task.value
        }
        let task = Task<NSImage?, Never> {
            let decoded = await Self.decodeImage(at: url)
            if let decoded {
                let cost = Self.estimatedBytes(for: decoded)
                self.cache.setObject(decoded, forKey: cacheKey as NSString, cost: cost)
            }
            self.inFlight.removeValue(forKey: cacheKey)
            return decoded
        }
        inFlight[cacheKey] = task
        return await task.value
    }

    public func cachedOrLiveAppIcon(bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        let cacheKey = "app:\(bundleID)"
        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 128, height: 128)
            cache.setObject(icon, forKey: cacheKey as NSString, cost: 128 * 128 * 4)
            return icon
        }
        return nil
    }

    public func loadAppIcon(bundleID: String, diskCache: AppIconCache) async -> NSImage? {
        if let immediate = cachedOrLiveAppIcon(bundleID: bundleID) {
            return immediate
        }
        guard !bundleID.isEmpty else { return nil }
        let cacheKey = "app:\(bundleID)"
        if let diskURL = diskCache.url(for: bundleID),
           let loaded = await loadImage(at: diskURL, key: cacheKey) {
            return loaded
        }
        return nil
    }

    public func invalidateAppIcon(bundleID: String) {
        guard !bundleID.isEmpty else { return }
        let cacheKey = "app:\(bundleID)"
        cache.removeObject(forKey: cacheKey as NSString)
        inFlight.removeValue(forKey: cacheKey)?.cancel()
    }

    @concurrent
    static func decodeImage(at url: URL) async -> NSImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let image = NSImage(data: data) else { return nil }
        return image
    }

    private static func estimatedBytes(for image: NSImage) -> Int {
        let width = max(1, Int(image.size.width))
        let height = max(1, Int(image.size.height))
        return width * height * 4
    }
}
