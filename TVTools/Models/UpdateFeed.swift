import Foundation

/// Configuration is data only. Identifiers, repositories and Android actions stay in the binary.
struct UpdateFeed: Codable {
    let schema, revision, build, bytes: Int
    let version, sha256, notes: String
    let fileFirstBrands: [String]
    let releases: [Release]
    struct Release: Codable {
        let package, version, tag, asset, sha256: String
        let bytes: Int
    }
    static let base = URL(string: "https://xianzhe2008.github.io/tv/")!
    static let endpoint = base.appendingPathComponent("updates.json")
    var ipa: URL { Self.base.appendingPathComponent("TVTools-\(version)-\(build)-Compat.ipa") }
    static func valid(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) == (s.startIndex..<s.endIndex)
    }
    static func decode(_ data: Data, minimum: Int = 0) throws -> UpdateFeed {
        guard data.count <= 65536 else { throw URLError(.dataLengthExceedsMaximum) }
        let feed = try JSONDecoder().decode(Self.self, from: data)
        let brands = Set(["小米/Redmi","TCL/雷鸟","创维/酷开","海信/Vidda","索尼","飞利浦","长虹","康佳","夏普"])
        guard feed.schema == 1, feed.revision >= max(1, minimum), feed.build > 0,
              (100000...104857600).contains(feed.bytes), feed.notes.count <= 250,
              valid(feed.version, #"^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$"#),
              valid(feed.sha256, #"^[a-f0-9]{64}$"#),
              Set(feed.fileFirstBrands).isSubset(of: brands),
              Set(feed.releases.map(\.package)).count == feed.releases.count else {
            throw URLError(.cannotParseResponse)
        }
        for r in feed.releases {
            guard StoreItem.items.contains(where: { $0.package == r.package }),
                  valid(r.tag, #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,79}$"#),
                  valid(r.asset, #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,180}\.apk$"#),
                  valid(r.version, #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,39}$"#),
                  valid(r.sha256, #"^[a-f0-9]{64}$"#), (5...536870912).contains(r.bytes) else {
                throw URLError(.cannotParseResponse)
            }
        }
        return feed
    }
    func apply(_ item: StoreItem) -> StoreItem {
        guard let r = releases.first(where: { $0.package == item.package }),
              let base = item.url.components(separatedBy: "/releases/download/").first else { return item }
        return StoreItem(name: item.name, package: item.package, version: r.version, info: item.info,
                         sdk: item.sdk, symbol: item.symbol, desktop: item.desktop,
                         url: base + "/releases/download/" + r.tag + "/" + r.asset,
                         bytes: r.bytes, hash: r.sha256)
    }
}

enum DisplayOption: String, Identifiable {
    case ambient = "AOD 息屏常显"
    case awake = "交流供电时保持唤醒"
    var id: String { rawValue }
    var key: String { self == .ambient ? "secure doze_always_on" : "global stay_on_while_plugged_in" }
    func next(_ old: String, enabled: Bool, capability: String) -> Int? {
        if self == .ambient {
            let known = ["true","1"].contains(capability)
            guard !["false","0"].contains(capability),
                  old == "0" || old == "1" || (old == "null" && known) else { return nil }
            return enabled ? 1 : 0
        }
        guard let bits = Int(old), (0...15).contains(bits) else { return nil }
        return enabled ? bits | 1 : bits & ~1
    }
}
