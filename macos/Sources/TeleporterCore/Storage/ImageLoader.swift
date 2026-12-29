import CoreGraphics
import Foundation
import ImageIO

public enum ImageLoaderError: Error, Equatable, Sendable {
    case undecodableImage
}

/// Size in pixels to decode an image at. Images are never enlarged beyond their source size.
public enum ImagePixelSize: Hashable, Sendable {
    /// Fits both sides within a square, for icons.
    case square(Int)
    /// Fits the height and leaves the width free, for screenshots of any orientation.
    case height(Int)
}

/// Loads images ready to draw: fetches the bytes, then shrinks and fully decodes them off the caller's actor,
/// so the main thread never decodes a full-size image while drawing. Recently used results stay in memory.
public final class ImageLoader: Sendable {
    private let source: any ImageDataLoading
    private let decoded: DecodedImageCache

    public init(source: any ImageDataLoading, maxDecodedBytes: Int) {
        self.source = source
        self.decoded = DecodedImageCache(maxBytes: maxDecodedBytes)
    }

    /// Returns an already decoded image without suspending, so views can skip their loading state.
    public func cachedImage(for url: URL, size: ImagePixelSize) -> CGImage? {
        decoded[url, size]
    }

    public func image(for url: URL, size: ImagePixelSize) async throws -> CGImage {
        if let cached = decoded[url, size] {
            return cached
        }
        let data = try await source.iconData(for: url)
        try Task.checkCancellation()
        let image = try Self.decode(data, size: size)
        decoded[url, size] = image
        return image
    }

    static func decode(_ data: Data, size: ImagePixelSize) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let longestSide = longestSide(of: source, fitting: size) else {
            throw ImageLoaderError.undecodableImage
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageLoaderError.undecodableImage
        }
        return image
    }

    /// ImageIO limits the longest side, so a height limit has to be scaled by the image's aspect ratio.
    private static func longestSide(of source: CGImageSource, fitting size: ImagePixelSize) -> Int? {
        switch size {
        case let .square(side):
            return max(1, side)
        case let .height(height):
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  var pixelWidth = properties[kCGImagePropertyPixelWidth] as? Double,
                  var pixelHeight = properties[kCGImagePropertyPixelHeight] as? Double,
                  pixelWidth > 0, pixelHeight > 0 else {
                return nil
            }
            // EXIF orientations 5–8 are rotated by 90°, which swaps the displayed width and height.
            if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 {
                swap(&pixelWidth, &pixelHeight)
            }
            return max(1, Int((Double(height) * max(1, pixelWidth / pixelHeight)).rounded(.up)))
        }
    }
}

/// `NSCache` is thread-safe but not annotated as `Sendable`.
private final class DecodedImageCache: @unchecked Sendable {
    private final class Key: NSObject {
        let url: URL
        let size: ImagePixelSize

        init(_ url: URL, _ size: ImagePixelSize) {
            self.url = url
            self.size = size
        }

        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(url)
            hasher.combine(size)
            return hasher.finalize()
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Key else { return false }
            return url == other.url && size == other.size
        }
    }

    private let cache = NSCache<Key, CGImage>()

    init(maxBytes: Int) {
        cache.totalCostLimit = maxBytes
    }

    subscript(url: URL, size: ImagePixelSize) -> CGImage? {
        get {
            cache.object(forKey: Key(url, size))
        }
        set {
            guard let newValue else { return }
            cache.setObject(newValue, forKey: Key(url, size), cost: newValue.bytesPerRow * newValue.height)
        }
    }
}
