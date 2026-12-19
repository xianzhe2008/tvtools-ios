import SwiftUI
import UIKit
import CryptoKit

extension TVViewModel {
    func installAPK(url: URL, setHomePackage: String? = nil) {
        guard !isBusy, isConnected, url.pathExtension.lowercased() == "apk" else { appendLog("请先连接电视并选择 APK 文件"); return }
        isBusy = true
        installError = ""; desktopNextStep = ""
        let fileName = "tvtools-\(UUID().uuidString).apk"
        appendLog("推送 \(fileName) …")
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try FileManager.default.copyItem(at: url, to: tempURL)
                let handle = try FileHandle(forReadingFrom: tempURL)
                let header = try handle.read(upToCount: 4)
                try handle.close()
                guard header == Data([0x50, 0x4B, 0x03, 0x04]) else { throw ADBError.syncFailed("请选择有效的 APK 文件") }
                try await pushAndInstall(tempURL: tempURL, setHomePackage: setHomePackage)
            } catch {
                installError = error.localizedDescription
                appendLog("安装失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
            isBusy = false; clearTransferProgress()
        }
    }
    func updateProgress(sentBytes: Int64, totalBytes: Int64, generation: Int) {
        guard generation == progressGeneration else { return }
        // 进度回调节流：传输分片很密，逐片刷 @Published 会拖卡主线程；
        // 120ms 合并一次，传完（sent==total）必刷，最终百分比准确。
        let now = Date()
        if sentBytes < totalBytes, now.timeIntervalSince(lastProgressUI) < 0.12 { return }
        lastProgressUI = now
        let total = max(totalBytes, 0)
        let sent = min(max(sentBytes, 0), total)
        progressSentBytes = sent
        progressTotalBytes = total
        progress = total > 0 ? Double(sent) / Double(total) : 0
        if total > 0, sent == total, installPhase.hasPrefix("正在传输") {
            installPhase = "APK 数据已传完，电视正在处理安装…"
        }
    }
    func beginTransfer(totalBytes: Int64, label: String) {
        progressGeneration += 1
        progressTotalBytes = max(totalBytes, 0)
        progressSentBytes = 0
        progress = 0
        installPhase = label
    }
    private func clearTransferProgress() {
        progressGeneration += 1
        progress = 0
        installPhase = ""
        progressSentBytes = 0
        progressTotalBytes = 0
    }
    /// TCL shell 对 /data/local/tmp 无写权限（Permission denied 实测），
    /// 先逐个探测可写目录，探到哪个用哪个；全不可写则走流式安装不落文件。
    func probeWritableDir() async -> String? {
        if let writableDir { return writableDir }
        let candidates = ["/sdcard/Download", "/storage/emulated/0/Download", "/sdcard",
                          "/storage/emulated/0", "/mnt/sdcard/Download", "/data/media/0/Download",
                          "/data/local/tmp"]
        let script = candidates.map {
            "touch \($0)/.tvtools_probe 2>/dev/null && echo OK:\($0) && rm -f \($0)/.tvtools_probe"
        }.joined(separator: "; ")
        let out = (try? await client.shell(script)) ?? ""
        for line in out.split(separator: "\n") where line.hasPrefix("OK:") {
            let dir = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard candidates.contains(dir) else { continue }
            writableDir = dir
            appendLog("电视可写目录: \(dir)")
            return dir
        }
        appendLog("电视上没探到可写目录（探测输出: \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))），改走流式安装")
        return nil
    }
    /// 安装策略只读检测：识别电视端 InstallConfig/系统属性的明确拒绝信号，
    /// 不写属性、不修改安全设置；遇到明确拒绝时停止静默 PM 命令。
    /// 返回 (PM 路线可用, 系统安装器开关原值)。
    func detectInstallPolicy() async -> (pmAllowed: Bool, installerSwitch: String) {
        func prop(_ key: String) async -> String {
            let out = (try? await client.shell("getprop \(key)")) ?? ""
            let v = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? "(空)" : v
        }
        installPhase = "正在检测电视安装策略…"
        let pmSwitch = await prop("persist.tcl.debug.installapk")
        let installerSwitch = await prop("persist.tcl.installapk.enable")
        let query = (try? await client.shell("content query --uri content://com.tcl.providers.config/InstallConfig --projection config_content")) ?? ""
        appendLog("安装策略检测：pm开关=\(pmSwitch)，安装器开关=\(installerSwitch)，InstallConfig=\(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "无结果" : "有配置")（只检测，未改任何开关）")
        let explicitVendorDenial = query.localizedCaseInsensitiveContains("Get install_switch_flag: 0")
        let knownDenial = explicitVendorDenial || pmSwitch == "0"
        if knownDenial {
            let evidence = explicitVendorDenial
                ? "TCL InstallConfig 查询明确返回 install_switch_flag=0"
                : "只读系统属性 persist.tcl.debug.installapk=0（与已观察到的拒绝提示一致）"
            appendLog("⚠ \(evidence)：这是电视侧安装策略信号，不是本应用仅凭文件校验作出的猜测。已停止静默 PM 安装路线；不会写属性或绕过策略。请在电视上手动检查：主页→设置→设备偏好设置→安全性和限制→未知来源（菜单依固件可能不同）；若按来源授权，只允许你信任的 APK 打开器。")
            installPhase = "电视策略禁止静默安装，准备系统安装器…"
        } else if pmSwitch != "1" && pmSwitch != "(空)" {
            appendLog("安装策略属性返回非标准值 \(pmSwitch)，无法据此定性；仅尝试一次正常 PM 安装，以电视实际回复为准。只读检测，未改设置。")
        }
        if installerSwitch != "1" && installerSwitch != "(空)" {
            appendLog("电视安装器开关=\(installerSwitch)，系统安装器也可能受策略限制；若无确认界面，请按电视固件检查未知来源设置。")
        }
        return (!knownDenial, installerSwitch)
    }
    private func isExplicitInstallPolicyDenial(_ text: String) -> Bool {
        let value = text.lowercased()
        return value.contains("get install_switch_flag: 0")
            || value.contains("install apk has be disabled from pm by system default")
    }
    /// 电视上文件大小（字节），查不到返回 -1。
    func remoteFileSize(_ path: String) async -> Int64 {
        let out = (try? await client.shell("stat -c %s \(shellQuote(path)) 2>/dev/null || wc -c < \(shellQuote(path))")) ?? ""
        return Int64(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }
    static func installSucceeded(_ response: String) -> Bool {
        DesktopParser.lines(response).contains { $0 == "Success" || $0 == "Success（电视安装器）" }
    }
    /// 当前前台 Activity（判断安装器是否真的弹出来）。
    func topActivity() async -> String {
        let out = (try? await client.shell("dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|mResumedActivity' | head -2")) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// v3.4.2 单次传输：落盘文件供 PM 或系统安装器复用；无可写目录时才尝试唯一一次流式安装。
    /// InstallConfig/属性/实际回复若明确拒绝静默 PM，就停止后续 PM 安装命令，不修改电视安全设置。
    func pushAndInstall(tempURL: URL, setHomePackage: String?, expectedPackage: String? = nil) async throws {
        var (pmAllowed, installerSwitch) = await detectInstallPolicy()
        let totalBytes = Int64((try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        guard totalBytes > 0 else { throw ADBError.syncFailed("APK 文件为空") }
        let fileName = tempURL.lastPathComponent
        let knownPackage = expectedPackage ?? setHomePackage
        if let pkg = knownPackage, !AndroidIdentifier.validPackage(pkg) { throw ADBError.syncFailed("APK 包名无效") }
        let previouslyInstalled: Bool?
        if let pkg = knownPackage {
            let list = (try? await client.shell("pm list packages")).flatMap(DesktopParser.packages)
            previouslyInstalled = list.map { $0.contains(pkg) }
        } else { previouslyInstalled = nil }
        var out = ""
        var pushedPath: String? = nil

        // 单次传输到独立的本次任务文件；不复用仅大小相等的旧文件。
        if let dir = await probeWritableDir() {
            let target = "\(dir)/\(fileName)"
            beginTransfer(totalBytes: totalBytes, label: "正在传输到电视（只传一次）…")
            let generation = progressGeneration
            do {
                try await client.pushFile(localURL: tempURL, remotePath: target) { [weak self] sent, total in
                    Task { @MainActor in self?.updateProgress(sentBytes: sent, totalBytes: total, generation: generation) }
                }
                let landed = await remoteFileSize(target)
                if landed == totalBytes {
                    pushedPath = target
                    appendLog("传输完成且大小一致：\(target)（\(landed) 字节）")
                } else {
                    appendLog("传输后大小不一致：电视 \(landed) 字节，本地 \(totalBytes) 字节")
                }
            } catch { appendLog("传输失败（\(error.localizedDescription)）") }
        }

        // 路线1：已落盘 APK 的常规 pm 安装。明确策略拒绝后不再尝试其它 PM 安装命令。
        if pmAllowed, let pushedPath {
            installPhase = "已传完，路线1：电视内部安装…"
            var candidates = [pushedPath]
            for destDir in ["/data/local/tmp", "/storage/emulated/0/Download", "/mnt/sdcard/Download", "/data/media/0/Download"] {
                let dest = "\(destDir)/\(fileName)"
                if dest == pushedPath { continue }
                let cpOut = (try? await client.shell("cp \(shellQuote(pushedPath)) \(shellQuote(dest)) && echo CP_OK || echo CP_FAIL")) ?? ""
                appendLog("电视内复制到 \(dest): \(cpOut.contains("CP_OK") ? "成功" : "失败")")
                if cpOut.contains("CP_OK") { candidates.append(dest) }
            }
            for path in candidates where pmAllowed {
                out = (try? await client.shell("pm install -r -t \(shellQuote(path))")) ?? ""
                appendLog("路线1 pm install \(path): \(out.isEmpty ? "(无输出)" : out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))")
                if Self.installSucceeded(out) { break }
                if isExplicitInstallPolicyDenial(out) {
                    pmAllowed = false
                    installPhase = "电视策略禁止静默安装，准备系统安装器…"
                    appendLog("电视明确拒绝静默安装；停止其余 PM 安装命令，不尝试改系统策略。")
                    break
                }
                out = (try? await client.shell("cmd package install -r -t --user 0 \(shellQuote(path))")) ?? ""
                appendLog("路线1 cmd package install \(path): \(out.isEmpty ? "(无输出)" : out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))")
                if Self.installSucceeded(out) { break }
                if isExplicitInstallPolicyDenial(out) {
                    pmAllowed = false
                    installPhase = "电视策略禁止静默安装，准备系统安装器…"
                    appendLog("电视明确拒绝静默安装；停止其余 PM 安装命令，不尝试改系统策略。")
                    break
                }
            }
        } else if !pmAllowed {
            appendLog("路线1 跳过：电视策略明确拒绝静默 PM 安装")
        }

        // 无落盘路径且策略允许时才尝试一次流式安装，满足“只传一次”。
        if !Self.installSucceeded(out), pushedPath == nil, pmAllowed {
            installPhase = "无可写目录，改走流式安装…"
            beginTransfer(totalBytes: totalBytes, label: "正在传输到电视（流式安装）…")
            let generation = progressGeneration
            out = (try? await client.streamInstall(localURL: tempURL) { [weak self] sent, total in
                Task { @MainActor in self?.updateProgress(sentBytes: sent, totalBytes: total, generation: generation) }
            }) ?? ""
            appendLog("流式安装结果: \(out.isEmpty ? "(无输出)" : out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
            if isExplicitInstallPolicyDenial(out) {
                pmAllowed = false
                installPhase = "电视策略禁止静默安装"
                appendLog("流式安装收到电视策略拒绝回复；不再重试 PM。没有可供系统安装器打开的落盘文件。")
            }
        }

        if !Self.installSucceeded(out), pushedPath == nil, !pmAllowed {
            installPhase = "电视策略禁止静默安装，且未找到可供系统安装器使用的存储路径"
            appendLog("未找到电视可写目录；不会重试静默 PM，也不会绕过策略。请在电视上手动允许可信来源后再重试。")
        }

        // 路线2：只请求电视系统安装器显示确认界面，安装决定仍由电视和用户完成。
        if !Self.installSucceeded(out), let pushedPath {
            installPhase = "路线2：调电视安装器，请看电视屏幕…"
            let mime = "application/vnd.android.package-archive"
            let pkgs = (try? await client.shell("pm list packages | grep -i -E 'packageinstaller|installer'")) ?? ""
            appendLog("电视上的安装器包: \(pkgs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(没查到)" : pkgs.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))")
            let resolve = (try? await client.shell("cmd package resolve-activity --brief -a android.intent.action.VIEW -t \(mime) 2>/dev/null | tail -1")) ?? ""
            appendLog("系统解析的安装器组件: \(resolve.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(无)" : resolve.trimmingCharacters(in: .whitespacesAndNewlines))")
            var variants: [(String, String)] = [
                ("原工具写法 VIEW+file", "am start -a android.intent.action.VIEW -d \(shellQuote("file://\(pushedPath)")) -t \(mime)"),
                ("VIEW+file+新任务+授权", "am start -a android.intent.action.VIEW -d \(shellQuote("file://\(pushedPath)")) -t \(mime) -f 0x10000001 --grant-read-uri-permission"),
                ("INSTALL_PACKAGE+file", "am start -a android.intent.action.INSTALL_PACKAGE -d \(shellQuote("file://\(pushedPath)")) -t \(mime) -f 0x10000000"),
            ]
            let comp = resolve.trimmingCharacters(in: .whitespacesAndNewlines)
            if HomeComponent(comp) != nil {
                variants.append(("指定系统解析组件", "am start -n \(shellQuote(comp)) -a android.intent.action.VIEW -d \(shellQuote("file://\(pushedPath)")) -t \(mime) -f 0x10000001 --grant-read-uri-permission"))
            }
            for pkg in ["com.android.packageinstaller", "com.google.android.packageinstaller", "com.tcl.packageinstaller"] where DesktopParser.packages(pkgs)?.contains(pkg) == true {
                variants.append(("指定组件 \(pkg)", "am start -n \(pkg)/.PackageInstallerActivity -a android.intent.action.VIEW -d \(shellQuote("file://\(pushedPath)")) -t \(mime) -f 0x10000001 --grant-read-uri-permission"))
            }
            if pushedPath.hasPrefix("/sdcard/") || pushedPath.contains("/Download/") {
                let doc = "content://com.android.externalstorage.documents/document/primary%3ADownload%2F\(fileName)"
                variants.append(("VIEW+content URI", "am start -a android.intent.action.VIEW -d \(shellQuote(doc)) -t \(mime) -f 0x10000001 --grant-read-uri-permission"))
            }
            var installerShown = false
            for (name, cmd) in variants {
                let r = (try? await client.shell(cmd)) ?? ""
                appendLog("路线2 写法「\(name)」电视回复: \(r.isEmpty ? "(无输出)" : r.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                let top = await topActivity()
                appendLog("路线2 写法「\(name)」后前台: \(top.isEmpty ? "(查不到)" : top.prefix(160))")
                if top.lowercased().contains("installer") || top.lowercased().contains("packageinstaller") {
                    installerShown = true
                    appendLog("安装器已弹到电视前台，请用遥控器检查应用信息并决定是否安装")
                    break
                }
                if previouslyInstalled == false, let pkg = knownPackage {
                    let path = (try? await client.shell("pm path \(pkg)")) ?? ""
                    if DesktopParser.lines(path).contains(where: { $0.hasPrefix("package:") }) { out = "Success（电视安装器）"; installerShown = true; break }
                }
            }
            if installerShown, !Self.installSucceeded(out) {
                installPhase = "等待你在电视上确认安装…"
                if previouslyInstalled == false, let pkg = knownPackage {
                    for _ in 0..<30 {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        let path = (try? await client.shell("pm path \(pkg)")) ?? ""
                        if DesktopParser.lines(path).contains(where: { $0.hasPrefix("package:") }) {
                            out = "Success（电视安装器）"
                            appendLog("路线2 成功：\(pkg) 已装到电视")
                            break
                        }
                    }
                    if !Self.installSucceeded(out) { appendLog("路线2 安装器弹了但等 60 秒没装好（电视上可能没点确认）") }
                } else {
                    appendLog("路线2 安装器已调起，但已有安装或安装前状态未知，不能依据包存在判定升级成功；请在电视上完成后刷新应用")
                }
            } else if !Self.installSucceeded(out) {
                let policyNote = (installerSwitch != "1" && installerSwitch != "(空)")
                    ? "电视安装器开关=\(installerSwitch)，策略可能也拦截了系统安装器。"
                    : "多种写法电视都没把安装器弹到前台。"
                appendLog("⚠ 路线2 失败：\(policyNote)请在电视上检查主页→设置→设备偏好设置→安全性和限制→未知来源（菜单依固件可能不同）；文件已在电视 \(pushedPath)，也可从电视文件管理器手动打开，系统权限仍由电视控制。")
                installPhase = "电视没弹安装确认，请检查电视设置与日志"
            }
        }
        appendLog("安装结果: \(out.isEmpty ? "(无输出)" : out)")
        guard Self.installSucceeded(out) else {
            throw ADBError.syncFailed("安装未成功，电视最后回复: \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))。TCL/雷鸟可先在电视界面检查：主页→设置→设备偏好设置→安全性和限制→未知来源；该路径按 TCL Android TV 通用说明，x32a0 菜单可能随地区/固件变化。找不到该项或授权后仍失败，请按本机固件向 TCL 确认，并附本次日志。")
        }
        if let pkg = expectedPackage ?? setHomePackage {
            let path = try await client.shell("pm path \(pkg)")
            guard DesktopParser.lines(path).contains(where: { $0.hasPrefix("package:") }) else {
                throw ADBError.syncFailed("安装返回成功但未能确认目标包，请在电视上核对")
            }
            appendLog("目标包存在：\(pkg)")
        }
        if let pkg = setHomePackage {
            await setupDesktop(package: pkg)
        }
        try? await refreshPackages()
    }
    /// 安装成功后的桌面核对：只读查询，不自动改默认桌面、不授权、不硬启动。
    /// 默认桌面必须由用户在电视系统 UI 中本人确认，原厂桌面保留可恢复。
    func setupDesktop(package pkg: String) async {
        await inspectDesktops()
        guard let report = desktopReport else { return }
        if report.candidates.contains(where: { $0.package == pkg }) {
            desktopNextStep = "已查询到 HOME 入口。先预览该桌面，再在电视设置手动选择默认桌面并测试主页键。保留原厂桌面。"
        } else if report.querySupported {
            desktopNextStep = "未查询到该包的可用 HOME 入口。可能是未启用、守护版或固件限制；不要禁用原厂桌面，先检查电视。"
        } else {
            desktopNextStep = "当前固件未返回可验证的 HOME 清单，无法判断是否可设为默认桌面。请在电视上核对。"
        }
        appendLog(desktopNextStep)
    }

    // 云端清单（原包同源接口，标注来源）
    func loadCatalog(channel: String, title: String) {
        guard !isBusy, ["desktop", "apps", "gamehall"].contains(channel) else { return }
        catalogTitle = title; catalog = []; installError = ""; isBusy = true
        let urlStr = "\(Self.cloudBase)\(channel)/apps.json?sharecode=\(Self.shareCode)"
        appendLog("拉取\(title)清单（来源: 原工具云端）…")
        Task {
            do {
                guard let url = URL(string: urlStr) else { throw URLError(.badURL) }
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw NSError(domain: "TVTools", code: http.statusCode,
                                  userInfo: [NSLocalizedDescriptionKey: "清单服务器返回 HTTP \(http.statusCode)"])
                }
                let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let apps = obj?["apps"] as? [[String: Any]], !apps.isEmpty else {
                    throw NSError(domain: "TVTools", code: -4,
                                  userInfo: [NSLocalizedDescriptionKey: "清单为空或格式不对"])
                }
                let parsed = apps.filter {
                    AndroidIdentifier.validPackage($0["pkg"] as? String ?? "") && !(($0["apk"] as? String) ?? "").isEmpty
                }.map { a in
                    CatalogApp(catalogID: a["id"] as? String ?? "",
                               tag: a["tag"] as? String ?? "",
                               name: a["name"] as? String ?? "?",
                               package: a["pkg"] as? String ?? "",
                               version: a["ver"] as? String ?? "",
                               url: "\(Self.cloudBase)\(channel)/\(a["apk"] as? String ?? "")?sharecode=\(Self.shareCode)",
                               desc: a["desc"] as? String ?? "")
                }
                // 标准版（有 HOME）排前默认推荐，守护版（无 HOME）排后；同组保持清单原序
                catalog = parsed.enumerated().sorted { l, r in
                    let lr = l.element.isGuard ? 1 : 0, rr = r.element.isGuard ? 1 : 0
                    return lr != rr ? lr < rr : l.offset < r.offset
                }.map(\.element)
                let guardCount = catalog.filter(\.isGuard).count
                appendLog("\(title)共 \(catalog.count) 条\(guardCount > 0 ? "（守护版 \(guardCount) 条已排后，优先装标准版）" : "")")
            } catch {
                installError = "清单拉取失败：\(error.localizedDescription)"
                appendLog("清单拉取失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }
    func installCatalogApp(_ app: CatalogApp, setHome: Bool, expectedSHA256: String? = nil, expectedBytes: Int? = nil) {
        guard isConnected, AndroidIdentifier.validPackage(app.package) else { installError = "请连接电视并检查包名"; return }
        guard !isBusy else { installError = "已有任务在进行，等它完成或先取消。"; return }
        isBusy = true
        installError = ""
        desktopNextStep = ""
        installPhase = "正在下载 \(app.name)…"
        appendLog("下载 \(app.name) …")
        installTask = Task {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("tvtools-\(UUID().uuidString).apk")
            do {
                guard let url = URL(string: app.url), url.scheme == "https",
                      ["tvdesktop-tools.app.workbuddy.host", "github.com"].contains(url.host ?? "") else { throw URLError(.badURL) }
                if expectedSHA256 != nil {
                    let all = (try? await client.shell("pm list packages")).flatMap(DesktopParser.packages)
                    guard let all else { throw ADBError.syncFailed("无法确定是否已安装该桌面；先刷新应用清单") }
                    if all.contains(app.package) {
                        await inspectDesktops()
                        guard let report = desktopReport, report.querySupported,
                              report.candidates.contains(where: { $0.package != app.package && report.isEnabled($0) == true }) else {
                            throw ADBError.syncFailed("升级前未确认独立的可用回退桌面，已阻止升级；请先恢复原厂桌面")
                        }
                    }
                }
                let dl = APKDownloader(); downloader = dl; isDownloading = true
                dl.onProgress = { [weak self, weak dl] written, expected in
                    Task { @MainActor in
                        guard let self, let dl, self.isDownloading, self.downloader === dl else { return }
                        let now = Date()
                        if expected <= 0 || written < expected,
                           now.timeIntervalSince(self.lastProgressUI) < 0.12 { return }
                        self.lastProgressUI = now
                        self.progressSentBytes = written
                        self.progressTotalBytes = expected > 0 ? expected : 0
                        self.progress = expected > 0 ? Double(written) / Double(expected) : 0
                        self.installPhase = expected > 0
                            ? "正在下载 \(app.name)（已收 \(written / 1024)KB / 共 \(expected / 1024)KB）…"
                            : "正在下载 \(app.name)（已收 \(written / 1024)KB）…"
                    }
                }
                let (downloadedURL, response) = try await dl.download(from: url)
                defer { try? FileManager.default.removeItem(at: downloadedURL) }
                try Task.checkCancellation()
                isDownloading = false; downloader = nil
                if expectedSHA256 != nil, response.url?.scheme != "https" { throw ADBError.syncFailed("官方 APK 下载未使用 HTTPS") }
                if let http = response as? HTTPURLResponse {
                    appendLog("下载响应 HTTP \(http.statusCode)，类型 \(http.mimeType ?? "未知")，预期长度 \(http.expectedContentLength)")
                    guard (200..<300).contains(http.statusCode) else {
                        throw NSError(domain: "TVTools", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)，不是 APK 文件"])
                    }
                }
                // 读文件与哈希在后台做，不堵主线程
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: downloadedURL)
                }.value
                if response.expectedContentLength > 0, Int64(data.count) != response.expectedContentLength {
                    throw NSError(domain: "TVTools", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: "下载不完整：收到 \(data.count) 字节，预期 \(response.expectedContentLength) 字节"])
                }
                guard data.count > 10_000, data.prefix(2) == Data([0x50, 0x4B]) else {
                    throw NSError(domain: "TVTools", code: -3,
                                  userInfo: [NSLocalizedDescriptionKey: "下载到的不是有效 APK（\(data.count) 字节，文件头不对），未向电视传输"])
                }
                let sha = await Task.detached(priority: .userInitiated) {
                    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                }.value
                if let expectedBytes, data.count != expectedBytes { throw ADBError.syncFailed("官方 APK 长度不匹配，已阻止传输") }
                if let expectedSHA256, sha != expectedSHA256 { throw ADBError.syncFailed("官方 APK SHA-256 不匹配，已阻止传输") }
                try Task.checkCancellation()
                try data.write(to: tempURL, options: .atomic)
                appendLog("下载完成：\(data.count) 字节，SHA-256 \(sha.prefix(16))…\(expectedSHA256 == nil ? "（无发布方校验值）" : "（与官方发布值一致）")，开始传输到电视")
                installPhase = "下载完成，准备传输…"
                progress = 0; progressSentBytes = 0; progressTotalBytes = 0
                try await pushAndInstall(tempURL: tempURL, setHomePackage: setHome ? app.package : nil,
                                         expectedPackage: app.package)
                if setHome && app.isGuard {
                    desktopNextStep = "此云端条目标记为守护版；若没有 HOME 入口，仅在你信任该应用时通过电视无障碍设置手动启用守护。保留原厂桌面。"
                }
                try? FileManager.default.removeItem(at: tempURL)
            } catch let error where error is CancellationError || Task.isCancelled {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "已取消。临时文件已清理，未向电视传输。"
                appendLog("下载已取消，临时文件已清理")
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "失败：\(error.localizedDescription)。\(failureAdvice(error))"
                appendLog("云端安装失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
            isDownloading = false; downloader = nil; installTask = nil
            isBusy = false; clearTransferProgress()
            if installError.isEmpty { installPhase = "" }
        }
    }
    func cancelInstall() {
        guard isDownloading else { installError = "已进入传输/安装阶段，不能中途取消；等电视返回结果。"; return }
        downloader?.cancel()
        installTask?.cancel()
        installPhase = "正在取消下载…"
        appendLog("正在取消下载，等待任务清理临时文件")
    }
}
