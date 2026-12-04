import AppKit
import ImageIO
import SwiftUI

struct AppLogo: View {
    var size: CGFloat

    var body: some View {
        if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: size, height: size)
        }
    }
}

/// A remote picture with a quiet placeholder while it loads or when it fails.
///
/// Pictures are decoded once, scaled down to about the size they are shown at,
/// and kept in memory, so coming back to a page shows them at once instead of
/// fetching and decoding full-size art again.
struct RemoteImage: View {
    let url: URL?
    var alignment: Alignment = .center
    /// Longest side, in pixels, the picture is decoded at.
    var maxPixel: Int = 640
    /// Also keep the scaled-down copy on disk (for large originals).
    var persist = false

    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        let image = loaded ?? url.flatMap { ImageCache.shared.cached($0, maxPixel: maxPixel) }
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Rectangle().fill(failed ? .quaternary : .quinary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .clipped()
        .task(id: url) {
            guard let url, ImageCache.shared.cached(url, maxPixel: maxPixel) == nil else { return }
            loaded = await ImageCache.shared.load(url, maxPixel: maxPixel, persist: persist)
            failed = loaded == nil
        }
    }
}

/// Scaled-down pictures, in memory (bounded) and optionally on disk.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private let memory: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 96 << 20
        return cache
    }()

    private func key(_ url: URL, _ maxPixel: Int) -> String { "\(maxPixel)|\(url.absoluteString)" }

    func cached(_ url: URL, maxPixel: Int) -> CGImage? {
        memory.object(forKey: key(url, maxPixel) as NSString)?.image
    }

    func load(_ url: URL, maxPixel: Int, persist: Bool) async -> CGImage? {
        let key = key(url, maxPixel)
        let file = Paths.ensured(Paths.cacheDir.appendingPathComponent("previews", isDirectory: true))
            .appendingPathComponent(ImportCache.stableHash(key) + ".jpg")
        let image: CGImage? = await Task.detached(priority: .userInitiated) {
            if persist, let data = try? Data(contentsOf: file), let image = ImageCache.decode(data, maxPixel: maxPixel) {
                return image
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = ImageCache.decode(data, maxPixel: maxPixel)
            else { return nil }
            if persist { ImageCache.writeJPEG(image, to: file) }
            return image
        }.value
        if let image {
            memory.setObject(Box(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
        }
        return image
    }

    /// Decodes straight to the reduced size, without a full-size bitmap.
    static func decode(_ data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func writeJPEG(_ image: CGImage, to url: URL) {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }
}

struct ChampionAvatar: View {
    @Environment(AppModel.self) private var model
    let championName: String
    var size: CGFloat = 32

    var body: some View {
        Group {
            if let champion = model.catalog.champion(named: championName) {
                RemoteImage(url: model.catalog.avatarURL(champion.id), maxPixel: 128)
            } else {
                Text(championName.prefix(1))
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quinary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// One or two colors of a chroma, split diagonally.
struct ChromaSwatch: View {
    let colors: [String]
    var size: CGFloat = 16
    var selected = false

    var body: some View {
        let first = colors.first.flatMap(Color.init(hex:)) ?? Color.secondary
        let second = colors.dropFirst().first.flatMap(Color.init(hex:))
        ZStack {
            first
            if let second {
                second.mask(DiagonalHalf())
            }
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.2), lineWidth: selected ? 2 : 1)
        )
    }
}

private struct DiagonalHalf: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

extension Color {
    /// "#RRGGBB" or "RRGGBB".
    init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    var detail: String?
    var retry: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if let detail { Text(detail) }
        } actions: {
            if let retry { Button("Try Again", action: retry) }
        }
    }
}

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

// MARK: - Liquid Glass (macOS 26+), with the old look kept on earlier systems.

extension View {
    /// A glass panel behind the view; `tint` marks a selected one.
    @ViewBuilder func glassPanel(cornerRadius: CGFloat = 12, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            self.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(tint?.opacity(0.15) ?? Color.clear, in: RoundedRectangle(cornerRadius: cornerRadius))
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    @ViewBuilder func glassCircle() -> some View {
        if #available(macOS 26, *) {
            self.glassEffect(.regular, in: .circle)
        } else {
            self.background(.regularMaterial, in: Circle())
        }
    }

    @ViewBuilder func glassButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        }
    }
}

/// Groups nearby glass shapes so they blend like system controls do.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}
