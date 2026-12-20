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
        deliveryHost = nil; deliveryBanner = ""; installSubmitted = false
        hasRequestedInstaller = false; savedLength = 0; savedDigest = nil
        savedIsDesktop = false; previousInstall = nil
        if let file = shareAPK { try? FileManager.default.removeItem(at: file) }
        shareAPK = nil
    }
    func installAPK(url: URL, setHomePackage: String? = nil, mode: DeliveryPolicy.Mode) {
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
                try await pushAndInstall(tempURL: tempURL, setHomePackage: setHomePackage, mode: mode)
            } catch {
                await handleDeliveryError(error)
            }
            isBusy = false; clearTransferProgress()
        }
    }
    func handleDeliveryError(_ error: Error) async {
        syncConnection()
        appendLog("任务中断 · \(installPhase) · 已传 \(progressSentBytes)/\(progressTotalBytes) · \(error.localizedDescription)")
        guard let host = deliveryHost, !client.isConnected, !Task.isCancelled else {
            installError = error.localizedDescription
            return
        }
        receipt = installSubmitted ? "安装回执中断，尚未确认结果" : "传输中断，未发出安装请求"
        installError = "连接中断，请让电视保持唤醒，检查网络调试和授权。"
        guard installSubmitted, let pkg = savedPackage else { return }
        // Outcome unknown. Reconnect to the original endpoint solely to read state.
        installPhase = "连接中断，正在重连核对 · 不重复安装"
        do {
            try await Task.sleep(nanoseconds: 900_000_000)
            try await client.connect(host: host)
            syncConnection()
            guard client.connectedHost == host, client.deviceBanner == deliveryBanner else {
                resetDelivery()
                client.disconnect()
                syncConnection()
                installError = "电视标识变化，已停止核对，请重新连接。"
                return
            }
            for delay in [0, 2, 4] {
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                guard client.isConnected else { throw ADBError.notConnected }
                if await verifyChange(pkg) { return }
            }
            guard client.isConnected else { throw ADBError.notConnected }
            installError = ""
            receipt = "已重连，未检测到新装或更新"
            appendLog("已重连，复核 \(pkg) 无明确变化，未重复安装")
        } catch {
            syncConnection()
            appendLog("自动复核中断 \(error.localizedDescription)")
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
        let candidates = manual ? folders : ["/data/local/tmp"] + folders
        if manual, let writableDir, candidates.contains(writableDir) { return writableDir }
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
        guard brandKind.contains("TCL"), !deniedInSession else { return }
        installPhase = "正在检测电视安装策略…"
        let reply = (try? await client.shell("getprop persist.tcl.debug.installapk; content query --uri content://com.tcl.providers.config/InstallConfig --projection config_content")) ?? ""
        if DesktopParser.lines(reply).first == "0" || DeliveryPolicy.denied(reply) {
            deniedInSession = true
            appendLog("电视报告已禁用静默安装。使用系统确认界面，不发静默安装命令。")
        }
    }

    private func checkTransfer(_ path: String, length: Int64, canRelocate: Bool = false) async throws -> Bool {
        installPhase = "传输已结束，正在核对电视上的 APK…"
        receipt = "正在核对电视文件"
        let result = await client.checkAPK(path, expected: length, digest: savedDigest)
        try Task.checkCancellation()
        guard let host = deliveryHost, client.connectedHost == host, client.deviceBanner == deliveryBanner else {
            throw DeliveryError("电视连接发生变化，已停止安装。")
        }
        switch result {
        case .verified:
            appendLog("已核对 \(length) 字节，位置 \(path)")
            receipt = "文件已核对，等待安装"
            return true
        case .differentLength(let size):
            receipt = "电视文件大小不一致"
            throw DeliveryError("电视 \(size) 字节，手机 \(length) 字节。已停止，请检查电视剩余空间。")
        case .differentContent:
            receipt = "电视文件内容不一致"
            throw DeliveryError("回读的 APK 与手机上的 SHA-256 不符，已停止安装。")
        case .unavailable:
            if canRelocate { return false }
            receipt = "无法核对电视文件"
            throw DeliveryError("电视未提供可验证的文件信息，已停止。请查看诊断日志中的 STAT 和回读结果。")
        }
    }

    func topActivity() async -> String {
        let out = (try? await client.shell("dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|mResumedActivity' | head -2")) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // nil = query failed, empty = confirmed absent, nonempty = installed state
    func installedFingerprint(_ pkg: String) async -> String? {
        guard AndroidIdentifier.validPackage(pkg) else { return nil }
        do {
            let rows = try await client.shell("pm list packages \(pkg)")
            if DesktopParser.lines(rows).isEmpty { return "" }
            guard let list = DesktopParser.packages(rows) else { return nil }
            guard list.contains(pkg) else { return "" }
            let response = try await client.shell("pm path \(pkg); dumpsys package \(pkg) | grep -E 'versionName=|lastUpdateTime='")
            guard let path = DeliveryPolicy.packagePath(response) else { return nil }
            let version = DesktopParser.lines(response).filter { $0.hasPrefix("versionName=") || $0.hasPrefix("lastUpdateTime=") }
            return ([path] + version).joined(separator: " ")
        } catch { return nil }
    }

    func requestSavedInstall() {
        guard isConnected, !isBusy, !hasRequestedInstaller, savedPath.contains("/Download/") else { return }
        isBusy = true
        installError = ""
        Task {
            defer { clearTransferProgress(); isBusy = false }
            do {
                if let pkg = savedPackage {
                    previousInstall = await installedFingerprint(pkg)
                    if savedIsDesktop && previousInstall != "" {
                        try await requireFallback(for: pkg)
                    }
                }
                try await presentInstaller()
            } catch { await handleDeliveryError(error) }
        }
    }

    func openDownloads() {
        guard isConnected, !isBusy, savedPath.contains("/Download/") else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let result = try await client.shellOnce("am start -a android.intent.action.VIEW_DOWNLOADS")
                appendLog("电视下载管理器 \(result.prefix(180))")
                receipt = DeliveryPolicy.installerError(result) ? "未找到下载管理器，请用电视文件管理器打开 Download" : "请在电视上找到下方文件，手动确认安装"
            } catch { await handleDeliveryError(error) }
        }
    }

    func requireFallback(for package: String) async throws {
        await inspectDesktops()
        guard let report = desktopReport, report.querySupported,
              report.candidates.contains(where: { $0.package != package && report.isEnabled($0) == true }) else {
            throw DeliveryError("升级前未确认独立的可用回退桌面，已阻止升级。请先恢复原厂桌面。")
        }
    }

    // Use a system-indexed URI when possible. The lookup is restricted to our
    // randomly named APK and verified size. Never use an arbitrary provider URI.
    private func installerArguments() async -> String {
        let file = "file://" + savedPath
        let type = " -t application/vnd.android.package-archive"
        let fallback = "-d " + shellQuote(file) + type
        guard sdkInt >= 24 else { return fallback }
        let name = URL(fileURLWithPath: savedPath).lastPathComponent
        guard name.range(of: #"^[a-zA-Z0-9._-]+\.apk$"#, options: .regularExpression) != nil else { return fallback }
        _ = try? await client.shellOnce("am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(shellQuote(file))", timeout: 6)
        let base = "content://media/external/file"
        let filter = shellQuote("_display_name='\(name)' AND _size=\(savedLength)")
        for _ in 0..<2 {
            guard client.isConnected else { break }
            try? await Task.sleep(nanoseconds: 350_000_000)
            let raw = try? await client.shellOnce("content query --uri \(base) --projection _id --where \(filter)", timeout: 5)
            if let id = DeliveryPolicy.mediaFileID(raw ?? "") {
                let uri = shellQuote("\(base)/\(id)")
                if let raw = try? await client.shellOnce("cmd package resolve-activity --brief -a android.intent.action.VIEW -d \(uri)\(type)", timeout: 5),
                   let handler = DesktopParser.resolved(raw), handler.package.lowercased().contains("installer") {
                    appendLog("系统安装器支持内容 URI，使用只读临时授权")
                    return "-d \(uri)\(type) --grant-read-uri-permission"
                }
            }
        }
        appendLog("未解析到内容 URI 安装入口，使用系统文件打开请求")
        return fallback
    }

    private func presentInstaller(justChecked: Bool = false) async throws {
        guard !hasRequestedInstaller, savedLength > 0, savedPath.contains("/Download/") else {
            throw DeliveryError("未能复核电视上的 APK，未发出安装请求。")
        }
        if !justChecked { _ = try await checkTransfer(savedPath, length: savedLength) }
        installPhase = "已传完，正在匹配电视系统安装器…"
        let args = await installerArguments()
        var action = "android.intent.action.VIEW"
        if sdkInt >= 24 && !args.contains("content://") {
            let query = "cmd package resolve-activity --brief -a android.intent.action.INSTALL_PACKAGE \(args)"
            if let raw = try? await client.shell(query), let installer = DesktopParser.resolved(raw),
               installer.package.lowercased().contains("installer") {
                action = "android.intent.action.INSTALL_PACKAGE"
            }
        }
        guard let host = deliveryHost, client.connectedHost == host, client.deviceBanner == deliveryBanner else {
            throw DeliveryError("电视连接发生变化，未请求安装。")
        }
        hasRequestedInstaller = true
        installSubmitted = true
        installPhase = "请在电视上确认安装…"
        appendLog("请求电视安装界面一次 \(action) \(savedPath)")
        let result = try await client.shellOnce("am start -W -a \(action) \(args)", timeout: 20)
        appendLog("系统安装界面回复 \(result.prefix(300))")
        if DeliveryPolicy.installerError(result) {
            receipt = "电视未接受安装界面请求"
            installError = String(result.prefix(200))
            return
        }
        try? await Task.sleep(nanoseconds: 900_000_000)
        let top = DesktopParser.foreground(await topActivity())
        appendLog("请求后前台 \(top?.id ?? "未知")")
        let shown = top?.package.lowercased().contains("installer") == true
        receipt = shown ? "安装界面已打开，请在电视上确认" : "未确认弹窗，请检查电视屏幕"
        if !shown {
            installError = "如果电视没有提示，请点「打开电视下载管理器」，或从电视文件管理器的 Download 目录手动打开下方 APK。"
        }
        if let pkg = savedPackage {
            for delay in [0, 2, 3, 4] {
                if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                guard client.isConnected else { throw ADBError.notConnected }
                installPhase = "等待电视安装结果 · 可用遥控器确认"
                if await verifyChange(pkg) { return }
            }
            guard client.isConnected else { throw ADBError.notConnected }
            appendLog("未检测到目标包变化，未重复启动安装器。可手动检查结果。")
        }
    }

    func verifyChange(_ pkg: String) async -> Bool {
        let now = await installedFingerprint(pkg)
        guard DeliveryPolicy.changed(before: previousInstall, after: now) else { return false }
        previousInstall = now
        receipt = "已检测到 \(pkg) 新装或更新"
        appendLog(receipt + " " + (now ?? ""))
        savedPath = ""; savedPackage = nil; installError = ""
        deliveryHost = nil; installSubmitted = false
        if savedIsDesktop { await setupDesktop(package: pkg) }
        try? await refreshPackages()
        return true
    }

    func pushAndInstall(tempURL: URL, setHomePackage: String?, expectedPackage: String? = nil, digest: String? = nil, mode: DeliveryPolicy.Mode = .direct) async throws {
        let pkg = expectedPackage ?? setHomePackage
        if let pkg, !AndroidIdentifier.validPackage(pkg) { throw DeliveryError("无效包名") }
        let total = Int64(try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard total > 4, total <= 512 * 1_048_576 else { throw DeliveryError("文件大小异常或超过 512 MB") }
        if !client.isConnected, let host = deliveryHost {
            installPhase = "下载完成，正在恢复电视连接…"
            try await client.connect(host: host)
            syncConnection()
        }
        guard let host = client.connectedHost,
              deliveryHost == nil || (deliveryHost == host && deliveryBanner == client.deviceBanner)
        else { throw DeliveryError("下载时电视连接已变化，请确认设备后重试。") }
        deliveryHost = host
        deliveryBanner = client.deviceBanner
        if mode == .direct || mode == .fileInstall || mode == .deploy { await detectInstallPolicy() }
        let fileFirst = feed?.fileFirstBrands.contains(brandKind) == true || DeliveryPolicy.preferFile(brand: brandKind, banner: deliveryBanner, sdk: sdkInt)
        var route = DeliveryPolicy.route(mode, denied: deniedInSession, banner: deliveryBanner,
                                         sdk: sdkInt, preferSession: brandKind.contains("TCL"), preferFile: fileFirst)
        savedPackage = pkg
        savedDigest = digest
        savedIsDesktop = setHomePackage != nil
        if let pkg { previousInstall = await installedFingerprint(pkg) }
        appendLog("安装任务 \(pkg ?? "本地 APK") · SDK \(sdkInt) · \(route)")
        var out: String
        beginTransfer(totalBytes: total, label: (route == .stream || route == .session) ? "正在传输并请求安装…" : "正在传输到电视…")
        let generation = progressGeneration
        let report: (Int64, Int64) -> Void = { [weak self] sent, total in
            Task { @MainActor in self?.updateProgress(sentBytes: sent, totalBytes: total, generation: generation) }
        }
        @MainActor func submitSession() async throws -> String {
            guard client.connectedHost == host, client.deviceBanner == deliveryBanner else {
                throw DeliveryError("电视连接变化，未创建安装会话。")
            }
            installSubmitted = false
            receipt = "正在写入电视安装会话"
            installPhase = "正在直接传给电视安装器…"
            appendLog("使用系统安装会话，直接写入 \(total) 字节，不依赖临时 APK 路径")
            do {
                return try await client.sessionInstall(localURL: tempURL, progress: report) {
                    guard self.client.connectedHost == host, self.client.deviceBanner == self.deliveryBanner else {
                        throw DeliveryError("电视连接变化，未提交安装会话。")
                    }
                    self.installSubmitted = true
                    self.receipt = "安装结果待确认"
                    self.installPhase = "写入完成，正在等待电视安装结果…"
                }
            } catch {
                if !installSubmitted { receipt = "会话写入中断，尚未提交安装" }
                throw error
            }
        }
        receipt = "正在准备安装"
        if route == .session {
            out = try await submitSession()
        } else if route == .stream {
            installSubmitted = true
            receipt = "安装结果待确认"
            out = try await client.streamInstall(localURL: tempURL, progress: report)
        } else {
            if digest == nil && total <= 32 * 1_048_576 {
                savedDigest = try await Task.detached {
                    let bytes = try Data(contentsOf: tempURL, options: .mappedIfSafe)
                    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                }.value
            }
            receipt = "尚未完成文件传输"
            guard let dir = await probeWritableDir(manual: route != .legacy) else {
                throw DeliveryError("电视没有可用的安装目录，未发出安装请求。")
            }
            var path = "\(dir)/\(pkg ?? "TVTools")-\(UUID().uuidString.prefix(6)).apk"
            appendLog("开始文件传输 \(dir)，总计 \(total) 字节")
            try await client.pushFile(localURL: tempURL, remotePath: path, progress: report)
            let canRelocate = mode == .deploy && route == .legacy && dir == "/data/local/tmp"
            let checked = try await checkTransfer(path, length: total, canRelocate: canRelocate)
            if !checked {
                receipt = "临时目录无法核对"
                guard let folder = await probeWritableDir(manual: true), client.connectedHost == host,
                      client.deviceBanner == deliveryBanner else {
                    throw DeliveryError("无法核对临时文件，也无法使用下载目录。未发出安装请求。")
                }
                appendLog("临时目录无法核对，改传 Download 一次，走电视确认安装")
                let original = path
                path = "\(folder)/\(pkg ?? "TVTools")-\(UUID().uuidString.prefix(8)).apk"
                installPhase = "正在传输到电视下载目录…"
                try await client.pushFile(localURL: tempURL, remotePath: path, progress: report)
                _ = try await checkTransfer(path, length: total)
                _ = try? await client.shellOnce("rm -f \(shellQuote(original))")
                route = .confirm
            }
            savedPath = path
            savedLength = total
            switch route {
            case .save:
                receipt = "仅传文件完成 · 未发起安装"
                appendLog(receipt)
                return
            case .confirm:
                try await presentInstaller(justChecked: true)
                return
            case .legacy:
                installPhase = "文件已核对，等待电视安装 · 请看电视确认"
                installSubmitted = true
                appendLog("文件已核对，向系统包管理器提交一次，最多等 120 秒")
                out = try await client.shellOnce("pm install -r \(shellQuote(path))", timeout: 120)
            case .stream, .session: throw DeliveryError("安装路径无效")
            }
        }
        appendLog("安装回复 \(out.prefix(250))")
        let openFailed = route == .legacy && DeliveryPolicy.cannotOpen(out, path: savedPath)
        if openFailed {
            installSubmitted = false
            receipt = "电视安装器无法读取临时 APK"
            guard mode == .deploy, client.connectedHost == host, client.deviceBanner == deliveryBanner else {
                savedPath = ""
                installError = "请重连后选择「更多安装方式 → 在电视上确认安装」。无需更改电视安装开关。"
                return
            }
            if sdkInt >= 21 {
                appendLog("系统明确无法打开本次 APK，改用安装会话，不重复提交文件路径")
                route = .session
                out = try await submitSession()
                appendLog("会话回复 \(out.prefix(250))")
            }
        }
        let refused = DeliveryPolicy.denied(out)
        let unsupported = route == .session && !installSubmitted && DeliveryPolicy.sessionUnsupported(out)
        if refused || unsupported || (openFailed && route == .legacy) {
            if refused { deniedInSession = true }
            installSubmitted = false
            if mode == .deploy, client.connectedHost == host, client.deviceBanner == deliveryBanner {
                let why = refused ? "电视禁用直接安装" : (unsupported ? "电视不支持安装会话" : "电视无法打开临时文件")
                receipt = why
                appendLog(why + "，仅切换到电视确认界面")
                if !savedPath.contains("/Download/") {
                    let original = savedPath
                    savedPath = ""
                    guard let dir = await probeWritableDir(manual: true) else {
                        throw DeliveryError(why + "，且未找到可用的 Download 目录。")
                    }
                    let visible = "\(dir)/\(pkg ?? "TVTools")-\(UUID().uuidString.prefix(8)).apk"
                    installPhase = "系统要求电视确认，正在准备可见文件…"
                    try await client.pushFile(localURL: tempURL, remotePath: visible, progress: report)
                    _ = try await checkTransfer(visible, length: total)
                    savedPath = visible
                    savedLength = total
                    if original.hasPrefix("/data/local/tmp/") {
                        _ = try? await client.shellOnce("rm -f \(shellQuote(original))")
                    }
                }
                try await presentInstaller(justChecked: true)
                return
            }
            receipt = refused ? "系统拒绝直接安装 · 已停止" : "电视不支持安装会话"
            installError = savedPath.hasSuffix(".apk") && savedPath.contains("/Download/")
                ? "可点下方按钮，在电视上确认安装。"
                : "请点「获取」，选择「在电视上确认安装」。"
            return
        }
        if route == .session && !installSubmitted {
            receipt = "会话未提交，安装已停止"
            installError = String(out.prefix(260))
            return
        }
        guard DeliveryPolicy.succeeded(out) else {
            if out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let pkg {
                for _ in 0..<3 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    if await verifyChange(pkg) { return }
                }
            }
            if out.lowercased().contains("disable install launcher app not signature by tcl") {
                receipt = "电视固件要求桌面具有 TCL 签名"
                installError = "电视拒绝了标准主页应用。可手动选择下方守护版试用，它不提供 HOME 入口。请保留原厂桌面。"
                installSubmitted = false
                savedPath = ""
                return
            }
            receipt = out.contains("Failure") || out.contains("INSTALL_FAILED") ? "电视安装失败" : "安装未确认 · 未自动重试"
            throw DeliveryError("电视未确认安装。\(out.isEmpty ? "没有返回结果，请在电视核对。" : String(out.prefix(140)))")
        }
        if let pkg {
            let result = try await client.shell("pm path \(pkg)")
            guard DeliveryPolicy.packagePath(result) != nil else {
                throw DeliveryError("系统报告成功，但未查到目标包，请检查电视。")
            }
        }
        if !savedPath.isEmpty { _ = try? await client.shellOnce("rm -f \(shellQuote(savedPath))") }
        savedPath = ""; savedPackage = nil
        deliveryHost = nil; installSubmitted = false
        receipt = "电视已报告安装成功"
        appendLog("已核对安装结果 \(pkg ?? "本地 APK")")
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
    func fetch(_ item: StoreItem, export: Bool = false, mode: DeliveryPolicy.Mode = .direct) {
        guard export || item.supports(sdkInt) else { installError = "不支持这台电视的 Android 版本"; return }
        let app = CatalogApp(name: item.name, package: item.package, version: item.version,
                             url: item.url, desc: item.info)
        installCatalogApp(app, setHome: item.desktop, expectedSHA256: item.hash, expectedBytes: item.bytes,
                          export: export, mode: mode)
    }

    private func downloadAPK(_ url: URL, app: CatalogApp) async throws -> (URL, Int64) {
        try Task.checkCancellation()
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
        defer { isDownloading = false; downloader = nil }
        let (file, response) = try await dl.download(from: url)
        guard let http = response as? HTTPURLResponse, response.url?.scheme == "https",
              http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.badServerResponse)
        }
        appendLog("下载响应 HTTP \(http.statusCode)，预期长度 \(response.expectedContentLength)")
        return (file, response.expectedContentLength)
    }

    private func verifiedCopy(_ downloadedURL: URL, to tempURL: URL, length: Int64,
                              expectedSHA256: String?, expectedBytes: Int?) async throws -> String {
        installPhase = "正在核对 APK 大小和 SHA-256…"
        return try await Task.detached(priority: .userInitiated) {
            let file = try FileHandle(forReadingFrom: downloadedURL)
            defer { try? file.close() }
            var sha = SHA256()
            var bytes = 0
            while let chunk = try file.read(upToCount: 512 * 1024), !chunk.isEmpty {
                if bytes == 0 && !chunk.starts(with: [0x50,0x4b,0x03,0x04]) {
                    throw DeliveryError("下载内容不是 APK 文件")
                }
                bytes += chunk.count
                try Task.checkCancellation()
                sha.update(data: chunk)
            }
            guard bytes > 4, bytes <= 512 * 1024 * 1024,
                  length <= 0 || Int64(bytes) == length,
                  expectedBytes == nil || expectedBytes == bytes else {
                throw DeliveryError("APK 长度异常，已停止")
            }
            let value = sha.finalize().map { String(format: "%02x", $0) }.joined()
            if let expectedSHA256, expectedSHA256 != value { throw DeliveryError("SHA-256 校验失败，已停止") }
            try FileManager.default.copyItem(at: downloadedURL, to: tempURL)
            return value
        }.value
    }

    private func prepareAPK(_ app: CatalogApp, url: URL, tempURL: URL, hash: String?, bytes: Int?) async throws -> String {
        let cache = APKStorage.cache(hash)
        if let bundled = APKStorage.bundled(app.package, hash: hash, bytes: bytes) {
            appendLog("使用内置离线包 \(bundled.lastPathComponent)，无需访问下载站")
            return try await verifiedCopy(bundled, to: tempURL, length: -1, expectedSHA256: hash, expectedBytes: bytes)
        }
        if let cache, FileManager.default.fileExists(atPath: cache.path) {
            do {
                appendLog("复核本机已下载的 \(app.name)")
                return try await verifiedCopy(cache, to: tempURL, length: -1, expectedSHA256: hash, expectedBytes: bytes)
            } catch let error as DeliveryError {
                appendLog("缓存无效 \(error.localizedDescription)，重新下载")
                try? FileManager.default.removeItem(at: cache)
            }
        }
        var result: (URL, Int64)
        do {
            result = try await downloadAPK(url, app: app)
        } catch {
            try Task.checkCancellation()
            guard let bytes, hash != nil, APKSource.metadata(for: url) != nil else { throw error }
            appendLog("原下载地址不可用 \(error.localizedDescription)，改查 GitHub 发布接口")
            installPhase = "正在从发布接口查找同一版本…"
            do {
                let alternate = try await APKStorage.alternative(url, expected: bytes)
                result = try await downloadAPK(alternate, app: app)
            } catch {
                try Task.checkCancellation()
                appendLog("备用下载失败 \(error.localizedDescription)")
                throw DeliveryError("两个下载入口都不可用。可在「桌面」从「文件」选择可信的本地 APK。")
            }
        }
        let (file, length) = result
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        let verified = try await verifiedCopy(file, to: tempURL, length: length, expectedSHA256: hash, expectedBytes: bytes)
        if let cache, let bytes, bytes <= 128 * 1_048_576 {
            await Task.detached(priority: .utility) { try? APKStorage.remember(file, at: cache) }.value
        }
        return verified
    }

    func installCatalogApp(_ app: CatalogApp, setHome: Bool, expectedSHA256: String? = nil, expectedBytes: Int? = nil, export: Bool = false, mode: DeliveryPolicy.Mode = .direct) {
        guard export || isConnected, AndroidIdentifier.validPackage(app.package) else { installError = "请连接电视并检查包名"; return }
        guard !isBusy else { installError = "已有任务在进行，等它完成或先取消。"; return }
        isBusy = true
        resetDelivery()
        if !export {
            deliveryHost = client.connectedHost
            deliveryBanner = client.deviceBanner
        }
        installPhase = "正在下载 \(app.name)…"
        appendLog("准备 \(app.name) …")
        installTask = Task {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("tvtools-\(UUID().uuidString).apk")
            do {
                guard let url = URL(string: app.url), url.scheme == "https",
                      ["tvdesktop-tools.app.workbuddy.host", "github.com"].contains(url.host ?? "") else { throw URLError(.badURL) }
                if setHome && mode != .save && !export {
                    let all = (try? await client.shell("pm list packages")).flatMap(DesktopParser.packages)
                    guard let all else { throw DeliveryError("无法确定是否已安装该桌面；先刷新应用清单") }
                    if all.contains(app.package), app.version == "v2.33-guard" {
                        throw DeliveryError("已检测到同包名 Aerial，请先在应用页核对版本和启用状态，未覆盖安装。")
                    }
                    if all.contains(app.package) { try await requireFallback(for: app.package) }
                }
                let hash = try await prepareAPK(app, url: url, tempURL: tempURL, hash: expectedSHA256, bytes: expectedBytes)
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
                                             expectedPackage: app.package, digest: hash, mode: mode)
                }
            } catch let error where error is CancellationError || Task.isCancelled {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "已取消。临时文件已清理，未向电视传输。"
                appendLog("下载已取消，临时文件已清理")
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                await handleDeliveryError(error)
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
