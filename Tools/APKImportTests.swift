import Foundation

@main
struct APKImportTests {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func path(_ name: String) -> URL { directory.appendingPathComponent(name) }
        for name in ["stored.apk", "deflated.bin", "utf16.apk"] {
            try APKValidator.validate(at: path(name))
            print("PASS valid APK structure: \(name)")
        }
        for name in ["bad-root.apk", "text-xml.apk", "ordinary.zip", "plain.apk",
                     "truncated.apk", "duplicate.apk", "bundle.apks", "bad-crc.apk",
                     "bad-offset.apk", "folder.apk", "empty.apk", "oversize.apk"] {
            do {
                try APKValidator.validate(at: path(name))
                fatalError("Invalid package accepted: \(name)")
            } catch {
                print("PASS rejected: \(name) (\(error.localizedDescription))")
            }
        }
        // Simulate a File Provider returning a generic file (rather than an APK UTI).
        let staged = path("private-copy.apk")
        try APKImport.stage(path("deflated.bin"), to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        try APKValidator.validate(at: staged)
        let stagedBytes = try Data(contentsOf: staged)
        let sourceBytes = try Data(contentsOf: path("deflated.bin"))
        guard stagedBytes == sourceBytes else { fatalError("File contents changed") }
        let badStage = path("bad-private-copy.apk")
        do {
            try APKImport.stage(path("ordinary.zip"), to: badStage)
            fatalError("Staged non-APK")
        } catch {
            guard !FileManager.default.fileExists(atPath: badStage.path) else { fatalError("Invalid stage not cleaned") }
            print("PASS failed import cleaned private stage")
        }
        let chosen = path("user-selected")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let local = chosen.appendingPathComponent("TV.APK")
        try FileManager.default.copyItem(at: path("stored.apk"), to: local)
        try FileManager.default.copyItem(at: path("ordinary.zip"), to: chosen.appendingPathComponent("fake.zip"))
        try FileManager.default.createDirectory(at: chosen.appendingPathComponent("folder.apk"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: chosen.appendingPathComponent("link.apk"), withDestinationURL: path("stored.apk"))
        let listed = try APKFolder.list(chosen)
        guard listed.count == 1, listed[0].url.lastPathComponent == "TV.APK" else { fatalError("Folder listing leaked unsupported/nonregular file") }
        let folderStage = path("folder-stage.apk")
        try APKImport.stage(listed[0].url, to: folderStage, folder: chosen)
        try APKValidator.validate(at: folderStage)
        for outside in [path("stored.apk"), chosen.appendingPathComponent("link.apk"), chosen.appendingPathComponent("folder.apk")] {
            do { try APKFolder.verifyDirectChild(outside, of: chosen); fatalError("Folder access escaped selected regular file") }
            catch { print("PASS rejected outside/nonregular file: \(outside.lastPathComponent)") }
        }
        print("PASS explicit-folder selection lists and stages APK only")
        print("APK import regression tests passed")
    }
}
