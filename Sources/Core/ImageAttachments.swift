import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// A user-attached image. Only this reference lives in messages and session files;
/// the bytes stay on disk and are read when a request is encoded.
struct ImageRef: Codable, Equatable, Hashable, Sendable {
    var path: String
    var mediaType: String
    var width: Int
    var height: Int

    /// Text stand-in wherever the image itself cannot be sent or is not worth keeping.
    var placeholder: String { "[image omitted: \(path)]" }

    /// Rough context cost in characters (about width×height/750 tokens, 4 characters each).
    var estimatedChars: Int { max(width * height / 750, 85) * 4 }

    var base64: String? { FileManager.default.contents(atPath: path)?.base64EncodedString() }
}

struct ImageError: Error, LocalizedError {
    var message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// Normalizes attachments (size, format) and stores them by content hash.
enum ImageStore {
    static let maxEdge = 1568
    static let maxBytes = 5 * 1024 * 1024
    static let fileExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"]

    static func isImageFile(_ url: URL) -> Bool { fileExtensions.contains(url.pathExtension.lowercased()) }

    static func isDecodableImage(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let uti = CGImageSourceGetType(source) as String? else { return false }
        return !uti.isEmpty && uti != "com.adobe.pdf"
    }

    static func encode(_ image: CGImage, png: Bool) -> Data? {
        let data = NSMutableData()
        let type = (png ? "public.png" : "public.jpeg") as CFString
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        CGImageDestinationAddImage(dest, image, options)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func ingest(_ data: Data, into dir: URL) throws -> ImageRef {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let rawUTI = CGImageSourceGetType(source) as String?, !rawUTI.isEmpty, rawUTI != "com.adobe.pdf" else {
            throw ImageError("无法识别的图片格式")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let uti = rawUTI
        var bytes = data
        var mediaType = uti == "public.png" ? "image/png" : "image/jpeg"

        let keepOriginal = (uti == "public.png" || uti == "public.jpeg") && width > 0 && height > 0
            && max(width, height) <= maxEdge && data.count <= maxBytes
        if !keepOriginal {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw ImageError("图片解码失败")
            }
            let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
            var encoded = opaque ? nil : encode(image, png: true)
            mediaType = "image/png"
            if encoded == nil || encoded!.count > maxBytes {
                encoded = encode(image, png: false)
                mediaType = "image/jpeg"
            }
            guard let encoded else { throw ImageError("图片编码失败") }
            bytes = encoded
            width = image.width
            height = image.height
        }

        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(hash).\(mediaType == "image/png" ? "png" : "jpg")")
        if !FileManager.default.fileExists(atPath: url.path) { try bytes.write(to: url, options: .atomic) }
        return ImageRef(path: url.path, mediaType: mediaType, width: width, height: height)
    }
}
