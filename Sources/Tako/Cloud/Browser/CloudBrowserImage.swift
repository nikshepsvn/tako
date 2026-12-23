import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Makes a screenshot small enough for the tunnel. Not for the main thread.
enum CloudBrowserImage {
    /// Models take no more from a picture than this many pixels a side.
    static let longestSide = 2000
    /// The helper takes none larger than 2000 by 2000. A small file can hold a picture that fills
    /// the memory when it is opened.
    static let mostPixels = 40_000_000

    static func fitted(_ data: Data, maxBytes: Int = CloudBrowserTools.maxImage) -> (data: Data, type: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= mostPixels / height else { return nil }
        let long = max(width, height)
        if data.count <= maxBytes, long <= longestSide, let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0)?.preferredMIMEType }) {
            return (data, type)
        }
        for (side, quality) in [(longestSide, 0.8), (longestSide, 0.55), (1400, 0.55), (1000, 0.4)] {
            if let small = jpeg(source, side: min(side, long), quality: quality), small.count <= maxBytes { return (small, "image/jpeg") }
        }
        return nil
    }

    private static func jpeg(_ source: CGImageSource, side: Int, quality: Double) -> Data? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }
}
