import Foundation

/// Enumerates only immediate children in a deliberately selected directory.
/// Never follows a symlink or descends into other directories.
enum APKFolder {
    struct Entry: Identifiable, Sendable {
        let url: URL
        let bytes: Int?
        var id: URL { url }
    }

    static func verifyDirectChild(_ source: URL, of directory: URL) throws {
        guard directory.isFileURL, source.isFileURL,
              source.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              source.pathExtension.lowercased() == "apk" else {
            throw APKImportError.notFile
        }
        let parent = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let file = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard parent.isDirectory == true, parent.isSymbolicLink != true,
              file.isRegularFile == true, file.isSymbolicLink != true else { throw APKImportError.notFile }
    }

    static func list(_ directory: URL) throws -> [Entry] {
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var result: Result<[Entry], Error>?
        coordinator.coordinate(readingItemAt: directory, options: .withoutChanges, error: &error) { readable in
            result = Result {
                let parent = try readable.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard parent.isDirectory == true, parent.isSymbolicLink != true else { throw APKImportError.notFile }
                let files = try FileManager.default.contentsOfDirectory(
                    at: readable, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
                return files.compactMap { url -> Entry? in
                    guard url.pathExtension.lowercased() == "apk",
                          (try? verifyDirectChild(url, of: readable)) != nil else { return nil }
                    // Preserve the original user-selected security scope, not a
                    // coordinator-temporary location, for the later staging operation.
                    return Entry(url: directory.appendingPathComponent(url.lastPathComponent),
                                 bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize)
                }.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
            }
        }
        if let error { throw error }
        guard let result else { throw APKImportError.unreadableProvider }
        return try result.get()
    }
}
