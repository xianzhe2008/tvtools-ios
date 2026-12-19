import Foundation

/// Android package identifiers and exact, canonical component names.
enum AndroidIdentifier {
    static func validPackage(_ value: String) -> Bool {
        // Android's framework package "android" is valid but never a launcher candidate.
        value.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)*$"#,
                    options: .regularExpression) != nil && value.utf8.count <= 255
    }
}

struct HomeComponent: Hashable, Identifiable {
    let package: String
    let activity: String
    var id: String { "\(package)/\(activity)" }
    init?(_ raw: String) {
        let fields = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        let pkg = String(fields[0])
        let name = String(fields[1])
        guard AndroidIdentifier.validPackage(pkg), pkg != "android",
              name.range(of: #"^\.?[A-Za-z_$][A-Za-z0-9_$]*(\.[A-Za-z_$][A-Za-z0-9_$]*)*$"#,
                         options: .regularExpression) != nil else { return nil }
        let fullName = name.hasPrefix(".") ? pkg + name : name
        let leaf = fullName.split(separator: ".").last?.lowercased() ?? ""
        guard !leaf.contains("resolveractivity"), !leaf.contains("chooseractivity") else { return nil }
        package = pkg
        activity = fullName
    }
}

struct DesktopReport: Equatable {
    let candidates: [HomeComponent]
    let current: HomeComponent?
    let querySupported: Bool
    let systemPackages: Set<String>?
    let enabledPackages: Set<String>?
    var protectedPackages: Set<String> {
        Set(candidates.map(\.package)).union(current.map { [$0.package] } ?? [])
    }
    func isSystem(_ home: HomeComponent) -> Bool? { systemPackages.map { $0.contains(home.package) } }
    func isEnabled(_ home: HomeComponent) -> Bool? { enabledPackages.map { $0.contains(home.package) } }
    var canChangeApps: Bool { querySupported && !candidates.isEmpty }
}

enum DesktopParser {
    static func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    static func packages(_ text: String) -> Set<String>? {
        let rows = lines(text)
        guard !rows.isEmpty else { return nil }
        var result = Set<String>()
        for line in rows {
            guard line.hasPrefix("package:") else { return nil }
            let pkg = String(line.dropFirst(8))
            guard AndroidIdentifier.validPackage(pkg) else { return nil }
            result.insert(pkg)
        }
        return result
    }
    static func query(_ text: String) -> [HomeComponent]? {
        let rows = lines(text)
        guard !rows.isEmpty else { return nil }
        if rows == ["No activities found"] || rows == ["0 activities found:"] { return [] }
        // A successful --brief answer is a list of components, sometimes with
        // count/index and priority metadata. Unknown/error output is not evidence.
        var result = [HomeComponent]()
        var expected: Int?
        for row in rows {
            if let home = HomeComponent(row) { result.append(home); continue }
            if row.range(of: #"^\d+ activit(y|ies) found:?$"#, options: .regularExpression) != nil {
                expected = Int(row.split(separator: " ").first ?? "")
            } else if row.range(of: #"^Activity #\d+:$"#, options: .regularExpression) != nil ||
                        row.hasPrefix("priority=") { continue }
            else { return nil }
        }
        if let expected, expected != result.count { return nil }
        guard !result.isEmpty || expected == 0 else { return nil }
        return Array(Set(result)).sorted { $0.id < $1.id }
    }
    static func resolved(_ text: String) -> HomeComponent? {
        let rows = lines(text)
        let components = rows.compactMap(HomeComponent.init)
        guard components.count == 1,
              rows.allSatisfy({ HomeComponent($0) != nil || $0.hasPrefix("priority=") }) else { return nil }
        return components.first
    }
    static func foreground(_ text: String) -> HomeComponent? {
        for line in lines(text) where line.contains("ResumedActivity") {
            for word in line.split(whereSeparator: { $0.isWhitespace }) {
                if let component = HomeComponent(String(word)) { return component }
            }
        }
        return nil
    }
}

struct DesktopService {
    static let intent = "-a android.intent.action.MAIN -c android.intent.category.HOME"
    typealias Shell = (String) async throws -> String
    static func inspect(shell: Shell) async -> DesktopReport {
        var candidates: [HomeComponent]?
        var current: HomeComponent?
        for prefix in ["cmd package", "pm"] {
            if candidates == nil, let response = try? await shell("\(prefix) query-activities --brief \(intent)") {
                candidates = DesktopParser.query(response)
            }
            if current == nil, let response = try? await shell("\(prefix) resolve-activity --brief \(intent)") {
                current = DesktopParser.resolved(response)
            }
        }
        let system = (try? await shell("pm list packages -s")).flatMap(DesktopParser.packages)
        let enabled = (try? await shell("pm list packages -e")).flatMap(DesktopParser.packages)
        return DesktopReport(candidates: candidates ?? [], current: current, querySupported: candidates != nil,
                             systemPackages: system, enabledPackages: enabled)
    }
}

/// Pinned upstream release. No downloaded binary is trusted without matching
/// the SHA-256 published in the official release metadata and release notes.
enum TVDesktopRelease {
    static let version = "2.5"
    static let package = "com.gathin.tvhome"
    static let tag = "v2.5-tv.1"
    static let minSDK = 19
    static let bytes = 436858
    static let sha256 = "0f56aa43e9abe7a2472d322a6a21b0e2f54d73b810b436ebfa52038bc700aaef"
    static let repository = "https://github.com/zzusec/tv-desktop"
    static let releaseURL = URL(string: repository + "/releases/tag/" + tag)!
    static let downloadURL = repository + "/releases/download/" + tag + "/tv-desktop-2.5.apk"
}
