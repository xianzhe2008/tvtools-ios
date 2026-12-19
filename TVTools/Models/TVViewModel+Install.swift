import SwiftUI
import UIKit
import CryptoKit

struct DeliveryError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension TVViewModel {
    func resetDelivery() {
        installError = ""; receipt = ""; savedPath = ""; savedPackage = nil
        desktopNextStep = ""
        if let file = shareAPK { try? FileManager.default.removeItem(at: file) }
        shareAPK = nil
    }
    func installAPK(url: URL, setHomePackage: String? = nil) {
        guard !isBusy, isConnected, url.pathExtension.lowercased() == "apk" else { appendLog("请先连接电视并选择 APK 文件"); return }
        isBusy = true
        resetDelivery()
        installPhase = "正在读取本地 APK…"
        let fileName = "tvtools-\(UUID().uuidString).apk"
        appendLog("推送 \(fileName) …")
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try await Task.detached { try FileManager.default.copyItem(at: url, to: tempURL) }.value
                let handle = try FileHandle(forReadingFrom: tempURL)
                let header = try handle.read(upToCount: 4)
                try handle.close()
                guard header == Data([0x50, 0x4B, 0x03, 0x04]) else { throw DeliveryError("请选择有效的 APK 文件") }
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
            installPhase = "已传输，等待电视核对…"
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
    func probeWritableDir(manual: Bool) async -> String? {
        let folders = ["/sdcard/Download", "/storage/emulated/0/Download", "/mnt/sdcard/Download"]
        let candidates = manual ? folders : folders + ["/data/local/tmp", "/sdcard"]
        if let writableDir, candidates.contains(writableDir) { return writableDir }
        let script = candidates.map {
            "if [ -d \($0) ] && [ -w \($0) ]; then echo OK:\($0); exit 0; fi"
        }.joined(separator: "; ")
        let out = try? await client.shell(script)
        for line in DesktopParser.lines(out ?? "") where line.hasPrefix("OK:") {
            let dir = String(line.dropFirst(3))
            if candidates.contains(dir) { writableDir = dir; return dir }
        }
        return nil
    }

    func detectInstallPolicy() async {
        guard brandKind.contains("TCL"), !manualDelivery else { return }
        installPhase = "正在检测电视安装策略…"
        let reply = (try? await client.shell("getprop persist.tcl.debug.installapk; content query --uri content://com.tcl.providers.config/InstallConfig --projection config_content")) ?? ""
        if DesktopParser.lines(reply).first == "0" || DeliveryPolicy.denied(reply) {
            deniedInSession = true
        }
    }

    /// 电视上文件大小（字节），查不到返回 -1。
    func remoteFileSize(_ path: String) async -> Int64 {
        let out = (try? await client.shell("stat -c %s \(shellQuote(path)) 2>/dev/null || wc -c < \(shellQuote(path))")) ?? ""
        return Int64(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }
    func topActivity() async -> String {
        let out = (try? await client.shell("dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|mResumedActivity' | head -2")) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func pushAndInstall(tempURL: URL, setHomePackage: String?, expectedPackage: String? = nil, saveOnly: Bool = false) async throws {
        let pkg = expectedPackage ?? setHomePackage
        if let pkg, !AndroidIdentifier.validPackage(pkg) { throw DeliveryError("无效包名") }
        let total = Int64(try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard total > 4, total <= 512 * 1_048_576 else { throw DeliveryError("文件大小异常或超过 512 MB") }
        if !saveOnly { await detectInstallPolicy() }
        let manual = saveOnly || manualDelivery
        let dir = await probeWritableDir(manual: manual)
        let out: String
        beginTransfer(totalBytes: total, label: "正在传输到电视…")
        let generation = progressGeneration
        let report: (Int64, Int64) -> Void = { [weak self] sent, total in
            Task { @MainActor in self?.updateProgress(sentBytes: sent, totalBytes: total, generation: generation) }
        }
        if let dir {
            let path = "\(dir)/\(pkg ?? "TVTools")-\(UUID().uuidString.prefix(6)).apk"
            try await client.pushFile(localURL: tempURL, remotePath: path, progress: report)
            guard await remoteFileSize(path) == total else { throw DeliveryError("电视文件大小未核实，已停止安装。请检查可用空间。") }
            savedPath = path
            savedPackage = pkg
            appendLog("已传输并核对长度 \(total) 字节，位置 \(path)")
            receipt = "文件已送达，尚未确认安装"
            if manual {
                receipt = "已传到电视 · 等待手动安装"
                return
            }
            installPhase = "电视正在安装…"
            out = try await client.shellOnce("pm install -r -t \(shellQuote(path))")
        } else {
            guard !manual else { throw DeliveryError("无法写入电视 Download 文件夹。可将 APK 存到 iPhone，再用电视支持的方式安装。") }
            out = try await client.streamInstall(localURL: tempURL, progress: report)
        }
        appendLog("安装回复 \(out.prefix(250))")
        if DeliveryPolicy.denied(out) {
            deniedInSession = true
            if savedPath.isEmpty { throw DeliveryError("电视拒绝静默安装，未保存文件。可改用仅传文件。") }
            receipt = "已传到电视 · 系统拒绝静默安装"
            return
        }
        guard DeliveryPolicy.succeeded(out) else {
            throw DeliveryError("电视未确认安装。\(out.isEmpty ? "没有返回结果，请在电视核对。" : String(out.prefix(140)))")
        }
        if let pkg {
            let result = try await client.shell("pm path \(pkg)")
            guard DesktopParser.lines(result).contains(where: { $0.hasPrefix("package:/") }) else {
                throw DeliveryError("系统报告成功，但未查到目标包，请检查电视。")
            }
        }
        if !savedPath.isEmpty { _ = try? await client.shellOnce("rm -f \(shellQuote(savedPath))") }
        savedPath = ""; savedPackage = nil
        receipt = "电视已报告安装成功"
        if let pkg = setHomePackage { await setupDesktop(package: pkg) }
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
        guard !catalogLoading, ["desktop", "apps", "gamehall"].contains(channel) else { return }
        catalogLoading = true; catalogNotice = "正在更新…"
        let urlStr = "\(Self.cloudBase)\(channel)/apps.json?sharecode=\(Self.shareCode)"
        appendLog("拉取\(title)清单（来源: 原工具云端）…")
        Task {
            do {
                guard let url = URL(string: urlStr) else { throw URLError(.badURL) }
                let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12))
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
                guard !parsed.isEmpty else { throw URLError(.cannotParseResponse) }
                catalogTitle = title
                catalogNotice = ""
                catalog = parsed.enumerated().sorted { l, r in
                    let lr = l.element.isGuard ? 1 : 0, rr = r.element.isGuard ? 1 : 0
                    return lr != rr ? lr < rr : l.offset < r.offset
                }.map(\.element)
                let guardCount = catalog.filter(\.isGuard).count
                appendLog("\(title)共 \(catalog.count) 条\(guardCount > 0 ? "（守护版 \(guardCount) 条已排后，优先装标准版）" : "")")
            } catch {
                catalogNotice = "暂时无法更新，内置精选仍可用。"
                appendLog("清单拉取失败: \(error.localizedDescription)")
            }
            catalogLoading = false
        }
    }
    func fetch(_ item: StoreItem, export: Bool = false, saveOnly: Bool = false) {
        guard export || item.supports(sdkInt) else { installError = "不支持这台电视的 Android 版本"; return }
        let app = CatalogApp(name: item.name, package: item.package, version: item.version,
                             url: item.url, desc: item.info)
        installCatalogApp(app, setHome: item.desktop, expectedSHA256: item.hash, expectedBytes: item.bytes,
                          export: export, saveOnly: saveOnly)
    }

    func installCatalogApp(_ app: CatalogApp, setHome: Bool, expectedSHA256: String? = nil, expectedBytes: Int? = nil, export: Bool = false, saveOnly: Bool = false) {
        guard export || isConnected, AndroidIdentifier.validPackage(app.package) else { installError = "请连接电视并检查包名"; return }
        guard !isBusy else { installError = "已有任务在进行，等它完成或先取消。"; return }
        isBusy = true
        resetDelivery()
        installPhase = "正在下载 \(app.name)…"
        appendLog("下载 \(app.name) …")
        installTask = Task {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("tvtools-\(UUID().uuidString).apk")
            do {
                guard let url = URL(string: app.url), url.scheme == "https",
                      ["tvdesktop-tools.app.workbuddy.host", "github.com"].contains(url.host ?? "") else { throw URLError(.badURL) }
                if setHome && !manualDelivery && !saveOnly && !export {
                    let all = (try? await client.shell("pm list packages")).flatMap(DesktopParser.packages)
                    guard let all else { throw DeliveryError("无法确定是否已安装该桌面；先刷新应用清单") }
                    if all.contains(app.package) {
                        await inspectDesktops()
                        guard let report = desktopReport, report.querySupported,
                              report.candidates.contains(where: { $0.package != app.package && report.isEnabled($0) == true }) else {
                            throw DeliveryError("升级前未确认独立的可用回退桌面，已阻止升级；请先恢复原厂桌面")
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
                if response.url?.scheme != "https" { throw DeliveryError("官方 APK 下载未使用 HTTPS") }
                if let http = response as? HTTPURLResponse {
                    appendLog("下载响应 HTTP \(http.statusCode)，类型 \(http.mimeType ?? "未知")，预期长度 \(http.expectedContentLength)")
                    guard (200..<300).contains(http.statusCode) else {
                        throw NSError(domain: "TVTools", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)，不是 APK 文件"])
                    }
                }
                installPhase = "正在校验 \(app.name)…"
                let length = response.expectedContentLength
                let hash = try await Task.detached(priority: .userInitiated) {
                    let file = try FileHandle(forReadingFrom: downloadedURL)
                    defer { try? file.close() }
                    var sha = SHA256()
                    var bytes = 0
                    while let chunk = try file.read(upToCount: 512 * 1024), !chunk.isEmpty {
                        if bytes == 0 && !chunk.starts(with: [0x50,0x4b,0x03,0x04]) {
                            throw DeliveryError("下载内容不是 APK 文件")
                        }
                        bytes += chunk.count
                        sha.update(data: chunk)
                    }
                    guard bytes > 4, bytes <= 512 * 1024 * 1024,
                          length <= 0 || Int64(bytes) == length,
                          expectedBytes == nil || expectedBytes == bytes else {
                        throw DeliveryError("APK 长度异常，已停止")
                    }
                    let value = sha.finalize().map { String(format: "%02x", $0) }.joined()
                    if let expectedSHA256, expectedSHA256 != value { throw DeliveryError("SHA-256 校验失败，已停止") }
                    try FileManager.default.moveItem(at: downloadedURL, to: tempURL)
                    return value
                }.value
                try Task.checkCancellation()
                appendLog("SHA-256 \(hash) " + (expectedSHA256 == nil ? "无发布方校验值" : "与发布值一致"))
                if export {
                    let file = tempURL.deletingLastPathComponent().appendingPathComponent("\(app.package)-\(UUID().uuidString.prefix(5)).apk")
                    try FileManager.default.moveItem(at: tempURL, to: file)
                    shareAPK = file
                    receipt = "\(app.name) 已校验 · 可存储到「文件」"
                } else {
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    try await pushAndInstall(tempURL: tempURL, setHomePackage: setHome ? app.package : nil,
                                             expectedPackage: app.package, saveOnly: saveOnly)
                }
            } catch let error where error is CancellationError || Task.isCancelled {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "已取消。临时文件已清理，未向电视传输。"
                appendLog("下载已取消，临时文件已清理")
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                installError = error.localizedDescription
                appendLog("任务未完成: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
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
