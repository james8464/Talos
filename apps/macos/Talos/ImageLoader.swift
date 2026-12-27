import Foundation
import CryptoKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct ImagePayload {
    let path: String
    let mediaType: String
    let base64: String
}

enum ImageLoader {
    /// Bind persisted attachments to the bytes selected for that turn. A nil
    /// manifest is reserved for ephemeral in-process requests. Restored messages
    /// without a manifest are replayed with an empty one.
    static func fingerprints(_ paths: [String]) -> [String: Data] {
        var result: [String: Data] = [:]
        var remaining = 32_000_000
        for path in paths where result[path] == nil {
            guard result.count < 16, remaining > 0 else { break }
            guard !TextAttachments.isTextCandidate(URL(fileURLWithPath: path)),
                  let data = bytes(path, limit: min(remaining, 10_000_000)) else { continue }
            remaining -= data.count
            result[path] = Data(SHA256.hash(data: data))
        }
        return result
    }

    static func bytes(_ path: String, limit: Int, fingerprints: [String: Data]? = nil) -> Data? {
        guard limit > 0, fingerprints == nil || fingerprints?[path] != nil else { return nil }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= limit, let data = try? handle.read(upToCount: Int(info.st_size)),
              data.count == info.st_size else { return nil }
        if let fingerprints, fingerprints[path] != Data(SHA256.hash(data: data)) { return nil }
        return data
    }

    static func load(
        paths: [String], fingerprints: [String: Data]? = nil,
        maxBytes: Int = 10_000_000,
        maxImages: Int = 16
    ) -> [ImagePayload] {
        var seen = Set<String>()
        var images: [ImagePayload] = []
        for path in paths where !seen.contains(path) {
            seen.insert(path)
            if images.count >= maxImages { break }
            if PDFLoader.isPDF(path: path) {
                let pages = PDFLoader.pageImages(
                    path: path, fingerprints: fingerprints,
                    maxPages: min(maxImages - images.count, 8),
                    maxBytes: maxBytes
                )
                images.append(contentsOf: pages.prefix(maxImages - images.count))
                continue
            }
            let url = URL(fileURLWithPath: path)
            let ext = url.pathExtension.lowercased()
            guard let type = UTType(filenameExtension: ext),
                  type.conforms(to: .image),
                  let data = bytes(path, limit: maxBytes, fingerprints: fingerprints),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil,
                  let identifier = CGImageSourceGetType(source),
                  let detected = UTType(identifier as String), detected.conforms(to: .image),
                  let mime = detected.preferredMIMEType else {
                continue
            }
            images.append(ImagePayload(
                path: path,
                mediaType: mime,
                base64: data.base64EncodedString()
            ))
        }
        return images
    }

    static func ollamaBase64(
        paths: [String], fingerprints: [String: Data]? = nil,
        maxBytes: Int = 10_000_000,
        maxImages: Int = 16
    ) -> [String] {
        load(paths: paths, fingerprints: fingerprints, maxBytes: maxBytes, maxImages: maxImages).map(\.base64)
    }
}
