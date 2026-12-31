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
        print("APK import regression tests passed")
    }
}
