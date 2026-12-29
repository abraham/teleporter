import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import TeleporterCore

@Suite("Image loader")
struct ImageLoaderTests {
    private final class StubImageSource: ImageDataLoading {
        private let data: Data
        private let requests = OSAllocatedUnfairLock(initialState: 0)

        init(data: Data) {
            self.data = data
        }

        var requestCount: Int { requests.withLock { $0 } }

        func iconData(for url: URL) async throws -> Data {
            requests.withLock { $0 += 1 }
            return data
        }
    }

    private func encodedImage(
        width: Int,
        height: Int,
        type: UTType = .png,
        orientation: CGImagePropertyOrientation = .up
    ) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test("Images are shrunk to the requested pixel size, keep their aspect ratio, and are never enlarged")
    func decodesAtRequestedSize() throws {
        func decodedSize(_ data: Data, _ size: ImagePixelSize) throws -> [Int] {
            let image = try ImageLoader.decode(data, size: size)
            return [image.width, image.height]
        }

        #expect(try decodedSize(encodedImage(width: 512, height: 512), .square(68)) == [68, 68])
        #expect(try decodedSize(encodedImage(width: 1000, height: 2000), .height(500)) == [250, 500])
        #expect(try decodedSize(encodedImage(width: 2000, height: 1000), .height(500)) == [1000, 500])
        #expect(try decodedSize(encodedImage(width: 48, height: 48), .square(128)) == [48, 48])
        // Stored sideways, displayed as a 1000x2000 portrait.
        let rotated = try encodedImage(width: 2000, height: 1000, type: .jpeg, orientation: .right)
        #expect(try decodedSize(rotated, .height(500)) == [250, 500])
    }

    @Test("Decoded images are reused per size, and undecodable data is reported instead of cached")
    func cachesDecodedImages() async throws {
        let url = URL(string: "https://f-droid.org/repo/icon.png")!
        let source = StubImageSource(data: try encodedImage(width: 256, height: 256))
        let loader = ImageLoader(source: source, maxDecodedBytes: 1024 * 1024)

        #expect(loader.cachedImage(for: url, size: .square(64)) == nil)
        let first = try await loader.image(for: url, size: .square(64))
        #expect(loader.cachedImage(for: url, size: .square(64)) === first)
        #expect(try await loader.image(for: url, size: .square(64)) === first)
        #expect(source.requestCount == 1)
        #expect(try await loader.image(for: url, size: .square(128)).width == 128)

        let broken = ImageLoader(source: StubImageSource(data: Data("not an image".utf8)), maxDecodedBytes: 1024)
        for size in [ImagePixelSize.square(64), .height(64)] {
            await #expect(throws: ImageLoaderError.undecodableImage) {
                _ = try await broken.image(for: url, size: size)
            }
            #expect(broken.cachedImage(for: url, size: size) == nil)
        }
    }
}
