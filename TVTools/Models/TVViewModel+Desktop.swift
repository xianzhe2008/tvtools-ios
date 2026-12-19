import Foundation

extension TVViewModel {
    func inspectDesktops() async {
        let report = await DesktopService.inspect { [client] command in
            try await client.shell(command)
        }
        guard isConnected else { desktopReport = nil; return }
        desktopReport = report
        desktopStatus = report.querySupported
            ? "查询到 \(report.candidates.count) 个 HOME 入口"
            : "固件未返回可验证的 HOME 清单"
        appendLog("HOME：\(desktopStatus)；默认解析：\(report.current?.id ?? "未知")")
        for candidate in report.candidates { appendLog("HOME 候选：\(candidate.id)") }
    }

    func restoreAllDesktops() {
        guard isConnected, !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            await inspectDesktops()
        }
    }

    func previewDesktop(_ component: HomeComponent) {
        guard isConnected, !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            await inspectDesktops()
            guard let report = desktopReport, report.candidates.contains(component),
                  report.isEnabled(component) != false else {
                desktopStatus = "未能确认该入口仍可用，已取消预览"; return
            }
            do {
                let reply = try await client.shell("am start \(DesktopService.intent) -n \(shellQuote(component.id))")
                appendLog("预览 \(component.id)：\(reply)")
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                let foreground = DesktopParser.foreground(await topActivity())
                desktopStatus = foreground == component
                    ? "预览已确认；默认桌面未修改"
                    : "已请求预览，无法确认目标处于前台，请看电视屏幕"
            } catch { desktopStatus = "预览失败：\(error.localizedDescription)" }
        }
    }

    /// The upstream README documents this explicit activity. This preview is
    /// also available for old Android versions without package query-activities.
    func previewOfficialDesktop() {
        guard isConnected, !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            let enabled = (try? await client.shell("pm list packages -e")).flatMap(DesktopParser.packages)
            guard enabled?.contains(TVDesktopRelease.package) == true else {
                desktopStatus = "未确认 TV Desktop 已安装并启用，请先安装或在应用页启用"
                return
            }
            do {
                // Known upstream MainActivity, no default HOME mutation.
                let reply = try await client.shell("am start -n com.gathin.tvhome/.MainActivity")
                appendLog("TV Desktop 预览：\(reply)")
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                let foreground = DesktopParser.foreground(await topActivity())
                desktopStatus = foreground?.package == TVDesktopRelease.package
                    ? "TV Desktop 已在前台，默认桌面未修改"
                    : "已请求启动 TV Desktop，无法确认前台，请看电视屏幕"
            } catch { desktopStatus = "TV Desktop 预览失败：\(error.localizedDescription)" }
        }
    }

    func restoreFactoryDesktop() {
        guard isConnected, !isBusy else { return }
        desktopNextStep = "恢复：在设置 → 应用 → 默认应用 → 主页应用，选择原厂桌面。若该包被停用，先在应用页启用已确认的原厂包，再测试主页键。本工具不会停用或卸载第三方桌面。"
        appendLog(desktopNextStep)
        openTVSettings()
    }

    func homeKeyTest() {
        guard isConnected, !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await client.shell("input keyevent 3")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let foreground = DesktopParser.foreground(await topActivity())
                await inspectDesktops()
                if let foreground, let current = desktopReport?.current, foreground == current {
                    desktopStatus = "主页键已验证：\(foreground.package)"
                } else {
                    desktopStatus = "实际前台：\(foreground?.id ?? "未知")；默认解析：\(desktopReport?.current?.id ?? "未知")。请观察电视。"
                }
                appendLog(desktopStatus)
            } catch { desktopStatus = "主页键测试失败：\(error.localizedDescription)" }
        }
    }

    func installOfficialDesktop() {
        guard sdkInt == 0 || sdkInt >= TVDesktopRelease.minSDK else {
            installError = "电视 Android SDK 低于 19，不支持该版本"; return
        }
        let app = CatalogApp(name: "TV Desktop", package: TVDesktopRelease.package,
                             version: TVDesktopRelease.version, url: TVDesktopRelease.downloadURL,
                             desc: "GitHub 固定发布版本")
        installCatalogApp(app, setHome: true, expectedSHA256: TVDesktopRelease.sha256,
                          expectedBytes: TVDesktopRelease.bytes)
    }
}
