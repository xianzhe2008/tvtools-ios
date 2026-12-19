import Foundation

extension TVViewModel {
    func inspectDesktops() async {
        let report = await DesktopService.inspect { [client] command in
            try await client.shell(command)
        }
        guard isConnected else { desktopReport = nil; return }
        desktopReport = report
        let pkg = aerialItem.package
        if report.enabledPackages?.contains(pkg) == true {
            let reply = try? await client.shell("dumpsys package \(pkg) | grep -m 1 versionName=")
            if let line = DesktopParser.lines(reply ?? "").first, line.hasPrefix("versionName=") {
                aerialVersion = String(line.dropFirst(12).prefix(48))
            } else { aerialVersion = "" }
        } else { aerialVersion = "" }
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
                let reply = try await client.shellOnce("am start \(DesktopService.intent) -n \(shellQuote(component.id))")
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
                let reply = try await client.shellOnce("am start -n com.gathin.tvhome/.MainActivity")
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
                _ = try await client.shellOnce("input keyevent 3")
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

    var aerialItem: StoreItem {
        let item = StoreItem.aerial(sdkInt)
        return feed?.apply(item) ?? item
    }

    var aerialHome: HomeComponent? {
        desktopReport?.candidates.first { $0.package == aerialItem.package }
    }

    var aerialPresent: Bool {
        desktopReport?.enabledPackages?.contains(aerialItem.package) == true || aerialHome != nil
    }

    var aerialSummary: String {
        guard isConnected else { return "连接后检查电视上的版本与主页入口" }
        guard let report = desktopReport else { return "尚未核对，请刷新桌面" }
        let prefix = aerialVersion.isEmpty ? "Aerial" : "Aerial \(aerialVersion)"
        if report.current?.package == aerialItem.package { return "\(prefix) · 系统当前默认主页" }
        if aerialHome != nil { return "\(prefix) · 已找到主页入口，可预览" }
        if aerialVersion.lowercased().contains("guard") { return "\(prefix) · 守护版，无标准主页入口。可先打开试用。" }
        if aerialPresent {
            return report.querySupported ? "\(prefix) 已启用，但未发现主页入口。请核对是否为守护版。" : "\(prefix) 已启用，固件不支持核对主页入口。"
        }
        return "未确认 Aerial 已启用。可先在「应用」查看是否停用。"
    }

    func previewAerial() {
        if let home = aerialHome { previewDesktop(home); return }
        guard isConnected, !isBusy, aerialPresent else { return }
        let pkg = aerialItem.package
        let activity = pkg.hasSuffix(".lite") ? ".HomeActivity" : ".MainActivity"
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let reply = try await client.shellOnce("am start -n \(pkg)/\(activity)")
                appendLog("打开 Aerial \(reply.prefix(180))")
                try? await Task.sleep(nanoseconds: 900_000_000)
                desktopStatus = DesktopParser.foreground(await topActivity())?.package == pkg
                    ? "已确认 Aerial 在前台，未改变默认主页"
                    : "未能确认前台，请在电视「我的应用」里打开 Aerial"
            } catch { desktopStatus = "打开请求未确认，请检查电视" }
        }
    }

    func checkDelivery() {
        guard !isBusy, pendingDelivery, let host = deliveryHost else { return }
        guard client.isConnected else { connect(to: host); return }
        isBusy = true
        Task {
            defer { isBusy = false }
            await readDeliveryResult()
        }
    }

    func readDeliveryResult() async {
        guard let host = deliveryHost, host == client.connectedHost, deliveryBanner == client.deviceBanner else {
            receipt = "电视连接已变化，请重新核对设备"
            return
        }
        installPhase = "正在查询应用和主页入口…"
        defer { installPhase = ""; syncConnection() }
        do {
            if let pkg = savedPackage, await verifyChange(pkg) { return }
            try await refreshPackages()
            await inspectDesktops()
            guard client.isConnected else { throw ADBError.notConnected }
            if let pkg = savedPackage {
                receipt = packages.contains(pkg) ? "应用已存在，未确认本次更新" :
                    (installSubmitted ? "未查到目标应用，请查看电视是否等待确认" : "未查到目标应用，尚未发出安装请求")
            } else { receipt = "已刷新应用与桌面，请核对应用列表" }
            if installError.hasPrefix("连接中断") { installError = "" }
            appendLog(receipt)
        } catch {
            receipt = "暂时无法查询，请重新连接这台电视"
            appendLog("安装复核失败 \(error.localizedDescription)")
        }
    }
}
