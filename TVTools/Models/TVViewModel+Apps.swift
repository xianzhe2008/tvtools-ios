import SwiftUI
import UIKit
import CryptoKit

extension TVViewModel {
    func refreshPackages() async throws {
        let out = try await client.shell("pm list packages")
        guard let all = DesktopParser.packages(out) else {
            throw ADBError.syncFailed("应用列表返回无法解析")
        }
        let dis = try await client.shell("pm list packages -d")
        guard let disabled = DesktopParser.packages(dis) ?? (DesktopParser.lines(dis).isEmpty ? Set<String>() : nil) else {
            throw ADBError.syncFailed("停用列表返回无法解析")
        }
        packages = all.sorted()
        disabledPackages = disabled.sorted()
        disabledPackageSet = disabled
        appendLog("共 \(packages.count) 个包，已停用 \(disabledPackages.count) 个")
    }
    func loadPackages() {
        guard !isBusy, isConnected else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do { try await refreshPackages() }
            catch { appendLog("列包失败: \(error.localizedDescription)") }
        }
    }
    func packageAction(_ pkg: String, _ action: String) {
        guard !isBusy, isConnected, AndroidIdentifier.validPackage(pkg) else { return }
        let cmd: String
        switch action {
        case "disable": cmd = "pm disable-user --user 0 \(pkg)"
        case "enable": cmd = "pm enable \(pkg)"
        case "uninstall": cmd = "pm uninstall --user 0 \(pkg)"
        case "restore": cmd = "cmd package install-existing --user 0 \(pkg)"
        case "launch": cmd = "am start -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER -p \(pkg)"
        case "clear": cmd = "pm clear \(pkg)"
        default: return
        }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                if ["disable", "uninstall", "clear"].contains(action) {
                    await inspectDesktops()
                    guard let report = desktopReport, report.canChangeApps,
                          !report.protectedPackages.contains(pkg), !Self.isProtectedPackage(pkg) else {
                        appendLog("已阻止操作：当前桌面、关键包或 HOME 查询不完整。请先确认电视回退路径。")
                        return
                    }
                }
                appendLog("$ \(cmd)")
                var out = try await client.shell(cmd)
                if action == "launch", out.lowercased().contains("error") || out.lowercased().contains("unable to resolve") {
                    out = try await client.shell("monkey -p \(pkg) -c android.intent.category.LAUNCHER 1")
                }
                appendLog("\(pkg) \(action): \(out.isEmpty ? "(无输出)" : out)")
                if action != "launch" && action != "clear" { try await refreshPackages() }
            } catch { appendLog("失败: \(error.localizedDescription)") }
        }
    }
    static func isProtectedPackage(_ pkg: String) -> Bool {
        pkg == "android" || pkg == "com.spocky.projengmenu" || pkg == TVDesktopRelease.package || PackageInfo.meta(for: pkg).advice == "不要动" ||
        ["systemui", "settings", "packageinstaller", "launcher", "desktop", "home", "inputmethod", "permissioncontroller", "orchard.tv"].contains {
            pkg.lowercased().contains($0)
        }
    }

    /// 去广告停用候选：只含明确标「可删」且非关键包；设置/安装器/原厂桌面/输入法等永不入选。
    /// 停用可逆（应用页点启用恢复），执行前 UI 逐项列出并经用户确认；不承诺去掉所有广告。
    var batchCandidates: [String] {
        return packages.filter { pkg in
            PackageInfo.meta(for: pkg).advice == "可删"
                && !disabledPackages.contains(pkg)
                && !Self.isProtectedPackage(pkg)
                && !(desktopReport?.protectedPackages.contains(pkg) ?? false)
        }
    }
    func batchDisable() {
        guard isConnected, !isBusy else { return }
        let list = batchCandidates
        guard !list.isEmpty else { appendLog("没有可批量停用的广告预装"); return }
        isBusy = true
        Task {
            defer { isBusy = false }
            await inspectDesktops()
            guard let report = desktopReport, report.canChangeApps else {
                appendLog("无法确认 HOME 清单，取消批量停用"); return
            }
            for pkg in list where !report.protectedPackages.contains(pkg) && !Self.isProtectedPackage(pkg) {
                let out = (try? await client.shell("pm disable-user --user 0 \(pkg)")) ?? ""
                appendLog("停用 \(pkg): \(out.isEmpty ? "(无输出)" : out)")
            }
            try? await refreshPackages()
        }
    }

    func makeExport() {
        guard !packages.isEmpty else { appendLog("先列出全部应用再导出"); return }
        var lines = ["TV桌面工具 · 已装应用清单", "品牌型号: \(deviceInfo.first(where: { $0.0 == "品牌" })?.1 ?? "") \(deviceInfo.first(where: { $0.0 == "型号" })?.1 ?? "")", "共 \(packages.count) 个，已停用 \(disabledPackages.count) 个", ""]
        for pkg in packages {
            let m = PackageInfo.meta(for: pkg)
            lines.append("\(m.name)\t\(pkg)\t\(m.advice)\(disabledPackages.contains(pkg) ? "\t已停用" : "")")
        }
        exportText = lines.joined(separator: "\n")
    }
}
