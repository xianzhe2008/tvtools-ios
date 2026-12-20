import Foundation

/// 文件下载（delegate 分块落盘，不占主线程，带真实进度与可取消任务）
final class APKDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var task: URLSessionDownloadTask?
    var onProgress: ((Int64, Int64) -> Void)?
    func download(from url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            var req = URLRequest(url: url, timeoutInterval: 20)
            if url.host == "api.github.com" { req.setValue("application/octet-stream", forHTTPHeaderField: "Accept") }
            task = session.downloadTask(with: req)
            task?.resume()
        }
    }
    func cancel() { task?.cancel() }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString).apk")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            guard let response = downloadTask.response else {
                try? FileManager.default.removeItem(at: dest)
                throw URLError(.badServerResponse)
            }
            continuation?.resume(returning: (dest, response))
        } catch { continuation?.resume(throwing: error) }
        continuation = nil
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation?.resume(throwing: error); continuation = nil }
        session.finishTasksAndInvalidate()
    }
}

enum APKStorage {
    static func bundled(_ package: String, hash: String?, bytes: Int?) -> URL? {
        guard let name = APKSource.resource(package, hash: hash, bytes: bytes) else { return nil }
        return Bundle.main.url(forResource: name, withExtension: "apk")
    }

    static func cache(_ hash: String?) -> URL? {
        guard let hash, hash.count == 64, hash.allSatisfy({ $0.isHexDigit }),
              let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return root.appendingPathComponent("VerifiedAPK", isDirectory: true).appendingPathComponent(hash + ".apk")
    }

    static func remember(_ file: URL, at target: URL) throws {
        let fm = FileManager.default
        let folder = target.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: target.path) { try fm.copyItem(at: file, to: target) }
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey,.contentModificationDateKey])
        let sorted = files.compactMap { url -> (URL, Int, Date)? in
            guard url.pathExtension == "apk", let v = try? url.resourceValues(forKeys: [.fileSizeKey,.contentModificationDateKey]) else { return nil }
            return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 > $1.2 }
        var size = 0
        for (url, length, _) in sorted {
            if size + length > 200 * 1_048_576 { try? fm.removeItem(at: url) }
            else { size += length }
        }
    }

    // Never trust a URL from the JSON. Construct the API URL from the original repository and a numeric id.
    static func alternative(_ original: URL, expected: Int) async throws -> URL {
        struct Asset: Decodable { let id: Int64; let name: String; let size: Int }
        struct Release: Decodable { let assets: [Asset] }
        guard let meta = APKSource.metadata(for: original) else { throw URLError(.badURL) }
        let (bytes, response) = try await URLSession.shared.data(for: URLRequest(url: meta, timeoutInterval: 12))
        guard response.url == meta, (response as? HTTPURLResponse)?.statusCode == 200,
              bytes.count <= 4_194_304,
              let asset = try JSONDecoder().decode(Release.self, from: bytes).assets.first(where: {
                  $0.name == original.lastPathComponent && $0.size == expected && $0.id > 0
              }) else { throw URLError(.badServerResponse) }
        return meta.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("assets").appendingPathComponent(String(asset.id))
    }
}
