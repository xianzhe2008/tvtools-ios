import Foundation

@main
struct DesktopCoreTests {
    static func require(_ condition: @autoclosure () -> Bool, _ description: String) {
        if !condition() { fatalError("FAIL: \(description)") }
        print("PASS: \(description)")
    }

    static func main() async {
        let factory = HomeComponent("com.vendor.launcher/.Main")!
        let guardBuild = APKSource.guardItem("3200000 " + String(repeating: "a", count: 64))
        require(guardBuild?.package == "app.orchard.tv" && guardBuild?.supports(28) == true && guardBuild?.supports(19) == false, "guard edition supported on SDK 28")
        require(APKSource.guardItem("1000000 bad") == nil, "guard digest required")
        let pinned = StoreItem.aerial(28)
        let lite = StoreItem.aerial(19)
        require(APKSource.resource(pinned.package, hash: pinned.hash, bytes: pinned.bytes) == "aerial-standard", "SDK 28 bundled Aerial")
        require(APKSource.resource(lite.package, hash: lite.hash, bytes: lite.bytes) == "aerial-lite", "SDK 19 bundled Lite")
        require(APKSource.resource(pinned.package, hash: lite.hash, bytes: pinned.bytes) == nil, "no silent substitution when digest changes")
        require(APKSource.resource(lite.package, hash: lite.hash, bytes: 1) == nil, "no invalid offline length")
        require(APKSource.metadata(for: URL(string: pinned.url)!)?.absoluteString == "https://api.github.com/repos/pengchujin/aerial-tv/releases/tags/v2.33", "fixed GitHub API fallback")
        require(APKSource.metadata(for: URL(string: "https://invalid.example/u/r/releases/download/tag/a.apk")!) == nil, "reject unknown endpoint")
        require(AdReview.state("User 0: installed=true hidden=false enabled=0 enabledComponents:") == 0, "default app state")
        require(AdReview.state("User 10: enabled=0") == nil, "do not affect another user")
        require(AdReview.state("User 0: enabled=3\nUser 0: enabled=1") == nil, "ambiguous original state")
        require(AdReview.restoreCommand("com.tcl.bootad", previous: 0, current: 3) == "pm default-state --user 0 com.tcl.bootad", "restore default")
        require(AdReview.restoreCommand("com.tcl.ads", previous: 1, current: 3) == "pm enable --user 0 com.tcl.ads", "restore explicit enable")
        require(AdReview.restoreCommand("com.tcl.ads", previous: 3, current: 3) == nil, "never restore a pre-disabled app")
        require(AdReview.restoreCommand("com.tcl.cyberui", previous: 0, current: 3) == nil, "keep TCL stock launcher")
        require(!AdReview.known.contains("com.thirdparty.push"), "no heuristic batch changes")
        let official = HomeComponent("com.gathin.tvhome/.MainActivity")!
        require(factory == HomeComponent("com.vendor.launcher/com.vendor.launcher.Main"), "canonical component")
        require(HomeComponent("android/com.android.internal.app.ResolverActivity") == nil, "framework resolver excluded")
        require(HomeComponent("com.fake/.ChooserActivity") == nil, "chooser excluded")
        require(HomeComponent("Error: com.foo/.Main") == nil, "error output rejected")
        require(HomeComponent("com.foo/.Main;reboot") == nil, "shell injection rejected")
        require(!AndroidIdentifier.validPackage("com.foo;reboot"), "package shell injection rejected")
        require(DesktopParser.query("No activities found") == [], "known empty result")
        require(DesktopParser.query("Unknown command: query-activities") == nil, "unsupported query is unknown")
        require(DesktopParser.query("2 activities found:\nActivity #0:\n  priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\n  com.vendor.launcher/.Main\nActivity #1:\n  com.gathin.tvhome/.MainActivity") == [official, factory], "modern brief query")
        require(DesktopParser.query("2 activities found:\ncom.vendor.launcher/.Main") == nil, "truncated count rejected")
        require(DesktopParser.query("com.vendor.launcher/.Main\nError: something") == nil, "mixed output rejected")
        require(DesktopParser.resolved("priority=0 preferredOrder=0\ncom.vendor.launcher/.Main") == factory, "resolve metadata supported")
        require(DesktopParser.resolved("com.vendor.launcher/.Main\ncom.gathin.tvhome/.MainActivity") == nil, "ambiguous resolution rejected")
        require(DesktopParser.resolved("android/com.android.internal.app.ResolverActivity") == nil, "no default when chooser shown")
        require(DesktopParser.packages("package:com.foo\npackage:com.foobar") == Set(["com.foo", "com.foobar"]), "exact package identifiers")
        require(DesktopParser.packages("package:com.foo\nPermission denied") == nil, "partial package list rejected")
        require(DesktopParser.packages("") == nil, "empty package list is unknown")
        require(DesktopParser.foreground("mResumedActivity: ActivityRecord{abc u0 com.vendor.launcher/.Main t5}") == factory, "legacy foreground")
        require(DesktopParser.foreground("topResumedActivity=ActivityRecord{abc u0 com.gathin.tvhome/.MainActivity t3}") == official, "modern foreground")
        require(DesktopParser.foreground("Error: com.gathin.tvhome/.MainActivity") == nil, "non-foreground log rejected")
        let legacy = await DesktopService.inspect { command in
            if command.hasPrefix("cmd package") { return "Unknown command" }
            if command.hasPrefix("pm query-activities") { return "com.vendor.launcher/.Main\ncom.gathin.tvhome/.MainActivity" }
            if command.hasPrefix("pm resolve-activity") { return "com.vendor.launcher/.Main" }
            if command == "pm list packages -s" { return "package:com.vendor.launcher" }
            if command == "pm list packages -e" { return "package:com.vendor.launcher\npackage:com.gathin.tvhome" }
            fatalError("Unexpected command: \(command)")
        }
        require(legacy.querySupported && legacy.current == factory, "legacy pm fallback")
        require(legacy.protectedPackages == Set([factory.package, official.package]), "all HOME packages protected")
        require(legacy.isSystem(factory) == true && legacy.isSystem(official) == false, "system package classification")
        require(legacy.isEnabled(official) == true, "enabled state")
        require(legacy.canChangeApps, "confirmed query allows non-protected changes")
        let unknown = await DesktopService.inspect { _ in "permission denied" }
        require(!unknown.querySupported && unknown.current == nil && !unknown.canChangeApps, "unknown firmware fails closed")
        require(unknown.isEnabled(factory) == nil && unknown.isSystem(factory) == nil, "unknown remains unknown")
        require(TVDesktopRelease.sha256.count == 64 && TVDesktopRelease.bytes == 436858, "pinned release metadata")
        require(DeliveryPolicy.frameLimit(1024) == 1024, "small negotiated ADB frame")
        require(DeliveryPolicy.frameLimit(0) == 4096 && DeliveryPolicy.frameLimit(262144) == 4096, "legacy frame bound")
        require(DeliveryPolicy.preferFile(brand: "小米/Redmi", banner: "", sdk: 28), "Xiaomi starts with sync")
        require(DeliveryPolicy.preferFile(brand: "", banner: "device::ro.product.model=MiTV", sdk: 30), "MiTV banner fallback")
        require(DeliveryPolicy.route(.direct, denied: false, banner: "device::features=cmd", sdk: 30, preferFile: true) == .legacy, "file first overrides streaming")
        require(DeliveryPolicy.route(.fileInstall, denied: true, banner: "", sdk: 28) == .confirm, "policy wins over compatibility")
        require(DeliveryPolicy.route(.confirm, denied: false, banner: "", sdk: 28, preferFile: true) == .confirm, "explicit installer remains explicit")
        require(DeliveryPolicy.route(.save, denied: false, banner: "", sdk: 28, preferFile: true) == .save, "transfer-only never submits")
        require(DeliveryPolicy.route(.deploy, denied: true, banner: "", sdk: 28) == .confirm, "deploy respects installer policy")
        require(DeliveryPolicy.route(.deploy, denied: false, banner: "features=cmd", sdk: 30) == .legacy, "deploy stages complete file")
        require(DeliveryPolicy.mediaFileID("Row: 0 _id=321") == 321, "unique media id")
        require(DeliveryPolicy.mediaFileID("Row: 0 _id=1\nRow: 1 _id=2") == nil, "ambiguous media id")
        require(DeliveryPolicy.mediaFileID("Row: 0 _id=12; foo") == nil, "invalid media id")
        let locked = "Get install_switch_flag: 0\ninstall apk has be disabled from pm by system default!"
        require(DeliveryPolicy.denied(locked), "TCL refusal")
        require(!DeliveryPolicy.succeeded(locked + "\nSuccess"), "denial overrides success")
        let tcl = "device::ro.product.model=x32a0;features=shell_v2,cmd,stat_v2;\0"
        let apk = "/data/local/tmp/app.orchard.tv-ABCDEF.apk"
        let enabled = "Get install_switch_flag: 1\r\ninstall apk has be enabled from pm by user!\r\n"
        let refusedFile = enabled + "Error: Unable to open file: \(apk)\r\n"
        require(DeliveryPolicy.route(.deploy, denied: false, banner: tcl, sdk: 28) == .session, "x32a0 one tap uses a session")
        require(DeliveryPolicy.route(.deploy, denied: false, banner: "", sdk: 28, preferSession: true) == .session, "TCL one tap uses a session")
        require(DeliveryPolicy.route(.deploy, denied: true, banner: tcl, sdk: 28, preferSession: true) == .confirm, "respect disabled switch on TCL")
        require(DeliveryPolicy.route(.fileInstall, denied: false, banner: tcl, sdk: 28, preferSession: true) == .legacy, "explicit file install preserved")
        require(DeliveryPolicy.route(.deploy, denied: false, banner: tcl, sdk: 19, preferSession: true) == .legacy, "no session before SDK 21")
        require(DeliveryPolicy.cannotOpen(refusedFile, path: apk), "TCL enabled but unable to open target")
        require(!DeliveryPolicy.cannotOpen(refusedFile, path: apk + ".apk"), "unrelated path")
        for bad in ["", enabled, locked + "\n" + refusedFile, refusedFile + "Success", refusedFile + "Failure [INSTALL_FAILED_USER_RESTRICTED]"] {
            require(!DeliveryPolicy.cannotOpen(bad, path: apk), "no second install for unclear or restricted reply")
        }
        require(DeliveryPolicy.sessionID(enabled + "Success: created install session [55]") == 55, "handle TCL prefix")
        require(DeliveryPolicy.writeSucceeded(enabled + "Success: streamed 3273085 bytes", expected: 3273085), "complete write")
        require(!DeliveryPolicy.writeSucceeded("Success: streamed 3273084 bytes", expected: 3273085), "short session write")
        require(!DeliveryPolicy.writeSucceeded("Error: bad\nSuccess", expected: 3273085), "ambiguous write")
        require(DeliveryPolicy.sessionUnsupported("Failure [无法创建安装会话] Error: unknown command 'install-create'"), "unsupported session")
        require(DeliveryPolicy.route(.direct, denied: false, banner: tcl, sdk: 28) == .stream, "x32a0 advertised stream")
        require(DeliveryPolicy.route(.direct, denied: true, banner: tcl, sdk: 28) == .confirm, "denial only user confirmation")
        require(DeliveryPolicy.route(.save, denied: true, banner: tcl, sdk: 28) == .save, "explicit save never installs")
        require(DeliveryPolicy.route(.confirm, denied: false, banner: tcl, sdk: 28) == .confirm, "explicit confirmation")
        require(DeliveryPolicy.route(.direct, denied: false, banner: "device::features=no_cmd", sdk: 28) == .session, "no substring match")
        require(DeliveryPolicy.route(.direct, denied: false, banner: tcl, sdk: 19) == .legacy, "old firmware")
        require(DeliveryPolicy.installerError("Error: Activity not started, unable to resolve Intent"), "no installer")
        require(!DeliveryPolicy.installerError("Starting: Intent { dat=file:///sdcard/Download/a.apk }"), "request accepted")
        require(DeliveryPolicy.changed(before: "", after: "package:/a.apk"), "new install")
        require(!DeliveryPolicy.changed(before: nil, after: "package:/a.apk"), "unknown before")
        require(!DeliveryPolicy.changed(before: "same", after: "same"), "old package is not a new install")
        require(DeliveryPolicy.changed(before: "v1", after: "v2"), "changed package")
        require(DeliveryPolicy.packagePath("package:/data/app/x/base.apk\n") != nil, "valid path")
        require(DeliveryPolicy.route(.direct, denied: false, banner: tcl, sdk: 28, preferSession: true) == .session, "TCL standard session")
        require(DeliveryPolicy.route(.direct, denied: true, banner: tcl, sdk: 28, preferSession: true) == .confirm, "no session when denied")
        require(DeliveryPolicy.sessionID("Success: created install session [140]") == 140, "valid install session")
        require(DeliveryPolicy.sessionID("Failure [140]") == nil, "invalid session")
        require(DeliveryPolicy.writeSucceeded("Success: streamed 3273085 bytes"), "session write ack")
        require(!DeliveryPolicy.writeSucceeded("install_switch_flag: 0\nSuccess"), "denial on write")
        require(DeliveryPolicy.succeeded("Success\r\n"), "full success line")
        require(!DeliveryPolicy.succeeded("Failure [bad]\nSuccess"), "ambiguous response")
        require(StoreItem.aerial(19).package == "app.orchard.tv.lite", "legacy recommendation")
        require(StoreItem.aerial(21).package == "app.orchard.tv", "standard recommendation")
        require(!StoreItem.aerial(19).supports(30), "legacy excluded on modern TV")
        require(StoreItem.items.filter { !$0.desktop }.count == 5, "bundled app listing")
        require(Set(StoreItem.items.map(\.package)).count == StoreItem.items.count, "unique entries")
        for item in StoreItem.items {
            require(item.hash.count == 64 && item.hash.allSatisfy { $0.isHexDigit } &&
                    item.bytes > 0 && item.release.host == "github.com" && item.url.hasSuffix(".apk") &&
                    AndroidIdentifier.validPackage(item.package), "release metadata \(item.name)")
        }
        require(RemoteGesture.command(x: 2, y: 3)?.0 == 23, "tap")
        require(RemoteGesture.command(x: 13, y: -2) == nil, "ignore small drift")
        require(RemoteGesture.command(x: 4, y: -22)?.0 == 19, "up")
        require(RemoteGesture.command(x: 0, y: 44)?.0 == 20, "down")
        require(RemoteGesture.command(x: -32, y: 10)?.0 == 21, "left")
        require(RemoteGesture.command(x: 50, y: -15)?.0 == 22, "right")
        require(DisplayOption.awake.next("6", enabled: true, capability: "") == 7, "preserve other power bits")
        require(DisplayOption.awake.next("7", enabled: false, capability: "") == 6, "clear AC bit only")
        require(DisplayOption.ambient.next("null", enabled: true, capability: "") == nil, "unknown AOD not written")
        require(DisplayOption.ambient.next("0", enabled: true, capability: "false") == nil, "unsupported AOD")
        require(DisplayOption.ambient.next("0", enabled: true, capability: "true") == 1, "supported AOD")
        let aerial = StoreItem.items[0]
        let testFeed = UpdateFeed(schema: 1, revision: 5, build: 32, bytes: 1300000, version: "4.4.1",
            sha256: String(repeating: "5", count: 64), notes: "", fileFirstBrands: ["小米/Redmi"],
            releases: [.init(package: aerial.package, version: "2.34", tag: "v2.34", asset: "standard.apk",
                              sha256: aerial.hash, bytes: 50000)])
        let encoded = try! JSONEncoder().encode(testFeed)
        let valid = try! UpdateFeed.decode(encoded)
        require(valid.apply(aerial).url == "https://github.com/pengchujin/aerial-tv/releases/download/v2.34/standard.apk", "fixed release repository")
        require(valid.ipa.absoluteString == "https://xianzhe2008.github.io/tv/TVTools-4.4.1-32-Compat.ipa", "fixed IPA host")
        require((try? UpdateFeed.decode(encoded, minimum: 6)) == nil, "reject stale feed")
        let badData = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "standard.apk", with: "../bad.apk")
        require((try? UpdateFeed.decode(Data(badData.utf8))) == nil, "reject external paths")
        print("DesktopCoreTests PASS")
    }
}
