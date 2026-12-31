import Foundation
import Compression

enum APKImportError: LocalizedError {
    case notFile
    case invalidSize
    case invalidArchive
    case missingManifest
    case invalidManifest
    case unreadableProvider

    var errorDescription: String? {
        switch self {
        case .notFile: return "请选择一个普通文件，不是文件夹。"
        case .invalidSize: return "APK 文件为空或超过 512 MB。"
        case .invalidArchive: return "不是完整的单个 APK 安装包，或文件已损坏。请重新下载原 APK。"
        case .missingManifest: return "包内没有 AndroidManifest.xml，不能安装普通 ZIP 或 APKS / XAPK 合集。请选独立 APK。"
        case .invalidManifest: return "AndroidManifest.xml 校验未通过。请选择原始、完整的 Android APK。"
        case .unreadableProvider: return "文件提供方无法读取此文件。请先在「文件」App 下载到本机，再重新选择。"
        }
    }
}

/// 只验证用户明确选中的本地 Android 安装包结构；不解包、不执行、不上传。
/// Android 系统仍负责最终的安装签名、兼容性及完整性验证。
enum APKValidator {
    static let maxBytes = 512 * 1_048_576
    private static let maxManifestBytes = 16 * 1_048_576
    private static let archiveName = Array("AndroidManifest.xml".utf8)

    private static func u16(_ b: [UInt8], _ i: Int) -> Int {
        Int(b[i]) | (Int(b[i + 1]) << 8)
    }
    private static func u32(_ b: [UInt8], _ i: Int) -> Int {
        u16(b, i) | (u16(b, i + 2) << 16)
    }
    private static func bytes(_ file: FileHandle, at offset: Int, count: Int, limit: Int) throws -> [UInt8] {
        guard offset >= 0, count >= 0, offset <= limit, count <= limit - offset else {
            throw APKImportError.invalidArchive
        }
        try file.seek(toOffset: UInt64(offset))
        if count == 0 { return [] }
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw APKImportError.invalidArchive
        }
        return [UInt8](data)
    }

    static func validate(at url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw APKImportError.notFile }
        guard let size = values.fileSize, size > 0, size <= maxBytes else { throw APKImportError.invalidSize }
        guard size >= 22 else { throw APKImportError.invalidArchive }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let tailCount = min(size, 65_535 + 22)
        let tail = try bytes(file, at: size - tailCount, count: tailCount, limit: size)
        // EOCD must terminate the archive exactly, including an optional ZIP comment.
        guard let e = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            u32(tail, $0) == 0x06054b50 && $0 + 22 + u16(tail, $0 + 20) == tail.count
        }) else { throw APKImportError.invalidArchive }
        let endOffset = size - tailCount + e
        let entries = u16(tail, e + 10)
        let centralSize = u32(tail, e + 12), centralOffset = u32(tail, e + 16)
        // APKs are ordinary single-disk, non-ZIP64 archives.
        guard u16(tail, e + 4) == 0, u16(tail, e + 6) == 0,
              u16(tail, e + 8) == entries, entries > 0, entries < 0xffff,
              centralSize != 0xffffffff, centralOffset != 0xffffffff,
              centralOffset <= endOffset, centralSize == endOffset - centralOffset else {
            throw APKImportError.invalidArchive
        }
        var cursor = centralOffset
        var manifest: (offset: Int, flags: Int, method: Int, compressed: Int, size: Int, crc: Int)?
        for _ in 0..<entries {
            let header = try bytes(file, at: cursor, count: 46, limit: endOffset)
            guard u32(header, 0) == 0x02014b50, u16(header, 34) == 0 else {
                throw APKImportError.invalidArchive
            }
            let nameCount = u16(header, 28), extraCount = u16(header, 30), commentCount = u16(header, 32)
            let next = cursor + 46 + nameCount + extraCount + commentCount
            let localOffset = u32(header, 42), compressed = u32(header, 20), unpacked = u32(header, 24)
            guard next <= endOffset, localOffset < centralOffset,
                  compressed != 0xffffffff, unpacked != 0xffffffff,
                  compressed <= centralOffset - localOffset else { throw APKImportError.invalidArchive }
            if nameCount == archiveName.count,
               try bytes(file, at: cursor + 46, count: nameCount, limit: endOffset) == archiveName {
                // Reject ambiguous duplicate manifests.
                guard manifest == nil else { throw APKImportError.invalidManifest }
                manifest = (localOffset, u16(header, 8), u16(header, 10), compressed, unpacked, u32(header, 16))
            }
            cursor = next
        }
        guard cursor == endOffset else { throw APKImportError.invalidArchive }
        guard let m = manifest else { throw APKImportError.missingManifest }
        guard m.flags & 1 == 0, m.method == 0 || m.method == 8,
              m.size >= 8, m.size <= maxManifestBytes,
              m.compressed > 0, m.compressed <= maxManifestBytes else {
            throw APKImportError.invalidManifest
        }
        let local = try bytes(file, at: m.offset, count: 30, limit: centralOffset)
        guard u32(local, 0) == 0x04034b50, u16(local, 6) == m.flags, u16(local, 8) == m.method,
              u16(local, 26) == archiveName.count,
              try bytes(file, at: m.offset + 30, count: archiveName.count, limit: centralOffset) == archiveName else {
            throw APKImportError.invalidManifest
        }
        if m.flags & 8 == 0 {
            guard u32(local, 14) == m.crc, u32(local, 18) == m.compressed, u32(local, 22) == m.size else {
                throw APKImportError.invalidManifest
            }
        }
        let offset = m.offset + 30 + archiveName.count + u16(local, 28)
        let payload = try bytes(file, at: offset, count: m.compressed, limit: centralOffset)
        let xml: [UInt8]
        if m.method == 0 {
            guard m.compressed == m.size else { throw APKImportError.invalidManifest }
            xml = payload
        } else {
            // Apple COMPRESSION_ZLIB decodes raw DEFLATE, the format used in ZIP method 8.
            // The bounded extra output byte also detects a dishonest declared size.
            var output = [UInt8](repeating: 0, count: m.size + 1)
            let decoded = output.withUnsafeMutableBufferPointer { out in
                payload.withUnsafeBufferPointer { src in
                    compression_decode_buffer(out.baseAddress!, out.count, src.baseAddress!, src.count,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            guard decoded == m.size else { throw APKImportError.invalidManifest }
            xml = Array(output.prefix(decoded))
        }
        guard Int(crc32(xml)) == m.crc, isAndroidManifest(xml) else {
            throw APKImportError.invalidManifest
        }
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index)
        for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1 }
        return crc
    }
    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in bytes { crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 0xff)] }
        return crc ^ 0xffffffff
    }

    /// Android compiled binary XML must contain a string pool and a root <manifest> node.
    private static func isAndroidManifest(_ b: [UInt8]) -> Bool {
        guard b.count >= 8, u16(b, 0) == 0x0003, u16(b, 2) == 8, u32(b, 4) == b.count else {
            return false
        }
        var cursor = 8, pool: (start: Int, header: Int, end: Int)?, root: Int?
        var depth = 0
        while cursor < b.count {
            guard b.count - cursor >= 8 else { return false }
            let kind = u16(b, cursor), header = u16(b, cursor + 2), size = u32(b, cursor + 4)
            guard header >= 8, size >= header, size <= b.count - cursor else { return false }
            if kind == 0x0001 {
                guard pool == nil, header >= 28 else { return false }
                pool = (cursor, header, cursor + size)
            } else if kind == 0x0102 {
                // ResXMLTree_node (16 bytes), followed by ResXMLTree_attrExt.
                guard header >= 16, size - header >= 20 else { return false }
                if depth == 0 {
                    guard root == nil else { return false }
                    root = u32(b, cursor + header + 4)
                }
                depth += 1
            } else if kind == 0x0103 {
                guard depth > 0, header >= 16, size - header >= 8 else { return false }
                depth -= 1
            }
            cursor += size
        }
        guard depth == 0, let p = pool, let name = root else { return false }
        let count = u32(b, p.start + 8), flags = u32(b, p.start + 16)
        let start = u32(b, p.start + 20), styles = u32(b, p.start + 24)
        guard count > 0, name < count, count <= (p.end - p.start - p.header) / 4,
              start >= p.header + count * 4, start < p.end - p.start else { return false }
        let stringEnd: Int
        if styles == 0 { stringEnd = p.end }
        else {
            guard styles >= start, styles <= p.end - p.start else { return false }
            stringEnd = p.start + styles
        }
        let offset = u32(b, p.start + p.header + name * 4)
        let position = p.start + start + offset
        guard position >= p.start + start, position < stringEnd else { return false }
        // The exact word "manifest" has eight UTF-16 units and eight UTF-8 bytes;
        // the compact length markers are unambiguous for this short identifier.
        if flags & 0x100 != 0 {
            let expected = [UInt8(8), UInt8(8)] + Array("manifest".utf8) + [0]
            return position + expected.count <= stringEnd && Array(b[position..<(position + expected.count)]) == expected
        }
        let expected: [UInt8] = [8, 0] + Array("manifest".utf8).flatMap { [$0, UInt8(0)] } + [0, 0]
        return position + expected.count <= stringEnd && Array(b[position..<(position + expected.count)]) == expected
    }
}

/// A provider URL is usable only while access is held. Stage a bounded private copy
/// under a coordinated read, then release the provider before the TV transfer.
enum APKImport {
    static func stage(_ source: URL, to destination: URL, folder: URL? = nil) throws {
        let scope = folder ?? source
        let accessing = scope.startAccessingSecurityScopedResource()
        defer { if accessing { scope.stopAccessingSecurityScopedResource() } }
        if let folder {
            try APKFolder.verifyDirectChild(source, of: folder)
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        do {
            coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
                result = Result { try copyAndValidate(readable, to: destination) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw APKImportError.unreadableProvider }
            try result.get()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func copyAndValidate(_ source: URL, to destination: URL) throws {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw APKImportError.notFile }
        if let size = values.fileSize, size > APKValidator.maxBytes { throw APKImportError.invalidSize }
        let read = try FileHandle(forReadingFrom: source)
        defer { try? read.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw APKImportError.unreadableProvider
        }
        let write = try FileHandle(forWritingTo: destination)
        defer { try? write.close() }
        var total = 0
        while let chunk = try read.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            total += chunk.count
            guard total <= APKValidator.maxBytes else { throw APKImportError.invalidSize }
            try write.write(contentsOf: chunk)
        }
        guard total > 0 else { throw APKImportError.invalidSize }
        try write.close()
        try APKValidator.validate(at: destination)
    }
}
