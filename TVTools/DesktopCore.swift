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

enum RemoteGesture {
    static func command(x: CGFloat, y: CGFloat) -> (Int, String)? {
        let distance = max(abs(x), abs(y))
        if distance < 10 { return (23, "确认") }
        if distance < 22 { return nil }
        if abs(x) > abs(y) { return x > 0 ? (22, "右") : (21, "左") }
        return y > 0 ? (20, "下") : (19, "上")
    }
}

enum DeliveryPolicy {
    static func frameLimit(_ advertised: UInt32) -> Int {
        // We negotiate legacy ADB 1.0. Never exceed the peer's advertised limit.
        min(4096, advertised == 0 ? 4096 : Int(advertised))
    }

    static func preferFile(brand: String, banner: String, sdk: Int) -> Bool {
        let identity = (brand + " " + banner).lowercased()
        return sdk <= 0 || ["小米", "红米", "xiaomi", "redmi", "mitv"].contains { identity.contains($0) }
    }

    static func denied(_ reply: String) -> Bool {
        let value = reply.lowercased()
        return value.contains("install apk has be disabled from pm by system default") ||
            value.range(of: #"install_switch_flag\s*[:=]\s*0\b"#, options: .regularExpression) != nil
    }

    enum Mode { case direct, deploy, fileInstall, confirm, save }
    enum Route: Equatable { case session, stream, legacy, confirm, save }

    static func route(_ mode: Mode, denied: Bool, banner: String, sdk: Int, preferSession: Bool = false, preferFile: Bool = false) -> Route {
        if mode == .save { return .save }
        if mode == .confirm || denied { return .confirm }
        // Some TCL firmware accepts SEND/STAT but its package manager cannot
        // open even a verified /data/local/tmp file. Use a session from byte 0.
        let x32 = banner.lowercased().split(separator: ";").contains {
            $0 == "ro.product.model=x32a0" || $0 == "device::ro.product.model=x32a0"
        }
        if mode == .deploy && sdk >= 21 && (preferSession || x32) && !preferFile { return .session }
        if mode == .deploy || mode == .fileInstall || preferFile { return .legacy }
        let fields = banner.replacingOccurrences(of: "\0", with: "").components(separatedBy: ";")
        let cmd = fields.contains { field in
            let part = field.components(separatedBy: "features=")
            return part.count == 2 && part[1].split(separator: ",").contains("cmd")
        }
        if preferSession && sdk >= 21 { return .session }
        if cmd && (sdk == 0 || sdk >= 24) { return .stream }
        return sdk >= 21 ? .session : .legacy
    }

    static func sessionID(_ response: String) -> Int? {
        guard !denied(response) else { return nil }
        let lines = DesktopParser.lines(response)
        guard !lines.contains(where: { $0.lowercased().hasPrefix("failure") || $0.lowercased().hasPrefix("error") }),
              let line = lines.last, line.hasPrefix("Success: created install session ["),
              line.hasSuffix("]"), let bracket = line.lastIndex(of: "["),
              let value = Int(line[line.index(after: bracket)...].dropLast()), value > 0, value <= Int32.max else { return nil }
        return value
    }

    static func writeSucceeded(_ reply: String, expected: Int? = nil) -> Bool {
        let lines = DesktopParser.lines(reply)
        guard !denied(reply), let line = lines.last,
              !lines.contains(where: { $0.lowercased().hasPrefix("failure") || $0.lowercased().hasPrefix("error") })
        else { return false }
        if line == "Success" { return true }
        let parts = line.split(separator: " ")
        guard parts.count == 4, parts[0] == "Success:", parts[1] == "streamed", parts[3] == "bytes",
              let count = Int(parts[2]), count > 0 else { return false }
        return expected == nil || count == expected
    }

    // Only a definitive open error naming THIS file is safe to act on.
    // A missing/ambiguous result may mean the installation already ran.
    static func cannotOpen(_ reply: String, path: String) -> Bool {
        guard !denied(reply), path.hasPrefix("/"), path.hasSuffix(".apk") else { return false }
        let lines = DesktopParser.lines(reply)
        guard !lines.contains(where: {
            let text = $0.lowercased()
            return text.contains("success") || text.contains("install_failed") ||
                text.contains("securityexception") || text.contains("permission denial") || text.contains("restricted")
        }) else { return false }
        return lines.contains("Error: Unable to open file: \(path)")
    }

    static func sessionUnsupported(_ reply: String) -> Bool {
        let s = reply.lowercased()
        return ["unknown command: install-create", "unknown command: install-write",
                "unknown command 'install-create'", "unknown command 'install-write'"].contains { s.contains($0) }
    }

    static func mediaFileID(_ reply: String) -> Int? {
        let lines = DesktopParser.lines(reply)
        guard lines.count == 1, let text = lines.first, text.hasPrefix("Row: 0 _id="),
              let id = Int(text.dropFirst("Row: 0 _id=".count)), id > 0 else { return nil }
        return id
    }

    static func installerError(_ reply: String) -> Bool {
        let text = reply.lowercased()
        return ["error:", "exception", "permission denial", "unable to resolve",
                "not found", "not allowed", "does not exist"].contains { text.contains($0) }
    }

    static func changed(before: String?, after: String?) -> Bool {
        guard let before, let after, !after.isEmpty else { return false }
        return before != after
    }

    static func packagePath(_ reply: String) -> String? {
        linesForPackage(reply).first
    }

    static func linesForPackage(_ reply: String) -> [String] {
        DesktopParser.lines(reply).filter { $0.hasPrefix("package:/") && $0.hasSuffix(".apk") }
    }

    static func succeeded(_ reply: String) -> Bool {
        let lines = DesktopParser.lines(reply)
        return !denied(reply) && lines.last == "Success" &&
            !lines.contains { $0.lowercased().hasPrefix("failure") || $0.lowercased().hasPrefix("error") }
    }
}

struct StoreItem: Identifiable {
    let name, package, version, info: String
    let sdk: Int
    let symbol: String
    let desktop: Bool
    let url: String
    let bytes: Int
    let hash: String
    var id: String { package }
    var release: URL { URL(string: URL(string: url)!.deletingLastPathComponent().absoluteString
        .replacingOccurrences(of: "/releases/download/", with: "/releases/tag/"))! }
    func supports(_ api: Int) -> Bool {
        api == 0 || (api >= sdk && (package != "app.orchard.tv.lite" || api <= 20))
    }

    static let items = [
        StoreItem(name: "Aerial 标准版", package: "app.orchard.tv", version: "v2.33", info: "整齐的应用网格、壁纸和航拍屏保。支持系统主页选择。", sdk: 21, symbol: "mountain.2.fill", desktop: true,
                  url: "https://github.com/pengchujin/aerial-tv/releases/download/v2.33/aerial-standard.apk", bytes: 3273085, hash: "91e8ed8e9c68d0351b6f4fcad0a0f16b8471cc9896923138b5172858d40d8ad9"),
        StoreItem(name: "Aerial Lite", package: "app.orchard.tv.lite", version: "1.53", info: "仅适用于 Android 4.0 至 4.4 的旧电视。", sdk: 14, symbol: "leaf.fill", desktop: true,
                  url: "https://github.com/pengchujin/aerial-tv/releases/download/v2.33/aerial-lite.apk", bytes: 1020401, hash: "5c3b13dd679d2376117d673e189bc84cb6efae05f0ff00214707299a2ae59ac7"),
        StoreItem(name: "Projectivy Launcher", package: "com.spocky.projengmenu", version: "4.74", info: "自定义频道和应用行，适合电视和投影仪。", sdk: 0, symbol: "rectangle.3.group.fill", desktop: true,
                  url: "https://github.com/spocky/miproja1/releases/download/4.74/ProjectivyLauncher-4.74-c101-xda-release.apk", bytes: 11488308, hash: "754b13d8ed9cf12d1b42c99c0e79c41a61e4516ec36d0710ce3d8f6283e509fc"),
        StoreItem(name: "TV Desktop", package: TVDesktopRelease.package, version: TVDesktopRelease.version, info: "轻量应用网格。上游使用调试签名。", sdk: 19, symbol: "square.grid.2x2.fill", desktop: true,
                  url: TVDesktopRelease.downloadURL, bytes: TVDesktopRelease.bytes, hash: TVDesktopRelease.sha256),
        StoreItem(name: "Jellyfin TV", package: "org.jellyfin.androidtv", version: "v0.20.2", info: "在电视上浏览自己的 Jellyfin 媒体库。", sdk: 23, symbol: "play.tv.fill", desktop: false,
                  url: "https://github.com/jellyfin/jellyfin-androidtv/releases/download/v0.20.2/jellyfin-androidtv-v0.20.2-release.apk", bytes: 29957352, hash: "c7e2c84f916a43d8403b117d64cfd289d0fac16fa86233e9aa06acdf90ac9701"),
        StoreItem(name: "Nova Video Player", package: "org.courville.nova", version: "v6.6.16", info: "播放本地与局域网影片，通用架构版。", sdk: 0, symbol: "film.fill", desktop: false,
                  url: "https://github.com/nova-video-player/aos-AVP/releases/download/v6.6.16/org.courville.nova-2678156-6.6.16-20261218.2236-universal-release.apk", bytes: 94836179, hash: "3b15e7d54ea154af25154d8ec24cafc237994bc4e51101be6e6679eb4daca102"),
        StoreItem(name: "Moonlight", package: "com.limelight", version: "v12.2", info: "将家中电脑的游戏串流到电视。", sdk: 21, symbol: "gamecontroller.fill", desktop: false,
                  url: "https://github.com/moonlight-stream/moonlight-android/releases/download/v12.2/app-nonRoot-release.apk", bytes: 11137885, hash: "a871f6190365386ef3ac5722a016d4da015ee1555631ec257f6e5dc3f4a45fe0"),
        StoreItem(name: "TV Bro", package: "com.phlox.tvwebbrowser", version: "v3.2.0", info: "可用遥控器操作的网页浏览器，使用系统 WebView。", sdk: 0, symbol: "globe", desktop: false,
                  url: "https://github.com/truefedex/tv-bro/releases/download/v3.2.0/tvbro-3.2.0-generic-geckoExcluded.apk", bytes: 4123317, hash: "4e610697825f57b468c5da13a66b9473411d0a39282d2cf4759ca475613de510"),
        StoreItem(name: "Aerial Views", package: "com.neilturner.aerialviews", version: "1.9.1", info: "给支持更换屏保的设备添加风景视频。", sdk: 24, symbol: "photo.on.rectangle", desktop: false,
                  url: "https://github.com/theothernt/AerialViews/releases/download/1.9.1/aerial-views-1.9.1.apk", bytes: 10052800, hash: "304ebd233ce814125c6228dd99eeb7a28ff7017b85824e11a2550d6efc8c755b"),
    ]
    static func aerial(_ api: Int) -> StoreItem { items[(14...20).contains(api) ? 1 : 0] }
}

enum APKSource {
    static func guardItem(_ metadata: String) -> StoreItem? {
        let parts = metadata.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 2, let n = Int(parts[0]), (100001..<30000000).contains(n),
              parts[1].count == 64, parts[1].allSatisfy({ $0.isHexDigit }) else { return nil }
        return StoreItem(name: "Aerial 守护版", package: "app.orchard.tv", version: "v2.33-guard",
                         info: "独立打开试用，不提供标准 HOME 入口。", sdk: 21, symbol: "shield", desktop: true,
                         url: "https://github.com/pengchujin/aerial-tv/releases/download/v2.33/aerial-guard.apk",
                         bytes: n, hash: String(parts[1]))
    }
    static let guardEdition: StoreItem? = {
        guard let file = Bundle.main.url(forResource: "guard-info", withExtension: "txt"),
              let info = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return guardItem(info)
    }()

    static func resource(_ package: String, hash: String?, bytes: Int?) -> String? {
        if let g = guardEdition, package == g.package, hash == g.hash, bytes == g.bytes { return "aerial-guard" }
        guard let item = StoreItem.items.first(where: { $0.package == package }),
              item.hash == hash, item.bytes == bytes else { return nil }
        switch package {
        case "app.orchard.tv": return "aerial-standard"
        case "app.orchard.tv.lite": return "aerial-lite"
        default: return nil
        }
    }

    static func metadata(for url: URL) -> URL? {
        let p = url.pathComponents
        guard url.scheme == "https", url.host == "github.com", p.count == 7,
              p[3] == "releases", p[4] == "download",
              [p[1],p[2],p[5],p[6]].allSatisfy({ $0.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._+-]*$"#, options: .regularExpression) != nil }),
              p[6].hasSuffix(".apk") else { return nil }
        return URL(string: "https://api.github.com/repos/\(p[1])/\(p[2])/releases/tags/\(p[5])")
    }
}

enum AdReview {
    // Deliberately narrow. A name containing "ad" or "push" is not evidence.
    static let known: Set<String> = [
        "com.tcl.ads", "com.tcl.bootad", "com.tcl.bootadservice", "com.miui.systemAdSolution",
        "com.coocaa.ads", "com.tianci.ad", "com.changhong.ads", "com.konka.ads",
        "com.hisense.business.ad", "com.hisense.service.ad", "com.hisense.tv.advertisement"
    ]
    static func state(_ raw: String) -> Int? {
        let rows = DesktopParser.lines(raw).filter { $0.hasPrefix("User 0:") }
        guard rows.count == 1 else { return nil }
        let fields = rows[0].split(whereSeparator: { $0.isWhitespace }).filter { $0.hasPrefix("enabled=") }
        guard fields.count == 1 else { return nil }
        return Int(fields[0].dropFirst("enabled=".count))
    }
    static func restoreCommand(_ pkg: String, previous: Int, current: Int?) -> String? {
        guard known.contains(pkg), current == 3, previous == 0 || previous == 1 else { return nil }
        return "pm \(previous == 0 ? "default-state" : "enable") --user 0 \(pkg)"
    }
}
