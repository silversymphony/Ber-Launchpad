import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

struct LoadedIconResult {
    let image: NSImage
    let signature: String
    let iconFilePath: String?
    let isFallbackOrPlaceholder: Bool
}

private final class CachedIconEntry {
    let image: NSImage
    let signature: String
    let iconFilePath: String?
    let isFallbackOrPlaceholder: Bool
    let version: Int

    init(
        image: NSImage,
        signature: String,
        iconFilePath: String?,
        isFallbackOrPlaceholder: Bool,
        version: Int
    ) {
        self.image = image
        self.signature = signature
        self.iconFilePath = iconFilePath
        self.isFallbackOrPlaceholder = isFallbackOrPlaceholder
        self.version = version
    }
}

private struct GenericIconProbes: Sendable {
    static let shared = GenericIconProbes()
    let probes: [Data]

    private init() {
        var collected: [Data] = []
        let types: [UTType] = [.applicationBundle, .folder, .data]
        for type in types {
            let icon = NSWorkspace.shared.icon(for: type)
            if let probe = IconCache.probeData(for: icon) {
                collected.append(probe)
            }
        }
        // macOS renders a prohibited-badge overlay on incomplete/missing-executable .app bundles
        let tempBundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("BerLaunchpadPlaceholderProbe-\(UUID().uuidString).app", isDirectory: true)
        if (try? FileManager.default.createDirectory(at: tempBundle, withIntermediateDirectories: true)) != nil {
            defer { try? FileManager.default.removeItem(at: tempBundle) }
            let incompleteIcon = NSWorkspace.shared.icon(forFile: tempBundle.path)
            if let probe = IconCache.probeData(for: incompleteIcon), !collected.contains(probe) {
                collected.append(probe)
            }
        }
        self.probes = collected
    }
}

@MainActor
final class IconCache: ObservableObject {
    static let shared = IconCache()

    private let cache = NSCache<NSString, CachedIconEntry>()
    private var versions: [String: Int] = [:]
    private var inFlightPaths = Set<String>()
    @Published private(set) var loadedToken: Int = 0

    private init() {
        cache.countLimit = 600
    }

    func iconVersion(for path: String) -> Int {
        versions[path] ?? 0
    }

    func icon(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) {
            return cached.image
        }

        if !inFlightPaths.contains(path) {
            inFlightPaths.insert(path)
            Task.detached(priority: .userInitiated) {
                let result = Self.loadRenderedIcon(at: path)
                await MainActor.run {
                    let nextVersion = (self.versions[path] ?? 0) + 1
                    self.versions[path] = nextVersion
                    self.cache.setObject(
                        CachedIconEntry(
                            image: result.image,
                            signature: result.signature,
                            iconFilePath: result.iconFilePath,
                            isFallbackOrPlaceholder: result.isFallbackOrPlaceholder,
                            version: nextVersion
                        ),
                        forKey: key
                    )
                    self.inFlightPaths.remove(path)
                    self.loadedToken &+= 1
                }
            }
        }

        // Immediate lightweight placeholder from NSWorkspace while full bitmap caches
        let quickIcon = NSWorkspace.shared.icon(forFile: path)
        quickIcon.size = NSSize(width: 160, height: 160)
        return quickIcon
    }

    func preload(paths: [String]) {
        var uniquePaths: [String] = []
        var seen = Set<String>()
        for path in paths where seen.insert(path).inserted {
            uniquePaths.append(path)
        }

        struct PreloadRequest: Sendable {
            let path: String
            let cachedSignature: String?
            let cachedIconFilePath: String?
            let isFallback: Bool
        }

        var requests: [PreloadRequest] = []
        for path in uniquePaths {
            guard !inFlightPaths.contains(path) else { continue }
            inFlightPaths.insert(path)
            if let existing = cache.object(forKey: path as NSString) {
                requests.append(
                    PreloadRequest(
                        path: path,
                        cachedSignature: existing.signature,
                        cachedIconFilePath: existing.iconFilePath,
                        isFallback: existing.isFallbackOrPlaceholder
                    )
                )
            } else {
                requests.append(
                    PreloadRequest(
                        path: path,
                        cachedSignature: nil,
                        cachedIconFilePath: nil,
                        isFallback: false
                    )
                )
            }
        }

        guard !requests.isEmpty else { return }

        Task.detached(priority: .utility) {
            var loaded: [(path: String, result: LoadedIconResult)] = []
            for req in requests {
                let currentSig = Self.bundleSignature(for: req.path, iconFilePath: req.cachedIconFilePath)
                if req.cachedSignature == nil || req.cachedSignature != currentSig || req.isFallback {
                    let result = Self.loadRenderedIcon(at: req.path)
                    loaded.append((path: req.path, result: result))
                }
            }

            let checkedPaths = requests.map(\.path)
            let loadedResults = loaded
            await MainActor.run {
                for path in checkedPaths {
                    self.inFlightPaths.remove(path)
                }

                var didChange = false
                for item in loadedResults {
                    let key = item.path as NSString
                    let existing = self.cache.object(forKey: key)
                    let shouldStore: Bool
                    if let existing {
                        shouldStore = existing.signature != item.result.signature
                            || existing.isFallbackOrPlaceholder != item.result.isFallbackOrPlaceholder
                            || existing.isFallbackOrPlaceholder
                    } else {
                        shouldStore = true
                    }

                    if shouldStore {
                        let nextVersion = (self.versions[item.path] ?? 0) + 1
                        self.versions[item.path] = nextVersion
                        self.cache.setObject(
                            CachedIconEntry(
                                image: item.result.image,
                                signature: item.result.signature,
                                iconFilePath: item.result.iconFilePath,
                                isFallbackOrPlaceholder: item.result.isFallbackOrPlaceholder,
                                version: nextVersion
                            ),
                            forKey: key
                        )
                        didChange = true
                    }
                }

                if didChange {
                    self.loadedToken &+= 1
                }
            }
        }
    }

    func refresh(paths: [String]) {
        for path in paths {
            invalidate(path: path)
        }
        preload(paths: paths)
    }

    func invalidate(path: String) {
        cache.removeObject(forKey: path as NSString)
        versions[path] = (versions[path] ?? 0) + 1
    }

    func invalidateAll() {
        cache.removeAllObjects()
        for key in versions.keys {
            versions[key] = (versions[key] ?? 0) + 1
        }
        loadedToken &+= 1
    }

    // MARK: - Bundle Freshness & Icon Resolution

    nonisolated static func bundleSignature(for path: String, iconFilePath: String? = nil) -> String {
        let bundleURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let infoPlistPath = bundleURL.appendingPathComponent("Contents/Info.plist").path
        let resourcesPath = bundleURL.appendingPathComponent("Contents/Resources").path
        let assetsCarPath = bundleURL.appendingPathComponent("Contents/Resources/Assets.car").path

        let bundlePart = statToken(for: bundleURL.path, includeInodeAndCTime: true, includeSize: false)
        let plistPart = statToken(for: infoPlistPath, includeInodeAndCTime: false, includeSize: true)
        let resourcesPart = statToken(for: resourcesPath, includeInodeAndCTime: false, includeSize: false)
        let assetsPart = statToken(for: assetsCarPath, includeInodeAndCTime: false, includeSize: true)
        let iconPart: String
        if let iconFilePath {
            iconPart = statToken(for: iconFilePath, includeInodeAndCTime: false, includeSize: true)
        } else {
            iconPart = "-"
        }

        return [bundlePart, plistPart, resourcesPart, assetsPart, iconPart].joined(separator: "|")
    }

    nonisolated private static func statToken(
        for path: String,
        includeInodeAndCTime: Bool,
        includeSize: Bool
    ) -> String {
        var info = Darwin.stat()
        guard stat(path, &info) == 0 else {
            return "-"
        }

        var parts: [String] = []
        if includeInodeAndCTime {
            parts.append("\(info.st_ino)")
        }
        parts.append("\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
        if includeInodeAndCTime {
            parts.append("\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)")
        }
        if includeSize {
            parts.append("\(info.st_size)")
        }
        return parts.joined(separator: ":")
    }

    nonisolated static func resolveBundleIconFilePath(for path: String) -> String? {
        let bundleURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let infoPlistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let plist = NSDictionary(contentsOf: infoPlistURL) as? [String: Any] else {
            return nil
        }

        var candidates: [String] = []
        if let iconFile = plist["CFBundleIconFile"] as? String, !iconFile.isEmpty {
            candidates.append(iconFile)
        }
        if candidates.isEmpty,
           let bundleIcons = plist["CFBundleIcons"] as? [String: Any],
           let primaryIcon = bundleIcons["CFBundlePrimaryIcon"] as? [String: Any],
           let iconFiles = primaryIcon["CFBundleIconFiles"] as? [String] {
            candidates.append(contentsOf: iconFiles.filter { !$0.isEmpty })
        }

        let resourcesURL = bundleURL.appendingPathComponent("Contents/Resources")
        let fm = FileManager.default
        for name in candidates {
            let exactURL = resourcesURL.appendingPathComponent(name)
            if fm.fileExists(atPath: exactURL.path) {
                return exactURL.path
            }
            if URL(fileURLWithPath: name).pathExtension.isEmpty {
                let icnsURL = resourcesURL.appendingPathComponent(name + ".icns")
                if fm.fileExists(atPath: icnsURL.path) {
                    return icnsURL.path
                }
            }
        }
        return nil
    }

    nonisolated static func loadRenderedIcon(at path: String) -> LoadedIconResult {
        let iconFilePath = resolveBundleIconFilePath(for: path)
        let signature = bundleSignature(for: path, iconFilePath: iconFilePath)
        let targetPointSize = NSSize(width: 160, height: 160)
        let targetPixelSize = 320

        let workspaceIcon = NSWorkspace.shared.icon(forFile: path)
        let workspaceRaster = rasterize(workspaceIcon, pixelSize: targetPixelSize, pointSize: targetPointSize)
        let probe = probeData(for: workspaceIcon)

        let isGenericOrBlank: Bool
        if workspaceRaster == nil {
            isGenericOrBlank = true
        } else if let probe {
            isGenericOrBlank = isBlank(rgbaData: probe) || GenericIconProbes.shared.probes.contains(probe)
        } else {
            isGenericOrBlank = true
        }

        if isGenericOrBlank {
            if let iconFilePath,
               let fileImage = NSImage(contentsOfFile: iconFilePath),
               let fileRaster = rasterize(fileImage, pixelSize: targetPixelSize, pointSize: targetPointSize),
               !isBlank(rgbaData: fileRaster.rgbaData) {
                return LoadedIconResult(
                    image: fileRaster.image,
                    signature: signature,
                    iconFilePath: iconFilePath,
                    isFallbackOrPlaceholder: true
                )
            }

            let fallbackImage: NSImage
            if let workspaceRaster {
                fallbackImage = workspaceRaster.image
            } else {
                workspaceIcon.size = targetPointSize
                fallbackImage = workspaceIcon
            }
            return LoadedIconResult(
                image: fallbackImage,
                signature: signature,
                iconFilePath: iconFilePath,
                isFallbackOrPlaceholder: true
            )
        }

        return LoadedIconResult(
            image: workspaceRaster!.image,
            signature: signature,
            iconFilePath: iconFilePath,
            isFallbackOrPlaceholder: false
        )
    }

    // MARK: - Rasterization Helpers

    nonisolated fileprivate static func probeData(for image: NSImage) -> Data? {
        rasterize(image, pixelSize: 32, pointSize: NSSize(width: 32, height: 32))?.rgbaData
    }

    nonisolated private static func rasterize(
        _ image: NSImage,
        pixelSize: Int,
        pointSize: NSSize
    ) -> (image: NSImage, rgbaData: Data)? {
        guard pixelSize > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: pixelSize,
                  pixelsHigh: pixelSize,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else {
            return nil
        }

        rep.size = NSSize(width: pixelSize, height: pixelSize)
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSColor.clear.setFill()
        let drawRect = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        drawRect.fill()
        image.draw(
            in: drawRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: false,
            hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let bitmapData = rep.bitmapData else {
            return nil
        }
        let rgbaData = Data(bytes: bitmapData, count: rep.bytesPerRow * pixelSize)

        rep.size = pointSize
        let rendered = NSImage(size: pointSize)
        rendered.addRepresentation(rep)
        rendered.isTemplate = false
        return (rendered, rgbaData)
    }

    nonisolated private static func isBlank(rgbaData: Data) -> Bool {
        guard rgbaData.count >= 4 else { return true }
        return rgbaData.withUnsafeBytes { rawBuffer -> Bool in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var index = 3
            while index < bytes.count {
                if bytes[index] != 0 {
                    return false
                }
                index += 4
            }
            return true
        }
    }
}
