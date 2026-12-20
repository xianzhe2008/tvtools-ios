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

    var batchCandidates: [String] {
        packages.filter { pkg in
            AdReview.known.contains(pkg) && !disabledPackageSet.contains(pkg) &&
            !Self.isProtectedPackage(pkg) && !(desktopReport?.protectedPackages.contains(pkg) ?? false)
        }
    }

    private func appState(_ pkg: String) async throws -> Int? {
        guard AdReview.known.contains(pkg) else { return nil }
        return AdReview.state(try await client.shellOnce("dumpsys package \(pkg) | grep 'User 0:'"))
    }

    func batchDisable(restore: Bool = false) {
        guard isConnected, !isBusy, let host = client.connectedHost else { return }
        let banner = client.deviceBanner
        let requested = restore ? adBackup.keys.sorted() : batchCandidates
        guard !requested.isEmpty else { return }
        isBusy = true
        adStatus = "正在核对系统应用和主页…"
        Task {
            defer { isBusy = false; syncConnection() }
            await inspectDesktops()
            guard let report = desktopReport, report.canChangeApps, let system = report.systemPackages,
                  let enabled = report.enabledPackages else {
                adStatus = "电视没有返回完整的应用与主页清单，已停止。"
                return
            }
            var completed = 0
            do {
                for pkg in requested where AdReview.known.contains(pkg) && system.contains(pkg) &&
                    !report.protectedPackages.contains(pkg) && !Self.isProtectedPackage(pkg) {
                    guard client.connectedHost == host, client.deviceBanner == banner else { throw ADBError.notConnected }
                    guard let state = try await appState(pkg) else { continue }
                    let command: String
                    if restore {
                        guard let previous = adBackup[pkg],
                              let restoreCommand = AdReview.restoreCommand(pkg, previous: previous, current: state)
                        else { continue }
                        command = restoreCommand
                    } else {
                        guard enabled.contains(pkg), state == 0 || state == 1 else { continue }
                        adBackup[pkg] = state
                        command = "pm disable-user --user 0 \(pkg)"
                    }
                    guard client.connectedHost == host, client.deviceBanner == banner else { throw ADBError.notConnected }
                    _ = try await client.shellOnce(command)
                    let now = try await appState(pkg)
                    appendLog("\(restore ? "恢复" : "停用") \(pkg) · 原状态 \(state) · 复核 \(now.map { String($0) } ?? "未知")")
                    if restore {
                        if now == adBackup[pkg] { adBackup.removeValue(forKey: pkg); completed += 1 }
                    } else if now == 3 { completed += 1 }
                    else if now == state { adBackup.removeValue(forKey: pkg) }
                }
                try await refreshPackages()
                adStatus = "已核实\(restore ? "恢复" : "停用") \(completed)/\(requested.count) 项。其余未操作或未确认。"
            } catch {
                adStatus = "操作中断，已核实 \(completed) 项。请检查应用列表，未自动重试。"
                appendLog(error.localizedDescription)
            }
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
