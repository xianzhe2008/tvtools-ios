import SwiftUI
import UniformTypeIdentifiers
import Network
import CryptoKit

/// 文件下载（delegate 分块落盘，不占主线程，带真实进度与可取消任务）
final class APKDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var task: URLSessionDownloadTask?
    var onProgress: ((Int64, Int64) -> Void)?
    func download(from url: URL) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            task = session.downloadTask(with: url)
            task?.resume()
        }
    }
    func cancel() { task?.cancel() }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString).apk")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            continuation?.resume(returning: (dest, downloadTask.response ?? URLResponse()))
        } catch { continuation?.resume(throwing: error) }
        continuation = nil
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { continuation?.resume(throwing: error); continuation = nil }
    }
}

@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var text = ""
    private var pendingText = ""
    private var flushScheduled = false

    func append(_ line: String) {
        pendingText += line.hasSuffix("\n") ? line : line + "\n"
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.flushScheduled = false
            guard !self.pendingText.isEmpty else { return }
            self.text += self.pendingText
            self.pendingText = ""
            // UI 只渲染最近 8K 字符；完整面包屑日志仍异步写入 crash.log。
            if self.text.count > 12_000 { self.text = String(self.text.suffix(8_000)) }
        }
    }

    func replace(_ value: String) {
        pendingText = ""
        text = value
    }

    func clear() {
        pendingText = ""
        text = ""
    }
}

@MainActor
final class TVViewModel: ObservableObject {
    @Published var ipAddress = UserDefaults.standard.string(forKey: "tv_ip") ?? ""
    @Published var status = "未连接"
    @Published var isConnected = false
    @Published var isBusy = false
    @Published var command = ""
    @Published var packages: [String] = []
    @Published var disabledPackages: [String] = []
    @Published private(set) var disabledPackageSet: Set<String> = []
    @Published var searchText = ""
    @Published var deviceInfo: [(String, String)] = []
    @Published var foundTVs: [String] = []
    @Published var scanning = false
    @Published var scanMessage = ""
    @Published var scanProgress = 0
    @Published var catalog: [CatalogApp] = []
    @Published var catalogTitle = ""
    @Published var screenshot: UIImage?
    @Published var progress: Double = 0
    @Published var installPhase = ""
    @Published var progressSentBytes: Int64 = 0
    @Published var progressTotalBytes: Int64 = 0
    @Published var installError = ""
    /// 安装成功后自动核对 HOME 的下一步（上屏常驻卡，不只写日志）
    @Published var desktopNextStep = ""
    private var installTask: Task<Void, Never>?
    private var downloader: APKDownloader?
    @Published var isDownloading = false
    private var progressGeneration = 0
    private var lastProgressUI = Date.distantPast
    @Published var pushText = ""
    @Published var pushLink = ""
    @Published var brightness: Double = 160
    @Published var volume: Double = 10
    @Published var storageRows: [(String, Double, String)] = []
    @Published var exportText: String? = nil
    @Published var favorites: [String] = UserDefaults.standard.stringArray(forKey: "fav_cmds") ?? []
    let client = ADBClient()
    let logStore = LogStore()
    /// 电视安卓 SDK 版本，命令方案按版本选（老固件没有新命令）
    var sdkInt = 0
    /// 识别到的品牌大类，用于兼容提示
    @Published var brandKind = "" 
    static let cloudBase = "https://tvdesktop-tools.app.workbuddy.host/"
    static let shareCode = "AYDOJGBW5N"

    var filteredPackages: [String] {
        if searchText.isEmpty { return packages }
        return packages.filter { $0.localizedCaseInsensitiveContains(searchText) || PackageInfo.meta(for: $0).name.contains(searchText) }
    }
    func appendLog(_ text: String) {
        CrashLog.write(text)
        // 日志状态与业务 ViewModel 分离，并批量刷新，避免每条日志重算整个应用界面。
        logStore.append(text)
    }

    init() {
        // 上次运行日志（含闪退前最后一步）先显示出来，再记本次
        if !CrashLog.previousLog.isEmpty {
            logStore.replace("——上次运行日志（闪退就看最后几行）——\n"
                + String(CrashLog.previousLog.suffix(6000))
                + "\n——本次运行——\n")
        }
        // ADB 连接每一步进 App 内日志区并同步落盘，闪退/卡住都能定位
        client.setLogHandler { [weak self] line in
            Task { @MainActor in self?.appendLog(line) }
        }
        // UI 连接状态以 ADBClient 为准：被电视掐断立刻同步显示，
        // 不再出现顶部已连接、功能却报未连接的不一致
        client.setStateHandler { [weak self] connected in
            Task { @MainActor in
                guard let self else { return }
                if connected {
                    self.isConnected = true
                    self.status = "已连接 \(self.ipAddress):5555"
                } else {
                    self.isConnected = false
                    if !self.isBusy { self.status = "连接已断开，点任意功能会自动重连" }
                }
            }
        }
        CrashLog.write("TVViewModel init 完成")
        // CI 模拟器自测钩子：-tvtools-selftest [-tvtools-host 127.0.0.1]
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-tvtools-selftest") {
            var host = "127.0.0.1"
            if let i = args.firstIndex(of: "-tvtools-host"), i + 1 < args.count { host = args[i + 1] }
            // 编码回归测试：模数故意做成 startIndex 非 0 的 Data 切片，
            // 旧版 encode 在此 SIGTRAP（实机点连接闪退根因）
            do {
                var raw = Data([0xAA, 0xBB])
                var modBytes = [UInt8](repeating: 0x5A, count: 256)
                modBytes[0] = 0xC1; modBytes[255] = 0x01
                raw.append(Data(modBytes))
                let sliced = raw.subdata(in: 2..<258)
                let encoded = try ADBKey.encodeAndroidRSAPublicKey(modulus: sliced, exponent: 65537)
                let words = stride(from: 0, to: encoded.count, by: 4).map { i -> UInt32 in
                    let b = [UInt8](encoded.dropFirst(i).prefix(4))
                    return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
                }
                let n0invOK = (words[1] &* words[2]) == 0xFFFF_FFFF
                CrashLog.write("SELFTEST encode: len=\(encoded.count) lenField=\(words[0]) n0invOK=\(n0invOK) exp=\(words[130])")
                if encoded.count == 524 && words[0] == 64 && n0invOK && words[130] == 65537 {
                    CrashLog.write("SELFTEST encode PASS")
                } else {
                    CrashLog.write("SELFTEST encode FAIL")
                }
            } catch {
                CrashLog.write("SELFTEST encode 抛错: \(error.localizedDescription)")
            }
            CrashLog.write("SELFTEST: 1.5秒后自动连接 \(host)")
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.ipAddress = host
                self?.connect()
            }
        }
    }

    func connect(to hostInput: String? = nil) {
        CrashLog.write("点连接按钮 hostInput=\(hostInput ?? "(手动IP)") ip框=\(ipAddress) isBusy=\(isBusy)")
        guard !isBusy else { appendLog("正在连接中，别重复点，等日志出结果"); return }
        let host = (hostInput ?? ipAddress).trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { appendLog("先填电视 IP，或点扫描找电视"); return }
        ipAddress = host
        UserDefaults.standard.set(host, forKey: "tv_ip")
        // 切电视清旧状态：上一台的应用列表/可写目录/SDK 不能串到新电视上
        packages = []; disabledPackages = []; disabledPackageSet = []; deviceInfo = []; storageRows = []
        screenshot = nil; writableDir = nil; sdkInt = 0; brandKind = ""
        appendLog("点连接 \(host):5555，开始…")
        isBusy = true
        status = "连接中…电视弹授权框就用遥控器点允许"
        CrashLog.write("状态已更新 isBusy=true status=连接中，启动连接 Task")
        Task {
            CrashLog.write("连接 Task 已启动")
            do {
                try await client.connect(host: host)
                CrashLog.write("client.connect 返回成功，准备更新 UI 已连接状态")
                isConnected = true
                status = "已连接 \(host):5555"
                appendLog("连接成功 \(client.deviceBanner)")
                CrashLog.write("UI 已更新为已连接，0.5秒后拉取设备信息")
                try? await Task.sleep(nanoseconds: 500_000_000)
                await loadDeviceInfo()
                CrashLog.write("设备信息加载完成")
            } catch {
                isConnected = false; status = "连接失败"
                appendLog("连接失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
            isBusy = false
        }
    }
    func disconnect() {
        client.disconnect(); isConnected = false; status = "未连接"
        appendLog("已断开。用完记得在电视上关网络调试。")
    }
    func loadDeviceInfo() async {
        CrashLog.write("loadDeviceInfo 开始")
        let props = [("品牌","ro.product.brand"),("型号","ro.product.model"),("设备","ro.product.device"),
                     ("Android","ro.build.version.release"),("SDK","ro.build.version.sdk"),
                     ("固件","ro.build.display.id"),("CPU","ro.product.cpu.abi")]
        var rows: [(String,String)] = []
        // 一条 getprop 全量拉回本地解析，字段绝不对位
        // （逐条 getprop 在 TCL 老固件上输出串位，存储栏曾显示成构建指纹）
        if let all = try? await client.shell("getprop") {
            var dict: [String: String] = [:]
            for line in all.split(separator: "\n") {
                // 格式: [ro.product.brand]: [TCL]
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                let val = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                if !key.isEmpty { dict[key] = val }
            }
            for (label, key) in props {
                if let v = dict[key], !v.isEmpty { rows.append((label, v)) }
            }
            sdkInt = Int(dict["ro.build.version.sdk"] ?? "") ?? 0
            brandKind = Self.brandKind(brand: dict["ro.product.brand"] ?? "",
                                       manufacturer: dict["ro.product.manufacturer"] ?? "",
                                       model: dict["ro.product.model"] ?? "")
            appendLog("兼容识别：\(brandKind.isEmpty ? "通用安卓电视" : brandKind) · 安卓 SDK \(sdkInt)。\(Self.brandTip(brandKind))")
        }
        if let home = try? await client.shell("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME") {
            let h = home.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.contains("/") { rows.append(("当前桌面", h)) }
        }
        if let df = try? await client.shell("df -h /data") {
            // 只认带 % 和 /data 的行，串位数据直接丢弃不显示
            if let line = df.split(separator: "\n").last(where: { $0.contains("%") && $0.contains("/data") }) {
                rows.append(("存储", String(line).trimmingCharacters(in: .whitespaces)))
            }
        }
        CrashLog.write("loadDeviceInfo 拿到 \(rows.count) 行，准备更新 UI")
        deviceInfo = rows
        CrashLog.write("loadDeviceInfo UI 更新完成")
    }
    /// 品牌归类：覆盖国内主流安卓电视，装机/命令策略与提示按品牌给。
    static func brandKind(brand: String, manufacturer: String, model: String) -> String {
        let t = (brand + " " + manufacturer + " " + model).lowercased()
        if t.contains("xiaomi") || t.contains("redmi") || t.contains("mitv") { return "小米/Redmi" }
        if t.contains("tcl") || t.contains("thunderbird") || t.contains("雷鸟") { return "TCL/雷鸟" }
        if t.contains("hisense") || t.contains("vidda") || t.contains("海信") { return "海信/Vidda" }
        if t.contains("skyworth") || t.contains("coocaa") || t.contains("创维") || t.contains("酷开") { return "创维/酷开" }
        if t.contains("changhong") || t.contains("长虹") { return "长虹" }
        if t.contains("huawei") || t.contains("honor") || t.contains("华为") || t.contains("荣耀") { return "华为/荣耀" }
        if t.contains("sony") || t.contains("bravia") { return "索尼" }
        if t.contains("samsung") { return "三星" }
        if t.contains("philips") || t.contains("飞利浦") { return "飞利浦" }
        if t.contains("konka") || t.contains("康佳") { return "康佳" }
        if t.contains("sharp") || t.contains("夏普") { return "夏普" }
        return ""
    }
    static func brandTip(_ kind: String) -> String {
        switch kind {
        case "小米/Redmi": return "装应用时电视可能弹 USB 安装确认，遥控器点继续；原厂桌面千万别删。"
        case "TCL/雷鸟": return "若电视提示系统禁止安装，通常可在主页→设置→设备偏好设置→安全性和限制→未知来源中手动检查；TCL 各型号固件菜单可能不同。只使用电视界面授权，应用不会改系统开关。"
        case "海信/Vidda": return "若安装被拦，去电视设置里开未知来源/开发者选项再试。"
        case "创维/酷开": return "酷开系统装第三方桌面后，记得在设置里把默认桌面切过去并选始终。"
        case "华为/荣耀": return "鸿蒙电视 ADB 入口在开发者选项，安装确认弹窗别漏点。"
        case "索尼": return "索尼安卓电视兼容较好，开发者选项里开 USB 调试即可。"
        case "三星": return "提醒：三星 Tizen 系统不是安卓，没有 ADB，本工具连不上属正常。"
        default: return "通用安卓通道：sync/exec/base64/流式安装多路自动兜底。"
        }
    }
    /// 失败人话翻译 + 下一步建议，日志直接给用户看懂。
    func failureAdvice(_ error: Error) -> String {
        let m = error.localizedDescription
        if m.contains("Permission denied") {
            return "电视不让写那个目录。已自动换目录/流式安装还失败的话，去电视设置开未知来源安装、开发者选项，再重试。"
        }
        if m.contains("拒绝 sync") || m.contains("sync 服务") {
            return "电视拒绝了文件同步服务（部分品牌固件如此），本工具会自动改走其他通道；全失败多半是电视关了 ADB 或没点授权。"
        }
        if m.contains("超时") {
            return "等电视响应超时。检查：电视开着、同一 Wi-Fi、网络调试已开、授权弹窗点了允许、路由器没开设备隔离。"
        }
        if m.contains("INSTALL_FAILED") || m.contains("Failure [") {
            return "安装器拒绝了这个包。常见原因：电视存储满、已有更高版本、签名冲突（先卸载旧版）、未知来源安装没开。把日志这行发给开发者能定位。"
        }
        if m.contains("未连接") {
            return "连接断了。确认电视没待机、Wi-Fi 没切换，再点连接；功能按钮也会自动重连一次。"
        }
        return "把这段日志截图发给开发者，并注明电视品牌型号和安卓版本。"
    }
    // 局域网扫描 5555
    func scanLAN() {
        guard !scanning else { return }
        scanning = true; foundTVs = []; scanMessage = ""; scanProgress = 0
        appendLog("扫描局域网电视（5555 端口）…")
        Task {
            guard let local = Self.localIP() else {
                scanMessage = "没扫到电视：手机还没连上 Wi-Fi，拿不到局域网 IP。先连家里 Wi-Fi，再点扫描；或在电视设置里看 IP，手动填到上面连接。"
                appendLog("拿不到手机局域网 IP，先连 Wi-Fi"); scanning = false; return
            }
            let prefix = local.split(separator: ".").prefix(3).joined(separator: ".")
            appendLog("本机 \(local)，扫描 \(prefix).1-254")
            var found: [String] = []
            // 限并发 16：并发太高抢网络栈和主线程，雷达动画掉帧；16 路探活不卡界面
            let hosts = (1...254).map { "\(prefix).\($0)" }.filter { $0 != local }
            for batchStart in stride(from: 0, to: hosts.count, by: 16) {
                let batch = Array(hosts[batchStart..<min(batchStart + 16, hosts.count)])
                await withTaskGroup(of: String?.self) { group in
                    for host in batch {
                        group.addTask { await Self.probe(host) ? host : nil }
                    }
                    for await r in group { if let r { found.append(r) } }
                }
                scanProgress = min(batchStart + 16, hosts.count)
                if found.sorted() != foundTVs { foundTVs = found.sorted() }
            }
            foundTVs = found.sorted()
            if found.isEmpty {
                scanMessage = "没扫到开着网络调试的电视。下一步：①电视和手机连同一个 Wi-Fi（别用访客网络）；②电视上打开网络调试/ADB（分品牌开法在下面）；③路由器关掉设备隔离。还不行就在电视设置→网络里看电视 IP，手动填到上面点连接。"
                appendLog("没扫到开着 ADB 的电视：确认电视已开网络调试、同一 Wi-Fi、路由器没开设备隔离")
            } else {
                scanMessage = "扫到 \(found.count) 台开着网络调试的电视，点下面任意一台连接。"
                appendLog("扫到: \(foundTVs.joined(separator: ", "))")
            }
            scanning = false
        }
    }
    nonisolated static func localIP() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            // ifa_addr 可能为 nil，旧版直接解引用会崩
            if let ifaAddr = p.pointee.ifa_addr {
                let name = String(cString: p.pointee.ifa_name)
                if name == "en0", ifaAddr.pointee.sa_family == UInt8(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(ifaAddr, socklen_t(ifaAddr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    addr = String(cString: host)
                }
            }
            ptr = p.pointee.ifa_next
        }
        return addr
    }
    nonisolated static func probe(_ host: String) async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: 5555, using: .tcp)
            // 状态回调与超时在不同队列竞态，旧版 done 无锁可重复 resume 直接崩
            let finishLock = NSLock()
            var done = false
            let finish: (Bool) -> Void = { ok in
                finishLock.lock()
                let first = !done
                done = true
                finishLock.unlock()
                if first { conn.cancel(); cont.resume(returning: ok) }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.45) { finish(false) }
        }
    }
    func runCommand() {
        let cmd = command.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        shellLogged(cmd)
    }
    func shellLogged(_ cmd: String, label: String? = nil, busy: Bool = true) {
        if busy { isBusy = true }
        appendLog("$ \(cmd)")
        Task {
            do {
                let out = try await client.shell(cmd)
                appendLog((label.map { $0 + ": " } ?? "") + (out.isEmpty ? "(无输出)" : out))
            } catch { appendLog("失败: \(error.localizedDescription)") }
            if busy { isBusy = false }
        }
    }
    func loadPackages() {
        isBusy = true
        Task {
            do {
                let out = try await client.shell("pm list packages")
                packages = out.split(separator: "\n").map { $0.replacingOccurrences(of: "package:", with: "").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.sorted()
                let dis = try await client.shell("pm list packages -d")
                disabledPackages = dis.split(separator: "\n").map { $0.replacingOccurrences(of: "package:", with: "").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.sorted()
                disabledPackageSet = Set(disabledPackages)
                appendLog("共 \(packages.count) 个包，已停用 \(disabledPackages.count) 个")
            } catch { appendLog("列包失败: \(error.localizedDescription)") }
            isBusy = false
        }
    }
    func packageAction(_ pkg: String, _ action: String) {
        let cmd: String
        switch action {
        case "disable": cmd = "pm disable-user --user 0 \(pkg)"
        case "enable": cmd = "pm enable \(pkg)"
        case "uninstall": cmd = "pm uninstall --user 0 \(pkg)"
        case "restore": cmd = "cmd package install-existing --user 0 \(pkg)"
        case "launch": cmd = "monkey -p \(pkg) -c android.intent.category.LAUNCHER 1"
        case "clear": cmd = "pm clear \(pkg)"
        default: return
        }
        isBusy = true; appendLog("$ \(cmd)")
        Task {
            do {
                let out = try await client.shell(cmd)
                appendLog("\(pkg) \(action): \(out.isEmpty ? "(无输出)" : out)")
                if action != "launch" { loadPackages() }
            } catch { appendLog("失败: \(error.localizedDescription)") }
            isBusy = false
        }
        if action == "launch" || action == "clear" { /* loadPackages not needed */ }
    }
    func restoreAllDesktops() {
        shellLogged("cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME", label: "桌面候选")
    }
    private var pendingKeys: [(Int, String)] = []
    private var keyDraining = false
    func keyEvent(_ code: Int, _ name: String) {
        // 按键先入队合并：连按方向键攒成一批，经长连接 shell 流一次发出，
        // 不再每键新建 ADB 流等进程退出（老电视上每键慢几百毫秒）。
        pendingKeys.append((code, name))
        guard !keyDraining else { return }
        keyDraining = true
        Task {
            while !pendingKeys.isEmpty {
                try? await Task.sleep(nanoseconds: 30_000_000)
                let batch = pendingKeys
                pendingKeys = []
                do {
                    try await client.sendKeys(batch.map { $0.0 })
                    let names = batch.map { $0.1 }
                    appendLog("遥控: " + (names.count > 4
                        ? "\(names.prefix(4).joined(separator: " "))…共\(names.count)键"
                        : names.joined(separator: " ")))
                } catch { appendLog("遥控失败: \(error.localizedDescription)") }
            }
            keyDraining = false
        }
    }
    func takeScreenshot() {
        isBusy = true
        Task {
            // 路径一：screencap -p 直接流式输出 PNG，不落文件，绕开 TCL 目录权限。
            // exec 通道会把 stderr 混进来，按 PNG 头定位真正图片起点。
            for attempt in 1...2 {
                do {
                    let raw = try await client.execBinary("screencap -p")
                    if let png = Self.extractPNG(raw), let img = UIImage(data: png) {
                        screenshot = img
                        appendLog("截图已拉回 \(png.count / 1024)KB（直流通道）")
                        isBusy = false
                        return
                    }
                    appendLog("截图直流第\(attempt)次拿到 \(raw.count) 字节但不是有效 PNG: \(String(decoding: raw.prefix(80), as: UTF8.self))")
                } catch {
                    appendLog("截图直流第\(attempt)次失败: \(error.localizedDescription)")
                }
            }
            // 路径二：写 /sdcard 再拉回（/data/local/tmp 在 TCL shell 下无权限）
            do {
                let out = try await client.shell("screencap -p /sdcard/tvshot.png; ls -l /sdcard/tvshot.png")
                appendLog("截图落盘: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
                let data = try await client.pullFile(remotePath: "/sdcard/tvshot.png")
                guard let png = Self.extractPNG(data), let img = UIImage(data: png) else {
                    throw ADBError.syncFailed("拉回 \(data.count) 字节但不是有效 PNG")
                }
                screenshot = img
                appendLog("截图已拉回 \(png.count / 1024)KB（/sdcard 通道）")
            } catch { appendLog("截图失败: \(error.localizedDescription)") }
            isBusy = false
        }
    }
    /// 从可能混有报错文本的数据里切出 PNG（校验 8 字节签名）。
    static func extractPNG(_ data: Data) -> Data? {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let bytes = [UInt8](data)
        guard bytes.count > sig.count else { return nil }
        for i in 0...(bytes.count - sig.count) where Array(bytes[i..<(i + sig.count)]) == sig {
            return Data(bytes[i...])
        }
        return nil
    }
    func installAPK(url: URL, setHomePackage: String? = nil) {
        isBusy = true
        let fileName = url.lastPathComponent
        let remotePath = "/data/local/tmp/\(fileName)"
        appendLog("推送 \(fileName) …")
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: tempURL)
                try FileManager.default.copyItem(at: url, to: tempURL)
                try await pushAndInstall(tempURL: tempURL, remotePath: remotePath, setHomePackage: setHomePackage)
            } catch { appendLog("安装失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))") }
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
    private var writableDir: String?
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
    /// 当前前台 Activity（判断安装器是否真的弹出来）。
    func topActivity() async -> String {
        let out = (try? await client.shell("dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|mResumedActivity' | head -2")) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// v3.4.2 单次传输：落盘文件供 PM 或系统安装器复用；无可写目录时才尝试唯一一次流式安装。
    /// InstallConfig/属性/实际回复若明确拒绝静默 PM，就停止后续 PM 安装命令，不修改电视安全设置。
    func pushAndInstall(tempURL: URL, remotePath: String, setHomePackage: String?, expectedPackage: String? = nil) async throws {
        var (pmAllowed, installerSwitch) = await detectInstallPolicy()
        let totalBytes = Int64((try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let fileName = tempURL.lastPathComponent
        var out = ""
        var pushedPath: String? = nil

        // 唯一一次传输：落到可写目录。若相同大小文件已存在，直接复用不重传。
        if let dir = await probeWritableDir() {
            let target = "\(dir)/\(fileName)"
            let existing = await remoteFileSize(target)
            if existing == totalBytes, totalBytes > 0 {
                pushedPath = target
                appendLog("电视上已有同名同大小文件 \(target)（\(totalBytes) 字节），复用不重传")
                installPhase = "文件已在电视上，准备安装…"
            } else {
                if existing > 0 { appendLog("电视上旧文件大小 \(existing) 与本地 \(totalBytes) 不一致，重新传输一次") }
                beginTransfer(totalBytes: totalBytes, label: "正在传输到电视（只传一次）…")
                let generation = progressGeneration
                do {
                    try await client.pushFile(localURL: tempURL, remotePath: target) { [weak self] sent, total in
                        Task { @MainActor in self?.updateProgress(sentBytes: sent, totalBytes: total, generation: generation) }
                    }
                    let landed = await remoteFileSize(target)
                    if landed == totalBytes {
                        pushedPath = target
                        appendLog("传输完成并校验大小一致: \(target)（\(landed) 字节），后续路线复用此文件不再重传")
                    } else {
                        appendLog("传输后校验不一致：电视上 \(landed) 字节，本地 \(totalBytes) 字节")
                    }
                } catch {
                    appendLog("传输失败（\(error.localizedDescription)）")
                }
            }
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
                if out.contains("Success") { break }
                if isExplicitInstallPolicyDenial(out) {
                    pmAllowed = false
                    installPhase = "电视策略禁止静默安装，准备系统安装器…"
                    appendLog("电视明确拒绝静默安装；停止其余 PM 安装命令，不尝试改系统策略。")
                    break
                }
                out = (try? await client.shell("cmd package install -r -t --user 0 \(shellQuote(path))")) ?? ""
                appendLog("路线1 cmd package install \(path): \(out.isEmpty ? "(无输出)" : out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))")
                if out.contains("Success") { break }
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
        if !out.contains("Success"), pushedPath == nil, pmAllowed {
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

        if !out.contains("Success"), pushedPath == nil, !pmAllowed {
            installPhase = "电视策略禁止静默安装，且未找到可供系统安装器使用的存储路径"
            appendLog("未找到电视可写目录；不会重试静默 PM，也不会绕过策略。请在电视上手动允许可信来源后再重试。")
        }

        // 路线2：只请求电视系统安装器显示确认界面，安装决定仍由电视和用户完成。
        if !out.contains("Success"), let pushedPath {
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
            if comp.contains("/") {
                variants.append(("指定系统解析组件", "am start -n \(shellQuote(comp)) -a android.intent.action.VIEW -d \(shellQuote("file://\(pushedPath)")) -t \(mime) -f 0x10000001 --grant-read-uri-permission"))
            }
            for pkg in ["com.android.packageinstaller", "com.google.android.packageinstaller", "com.tcl.packageinstaller"] where pkgs.contains(pkg) {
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
                if let pkg = expectedPackage ?? setHomePackage {
                    let path = (try? await client.shell("pm path \(pkg)")) ?? ""
                    if path.contains("package:") { out = "Success（电视安装器）"; installerShown = true; break }
                }
            }
            if installerShown, !out.contains("Success") {
                installPhase = "等待你在电视上确认安装…"
                if let pkg = expectedPackage ?? setHomePackage {
                    for _ in 0..<30 {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        let path = (try? await client.shell("pm path \(pkg)")) ?? ""
                        if path.contains("package:") {
                            out = "Success（电视安装器）"
                            appendLog("路线2 成功：\(pkg) 已装到电视")
                            break
                        }
                    }
                    if !out.contains("Success") { appendLog("路线2 安装器弹了但等 60 秒没装好（电视上可能没点确认）") }
                } else {
                    appendLog("路线2 安装器已调起，但不知道包名无法自动确认；请在电视上完成安装后回应用页刷新")
                }
            } else if !out.contains("Success") {
                let policyNote = (installerSwitch != "1" && installerSwitch != "(空)")
                    ? "电视安装器开关=\(installerSwitch)，策略可能也拦截了系统安装器。"
                    : "多种写法电视都没把安装器弹到前台。"
                appendLog("⚠ 路线2 失败：\(policyNote)请在电视上检查主页→设置→设备偏好设置→安全性和限制→未知来源（菜单依固件可能不同）；文件已在电视 \(pushedPath)，也可从电视文件管理器手动打开，系统权限仍由电视控制。")
                installPhase = "电视没弹安装确认，请检查电视设置与日志"
            }
        }
        appendLog("安装结果: \(out.isEmpty ? "(无输出)" : out)")
        guard out.contains("Success") else {
            throw ADBError.syncFailed("安装未成功，电视最后回复: \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))。TCL/雷鸟可先在电视界面检查：主页→设置→设备偏好设置→安全性和限制→未知来源；该路径按 TCL Android TV 通用说明，x32a0 菜单可能随地区/固件变化。找不到该项或授权后仍失败，请按本机固件向 TCL 确认，并附本次日志。")
        }
        if let pkg = expectedPackage ?? setHomePackage {
            let path = try await client.shell("pm path \(pkg)")
            appendLog(path.contains("package:")
                ? "验证通过：\(pkg) 已装到电视（\(path.trimmingCharacters(in: .whitespacesAndNewlines))）"
                : "警告：安装报 Success 但电视上查不到 \(pkg)，可能被 TCL 拦截，请在电视上确认")
        }
        if let pkg = setHomePackage {
            await setupDesktop(package: pkg)
        }
        loadPackages()
    }
    /// 安装成功后的桌面核对：只读查询，不自动改默认桌面、不授权、不硬启动。
    /// 默认桌面必须由用户在电视系统 UI 中本人确认，原厂桌面保留可恢复。
    func setupDesktop(package pkg: String) async {
        let path = (try? await client.shell("pm path \(pkg)")) ?? ""
        let enabled = (try? await client.shell("pm list packages -e \(pkg)")) ?? ""
        // 多路核对 HOME 入口：全局查询、限定本包查询、resolve、dumpsys 声明。
        // Aerial 有 standard（声明 HOME）与 guard（不声明 HOME，靠无障碍守护）两版，
        // 云端清单装到的可能是 guard 版——多路都查不到才判无 HOME，并把证据打进日志。
        let homesGlobal = (try? await client.shell("cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME")) ?? ""
        let homesPkg = (try? await client.shell("cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME -p \(pkg) 2>/dev/null")) ?? ""
        let resolved = (try? await client.shell("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME -p \(pkg) 2>/dev/null")) ?? ""
        let dump = (try? await client.shell("dumpsys package \(pkg) 2>/dev/null | grep -E 'versionName|android.intent.category.HOME|android.intent.action.MAIN' | head -20")) ?? ""
        let components = (homesGlobal + "\n" + homesPkg + "\n" + resolved)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(pkg + "/") }
        let dumpHasHome = dump.contains("android.intent.category.HOME")
        let hasHome = !components.isEmpty || dumpHasHome
        appendLog("桌面核对 \(pkg)：已安装=\(path.contains("package:") ? "是" : "否")，已启用=\(enabled.contains(pkg) ? "是" : "否")，含 MAIN+HOME 入口=\(hasHome ? "是" : "未查到")")
        appendLog("HOME 入口组件：\(components.isEmpty ? "(查询无本包组件)" : Array(Set(components)).joined(separator: ", "))；dumpsys 声明 HOME=\(dumpHasHome ? "是" : "否")")
        let ver = dump.split(separator: "\n").first { $0.contains("versionName") }?.trimmingCharacters(in: .whitespaces) ?? ""
        if !ver.isEmpty { appendLog("已装版本：\(ver)") }
        if !path.contains("package:") {
            desktopNextStep = "⚠ 核对：电视上没查到这个包（可能没装上或查询失败），先看上方安装日志，不要设默认桌面。"
            appendLog("桌面核对未通过：pm path 无结果，不下已装好结论")
        } else if hasHome {
            desktopNextStep = "✅ 已装好，且有 HOME 入口。下一步在电视上手动设默认桌面：遥控进 设置 → 应用/默认应用 → 桌面（主页应用）→ 选这个桌面并确认；设完按遥控主页键验证。原厂桌面保留别删，留退路。"
            appendLog("请在电视系统设置/默认应用界面由你本人选择该桌面并确认；本工具不自动改默认桌面。原厂桌面保留，不要删除。")
        } else if pkg.hasPrefix("app.orchard.tv") || pkg.hasPrefix("app.halotv.launcher") {
            desktopNextStep = "⚠ 装到的是守护版：没有 HOME 入口，不能在系统里设为默认桌面。在电视上手动开守护：①遥控按主页，进 设置 ②找「无障碍」③找到这个桌面的守护服务并开启 ④按主页键看它是否接管。找不到「无障碍」菜单，说明这台固件不开放守护，改装清单里标「标准版 · 有 HOME」的条目。原厂桌面保留别删。"
            appendLog("该包多路核对均无 HOME 入口：装到的应是 guard 守护版（不声明 HOME，靠无障碍守护接管，专为 TCL 等拒绝第三方桌面的固件）。它不能在系统里设为默认桌面；按桌面页上屏步骤在电视设置→无障碍里手动开启守护服务，或改装清单里标 standard/标准版的桌面。普通 MainActivity 不等于 HOME。")
        } else {
            desktopNextStep = "⚠ 这个包没有 HOME 入口，不能当桌面用。改装清单里标「标准版 · 有 HOME」的桌面条目。"
            appendLog("该包多路核对均无 HOME 入口，不能当作桌面；请改装清单里带 HOME 入口的桌面条目。普通 MainActivity 不等于 HOME。")
        }
        await loadDeviceInfo()
    }
    // 云端清单（原包同源接口，标注来源）
    func loadCatalog(channel: String, title: String) {
        catalogTitle = title; isBusy = true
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
                let parsed = apps.filter { !(($0["pkg"] as? String) ?? "").isEmpty && !(($0["apk"] as? String) ?? "").isEmpty }.map { a in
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
    func installCatalogApp(_ app: CatalogApp, setHome: Bool) {
        guard !isBusy else { installError = "已有任务在进行，等它完成或先取消。"; return }
        isBusy = true
        installError = ""
        desktopNextStep = ""
        installPhase = "正在下载 \(app.name)…"
        appendLog("下载 \(app.name) …")
        installTask = Task {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(app.package).apk")
            do {
                guard let url = URL(string: app.url) else { throw URLError(.badURL) }
                let dl = APKDownloader(); downloader = dl; isDownloading = true
                dl.onProgress = { [weak self] written, expected in
                    Task { @MainActor in
                        guard let self else { return }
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
                isDownloading = false; downloader = nil
                defer { try? FileManager.default.removeItem(at: downloadedURL) }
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
                try data.write(to: tempURL, options: .atomic)
                appendLog("下载完成并校验：\(data.count) 字节，SHA-256 \(sha.prefix(16))…，开始传输到电视")
                installPhase = "下载完成，准备传输…"
                progress = 0; progressSentBytes = 0; progressTotalBytes = 0
                try await pushAndInstall(tempURL: tempURL, remotePath: "/data/local/tmp/\(app.package).apk",
                                         setHomePackage: setHome ? app.package : nil,
                                         expectedPackage: app.package)
                try? FileManager.default.removeItem(at: tempURL)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "已取消。临时文件已清理，未向电视传输。"
                appendLog("下载已取消，临时文件已清理")
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                installError = "失败：\(error.localizedDescription)。\(failureAdvice(error))"
                appendLog("云端安装失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
            isDownloading = false; downloader = nil
            isBusy = false; clearTransferProgress()
            if installError.isEmpty { installPhase = "" }
        }
    }
    // MARK: v3.3 丰富化
    func shellQuote(_ t: String) -> String { "'" + t.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    func sendTextToTV() {
        let t = pushText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let isASCII = t.allSatisfy { $0.isASCII }
        if isASCII {
            let esc = t.replacingOccurrences(of: " ", with: "%s")
            shellLogged("input text \(shellQuote(esc))", label: "文字已发送")
        } else {
            // 中文走 ADBKeyboard 广播（电视装有该输入法时生效），并尝试 input text 兜底
            let b64 = Data(t.utf8).base64EncodedString()
            shellLogged("am broadcast -a ADB_INPUT_B64 --es msg \(shellQuote(b64)); input text \(shellQuote(t.replacingOccurrences(of: " ", with: "%s")))",
                        label: "中文已发送（若电视没上字：需在电视安装并启用 ADBKeyboard 输入法，或改发英文/拼音）")
        }
    }
    func openLinkOnTV() {
        var u = pushLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        if !u.contains("://") { u = "https://" + u }
        shellLogged("am start -a android.intent.action.VIEW -d \(shellQuote(u))", label: "已在电视打开链接")
    }
    func setBrightness() {
        let v = Int(brightness)
        // 写完立刻回读验证，日志里能看出电视到底听不听系统亮度
        shellLogged("settings put system screen_brightness_mode 0; settings put system screen_brightness \(v); echo 回读模式=$(settings get system screen_brightness_mode) 回读亮度=$(settings get system screen_brightness)",
                    label: "亮度设 \(v)/255（回读一致才算生效；部分电视背光不听系统亮度）", busy: false)
    }
    func setVolume() {
        let v = Int(volume)
        // cmd media_session 是新系统命令，安卓9 报 No shell command implementation。
        // 改用 media volume（安卓9 自带），失败再 service call audio 兜底，最后回读。
        Task {
            // 新系统（SDK31+）优先 cmd media_session，老固件用 media volume
            if sdkInt >= 31 {
                let out = (try? await client.shell("cmd media_session volume --stream 3 --set \(v)")) ?? ""
                if !out.contains("No shell") && !out.lowercased().contains("error") {
                    appendLog("音量 \(v) 已设（media_session）")
                    return
                }
            }
            let out = (try? await client.shell("media volume --stream 3 --set \(v) --show")) ?? ""
            let failed = out.isEmpty || out.lowercased().contains("error")
                || out.contains("No shell") || out.contains("not found")
            if failed {
                let svc = (try? await client.shell("service call audio 3 i32 3 i32 \(v) i32 1")) ?? ""
                appendLog("音量 \(v)：media volume 不可用（\(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))），已走 service call audio: \(svc.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))")
            } else {
                appendLog("音量 \(v): \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))")
            }
        }
    }
    func sleepTimer(minutes: Int) {
        shellLogged("nohup sh -c 'sleep \(minutes * 60); input keyevent 223' >/dev/null 2>&1 & echo ok",
                    label: "\(minutes) 分钟后息屏已设定（电视重启则失效）")
    }
    func loadStorage() {
        isBusy = true
        Task {
            var rows: [(String, Double, String)] = []
            for (label, path) in [("数据分区", "/data"), ("系统分区", "/system"), ("缓存分区", "/cache")] {
                // Android 9 老固件 df 输出会换行/列名不同：全量 token 化，
                // 找「总量 已用 可用 百分比%」数字序列，不按固定列号硬套
                guard let out = try? await client.shell("df -k \(path)") else { continue }
                let tokens = out.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
                var parsed: (total: Double, used: Double, pct: String)? = nil
                if tokens.count >= 4 {
                    for i in 0...(tokens.count - 4) {
                        if let total = Double(tokens[i]), let used = Double(tokens[i + 1]),
                           Double(tokens[i + 2]) != nil, tokens[i + 3].hasSuffix("%"), total > 0 {
                            parsed = (total, used, tokens[i + 3])
                            break
                        }
                    }
                }
                if let p = parsed {
                    let gb = { (kb: Double) in String(format: "%.1fG", kb / 1048576) }
                    rows.append((label, p.used / p.total, "\(gb(p.used)) / \(gb(p.total)) · \(p.pct)"))
                } else {
                    appendLog("\(label) df 解析失败，电视原始输出: \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
                }
            }
            storageRows = rows
            appendLog(rows.isEmpty ? "存储读取失败" : "存储详情已更新")
            isBusy = false
        }
    }
    /// 去广告停用候选：只含明确标「可删」且非关键包；设置/安装器/原厂桌面/输入法等永不入选。
    /// 停用可逆（应用页点启用恢复），执行前 UI 逐项列出并经用户确认；不承诺去掉所有广告。
    var batchCandidates: [String] {
        let protected = ["settings", "packageinstaller", "launcher", "home", "inputmethod", "ime"]
        return packages.filter { pkg in
            PackageInfo.meta(for: pkg).advice == "可删"
                && !disabledPackages.contains(pkg)
                && !protected.contains(where: { pkg.lowercased().contains($0) })
        }
    }
    func batchDisable() {
        let list = batchCandidates
        guard !list.isEmpty else { appendLog("没有可批量停用的广告预装（先列出全部应用）"); return }
        isBusy = true
        Task {
            var ok = 0
            for pkg in list {
                let out = (try? await client.shell("pm disable-user --user 0 \(pkg)")) ?? ""
                if out.contains("disabled") || out.contains("new state") { ok += 1 }
                appendLog("停用 \(PackageInfo.meta(for: pkg).name) (\(pkg)): \(out.isEmpty ? "(无输出)" : out)")
            }
            appendLog("批量停用完成：\(ok)/\(list.count) 成功。误停的在应用页点启用即可恢复。")
            isBusy = false
            loadPackages()
        }
    }
    func restoreFactoryDesktop() {
        isBusy = true
        Task {
            let thirdParty = ["app.orchard.tv", "app.orchard.tv.lite"]
            for pkg in thirdParty where packages.contains(pkg) {
                let out = (try? await client.shell("pm disable-user --user 0 \(pkg)")) ?? ""
                appendLog("停用第三方桌面 \(pkg): \(out.isEmpty ? "(无输出)" : out)")
            }
            // 恢复被停用的原厂桌面候选（谨慎标签的 launcher 类）
            for pkg in disabledPackages where PackageInfo.meta(for: pkg).name.contains("桌面") {
                _ = try? await client.shell("pm enable \(pkg)")
                appendLog("已启用桌面候选 \(pkg)")
            }
            _ = try? await client.shell("input keyevent 3")
            appendLog("已按主页键。若仍进第三方桌面：电视设置→应用→默认应用里选回原厂桌面，或卸载第三方桌面。")
            isBusy = false
            await loadDeviceInfo()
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
    func addFavorite() {
        let c = command.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty, !favorites.contains(c) else { return }
        favorites.append(c)
        UserDefaults.standard.set(favorites, forKey: "fav_cmds")
    }
    func removeFavorite(_ c: String) {
        favorites.removeAll { $0 == c }
        UserDefaults.standard.set(favorites, forKey: "fav_cmds")
    }
    /// 从 resolve/query --brief 输出里提取组件名（pkg/.Activity 或 pkg/full.Class）。
    /// 只接受无空格、包名带点的行；排除系统选择器 ResolverActivity。
    nonisolated func parseActivityComponents(_ out: String) -> [String] {
        var result: [String] = []
        for raw in out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // dumpsys 行形如 "9a1b2c com.tcl.settings/.MainActivity filter ..."，
            // 逐词找含 "/" 的词；--brief 输出整行就是组件名，同样适用。
            for token in line.split(separator: " ") {
                let t = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"',"))
                guard t.contains("/"), !t.contains("://") else { continue }
                let parts = t.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, parts[0].contains("."), !parts[1].isEmpty,
                      parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }),
                      parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "$" }),
                      !t.contains("ResolverActivity") else { continue }
                if !result.contains(t) { result.append(t) }
            }
        }
        return result
    }
    /// 电视设置：TCL x32a0 实机标准 SETTINGS 解析不到（No activity found），
    /// 改为只读多路解析候选入口，逐个启动并查前台验证。
    /// 边界：只启动系统解析器（resolve/query）返回的已导出官方入口，
    /// dumpsys 发现但解析器不返回的组件视为未确认导出，跳过不硬启动。
    func openTVSettings() {
        guard !isBusy else { appendLog("正在忙，等当前任务完成再开电视设置"); return }
        isBusy = true
        installError = ""
        installPhase = "正在查找电视设置入口…"
        Task {
            let before = await topActivity()
            appendLog("打开电视设置：按键前前台=\(before.isEmpty ? "(查不到)" : before.prefix(140))")
            var candidates: [String] = []
            let addCandidates: @MainActor ([String], String) -> Void = { comps, source in
                for c in comps where !candidates.contains(c) {
                    // 桌面本体不是设置入口，排除，避免把灵控桌面当设置打开
                    if c.hasPrefix("com.tcl.cyberui/") { continue }
                    candidates.append(c)
                    self.appendLog("设置候选[\(source)]: \(c)")
                }
            }
            let resolve: @MainActor (String, String) async -> [String] = { label, cmd in
                let out = (try? await self.client.shell(cmd)) ?? ""
                let comps = self.parseActivityComponents(out)
                self.appendLog("解析[\(label)]: \(comps.isEmpty ? "无（\(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))）" : comps.joined(separator: ", "))")
                return comps
            }
            // 1) 全局标准入口多种 action/category（只读解析）
            addCandidates(await resolve("SETTINGS", "cmd package resolve-activity --brief -a android.settings.SETTINGS 2>/dev/null"), "SETTINGS")
            addCandidates(await resolve("SETTINGS query", "cmd package query-activities --brief -a android.settings.SETTINGS 2>/dev/null"), "SETTINGS query")
            addCandidates(await resolve("TV_SETTINGS", "cmd package resolve-activity --brief -a android.settings.TV_SETTINGS 2>/dev/null"), "TV_SETTINGS")
            // 2) 找含 settings 的包，知名包优先
            let pmOut = (try? await client.shell("pm list packages 2>/dev/null | grep -i setting")) ?? ""
            var settingPkgs = pmOut.split(separator: "\n").map {
                $0.replacingOccurrences(of: "package:", with: "").trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            let known = ["com.tcl.settings", "com.android.tv.settings", "com.android.settings"]
            settingPkgs.sort { a, b in
                let ia = known.firstIndex(of: a) ?? 99, ib = known.firstIndex(of: b) ?? 99
                return ia != ib ? ia < ib : a < b
            }
            // 已知包即使 grep 没扫到也纳入只读解析（解析不到自然无候选，不硬启动）
            for k in known where !settingPkgs.contains(k) { settingPkgs.append(k) }
            settingPkgs = Array(settingPkgs.prefix(6))
            appendLog("含 settings 的包: \(settingPkgs.isEmpty ? "(无)" : settingPkgs.joined(separator: ", "))")
            // 3) 每包多组合解析 + dumpsys 发现交叉验证
            for pkg in settingPkgs {
                addCandidates(await resolve("\(pkg) MAIN+LEANBACK", "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER -p \(pkg) 2>/dev/null"), "\(pkg) LEANBACK")
                addCandidates(await resolve("\(pkg) MAIN+LAUNCHER", "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p \(pkg) 2>/dev/null"), "\(pkg) LAUNCHER")
                addCandidates(await resolve("\(pkg) MAIN", "cmd package query-activities --brief -a android.intent.action.MAIN -p \(pkg) 2>/dev/null"), "\(pkg) MAIN")
                addCandidates(await resolve("\(pkg) SETTINGS", "cmd package resolve-activity --brief -a android.settings.SETTINGS -p \(pkg) 2>/dev/null"), "\(pkg) SETTINGS")
                // dumpsys 只读发现：记录该包声明的入口，与解析器结果对照；
                // 解析器没返回的只记录不启动（未确认导出）。
                let dump = (try? await client.shell("dumpsys package \(pkg) 2>/dev/null | grep -E 'android.intent.action.MAIN|LEANBACK_LAUNCHER|android.intent.category.LAUNCHER|android.settings.SETTINGS' -B 1 | head -40")) ?? ""
                let dumpComps = parseActivityComponents(dump).filter { $0.hasPrefix(pkg + "/") }
                if !dumpComps.isEmpty {
                    appendLog("dumpsys[\(pkg)] 声明入口: \(dumpComps.joined(separator: ", "))")
                    for c in dumpComps where !candidates.contains(c) {
                        // 显式组件再向解析器确认一次导出状态，确认到才加入候选
                        let check = await resolve("确认导出 \(c)", "cmd package query-activities --brief -n \(shellQuote(c)) 2>/dev/null")
                        if check.contains(c) {
                            addCandidates([c], "dumpsys+解析器确认")
                        } else {
                            appendLog("跳过 \(c)：dumpsys 有声明但解析器未返回，未确认导出，不硬启动")
                        }
                    }
                }
            }
            // 4) 逐个启动候选并查前台验证
            var failures: [String] = []
            for comp in candidates.prefix(8) {
                let pkg = String(comp.split(separator: "/").first ?? "")
                appendLog("尝试打开设置入口: \(comp)")
                let out = (try? await client.shell("am start -n \(shellQuote(comp)) --user 0")) ?? ""
                let reply = out.trimmingCharacters(in: .whitespacesAndNewlines)
                appendLog("启动回复[\(comp)]: \(reply.isEmpty ? "(无输出)" : reply.prefix(200))")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let top = await topActivity()
                appendLog("启动后前台: \(top.isEmpty ? "(查不到)" : top.prefix(160))")
                let replyError = reply.localizedCaseInsensitiveContains("error")
                    || reply.localizedCaseInsensitiveContains("exception")
                    || reply.localizedCaseInsensitiveContains("unable to resolve")
                    || reply.localizedCaseInsensitiveContains("permission denial")
                if !pkg.isEmpty, top.contains(pkg), !replyError {
                    installPhase = "电视设置已打开 ✓"
                    installError = ""
                    appendLog("电视设置已打开并经前台验证: \(comp)")
                    isBusy = false
                    return
                }
                failures.append("\(comp)：\(replyError ? String(reply.prefix(90)) : "前台未切到该包")")
            }
            installPhase = ""
            installError = candidates.isEmpty
                ? "电视设置没打开：这台电视没解析到已导出的设置入口。请用遥控器手动开：主页 → 设置（齿轮图标）→ 设备偏好设置/系统 → 安全性和限制 → 未知来源。"
                : "电视设置没打开：试了 \(min(candidates.count, 8)) 个候选入口都没切到前台（\(failures.joined(separator: "；").prefix(220))）。请用遥控器手动开：主页 → 设置（齿轮图标）→ 设备偏好设置/系统 → 安全性和限制 → 未知来源。"
            appendLog("电视设置打开失败，候选 \(candidates.count) 个全部未通过前台验证，已提示手动路径")
            isBusy = false
        }
    }
    /// 主页键实测：只发 HOME 键，读 HOME 候选与前台，分开报告，不硬启动任何 Activity。
    func homeKeyTest() {
        Task {
            let before = await topActivity()
            let homes = (try? await client.shell("cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME")) ?? ""
            let resolved = (try? await client.shell("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME")) ?? ""
            appendLog("主页键实测：按键前前台=\(before.isEmpty ? "(查不到)" : before.prefix(120))")
            appendLog("HOME 候选: \(homes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "(无)" : homes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))")
            appendLog("当前解析的默认桌面: \(resolved.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))")
            do {
                let out = try await client.shell("input keyevent 3")
                appendLog("HOME 键已发送，电视回复: \(out.isEmpty ? "(无输出，按键通道无回执)" : out.prefix(120))")
            } catch {
                appendLog("HOME 键发送失败: \(error.localizedDescription)")
                return
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let after = await topActivity()
            appendLog("按键后实际前台桌面: \(after.isEmpty ? "(查不到)" : after.prefix(160))。若不是目标桌面，需在电视系统 UI 手动设默认，本工具不自动改。")
        }
    }
    func cancelInstall() {
        guard isDownloading else { installError = "已进入传输/安装阶段，不能中途取消；等电视返回结果。"; return }
        downloader?.cancel()
        installTask?.cancel()
        installError = "已取消。临时文件已清理，未向电视传输。"
        installPhase = ""
        clearTransferProgress()
        isBusy = false
        appendLog("用户取消下载/安装，临时文件清理")
    }
    func maintenance(_ kind: String) {
        switch kind {
        case "trim": shellLogged("pm trim-caches 1024M", label: "清理缓存")
        case "reboot": shellLogged("reboot", label: "重启电视")
        case "home": keyEvent(3, "主页")
        case "settings": openTVSettings()
        default: break
        }
    }
}


// MARK: - v3 设计系统（tvOS 影院感 + 液态玻璃）
enum DS {
    static let ink = Color(red: 0.02, green: 0.02, blue: 0.05)
    static let cardRadius: CGFloat = 26
    private static let huePalettes: [[Color]] = [
        [.blue, .cyan], [.purple, .pink], [.orange, .red], [.green, .mint],
        [.indigo, .purple], [.teal, .green], [.pink, .orange], [.cyan, .blue],
        [.yellow, .orange], [.mint, .teal]
    ]
    static func hueGradient(_ seed: String) -> LinearGradient {
        let idx = abs(seed.unicodeScalars.reduce(0) { $0 + Int($1.value) }) % huePalettes.count
        return LinearGradient(colors: huePalettes[idx], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct AuroraBackground: View, Equatable {
    // 静态极光：旧版 MeshGradient 9 秒循环漂移让 GPU 一直满载重绘，是卡顿源之一
    var body: some View {
        ZStack {
            DS.ink
            if #available(iOS 18.0, *) {
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.5, 0], [1, 0],
                [0, 0.5], [0.5, 0.45], [1, 0.5],
                [0, 1], [0.5, 1], [1, 1]
            ], colors: [
                Color(red: 0.05, green: 0.10, blue: 0.35), Color(red: 0.16, green: 0.05, blue: 0.38), Color(red: 0.02, green: 0.16, blue: 0.30),
                Color(red: 0.10, green: 0.04, blue: 0.28), Color(red: 0.05, green: 0.22, blue: 0.42), Color(red: 0.28, green: 0.06, blue: 0.30),
                Color(red: 0.02, green: 0.03, blue: 0.10), Color(red: 0.04, green: 0.10, blue: 0.22), Color(red: 0.02, green: 0.02, blue: 0.06)
            ])
            .opacity(0.85)
            } else {
                LinearGradient(colors: [Color(red: 0.08, green: 0.10, blue: 0.32),
                                        Color(red: 0.16, green: 0.06, blue: 0.30),
                                        Color(red: 0.02, green: 0.12, blue: 0.24)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            RadialGradient(colors: [.cyan.opacity(0.20), .clear], center: .topTrailing, startRadius: 0, endRadius: 420)
            RadialGradient(colors: [.purple.opacity(0.18), .clear], center: .bottomLeading, startRadius: 0, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}

struct GlassPanel: ViewModifier {
    var radius: CGFloat = DS.cardRadius
    func body(content: Content) -> some View {
        // 性能：每张卡都挂实时 glassEffect + 大阴影，滚动时 GPU 扛不住（实机变卡）。
        // 卡片改轻量半透明填充+渐变描边，观感接近；真液态玻璃只保留底部标签栏一处。
        content
            .background(
                LinearGradient(colors: [.white.opacity(0.10), .white.opacity(0.05)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8))
    }
}
extension View { func glassPanel(_ r: CGFloat = DS.cardRadius) -> some View { modifier(GlassPanel(radius: r)) } }

/// 全 App 按钮按压反馈：玻璃高亮、缩放回弹、轻震，松手恢复。
/// 注意不要加扩散圆圈——旧版圆圈逻辑反了，未按时常驻在每个按钮上。
struct LiquidPress: ButtonStyle {
    var cornerRadius: CGFloat = 19
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                LinearGradient(colors: [.white.opacity(pressed ? 0.38 : 0.0),
                                        .cyan.opacity(pressed ? 0.20 : 0.0),
                                        .purple.opacity(pressed ? 0.16 : 0.0)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(LinearGradient(colors: [.white.opacity(pressed ? 0.85 : 0.18),
                                                    .white.opacity(pressed ? 0.25 : 0.04)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: pressed ? 1.4 : 0.8))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(pressed ? 0.92 : 1)
            .brightness(pressed ? 0.14 : 0)
            .animation(.spring(response: 0.32, dampingFraction: 0.52), value: pressed)
            .onChange(of: pressed) { _, now in
                if now { UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.6) }
            }
    }
}

struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

struct IconBadge: View {
    let symbol: String
    let colors: [Color]
    var size: CGFloat = 38
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: size * 0.30, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.30, style: .continuous).stroke(.white.opacity(0.35), lineWidth: 0.7))
            .shadow(color: colors.first?.opacity(0.45) ?? .clear, radius: 8, y: 4)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 21, weight: .bold)).tracking(-0.4)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.55)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PrimaryButton: View {
    let title: String
    var symbol: String? = nil
    var colors: [Color] = [.blue, .cyan]
    var disabled = false
    var darkText = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol { Image(systemName: symbol).font(.system(size: 15, weight: .semibold)) }
                Text(title).font(.system(size: 16, weight: .semibold))
            }
            .foregroundStyle(darkText ? Color.black : Color.white)
            .padding(.horizontal, 20).padding(.vertical, 13)
            .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 0.7))
            .shadow(color: colors.first?.opacity(0.5) ?? .clear, radius: 12, y: 5)
            .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(LiquidPress()).disabled(disabled)
    }
}

struct GhostButton: View {
    let title: String
    var symbol: String? = nil
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: 14, weight: .semibold)) }
                Text(title).font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .opacity(disabled ? 0.4 : 1)
        }
        .glassPanel(20)
        .buttonStyle(LiquidPress()).disabled(disabled)
    }
}

struct GlassField: View {
    let placeholder: String
    @Binding var text: String
    var symbol = "magnifyingglass"
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(.white.opacity(0.55))
            TextField(placeholder, text: $text)
                .autocapitalization(.none).disableAutocorrection(true)
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 15).padding(.vertical, 13)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 0.8))
    }
}

// MARK: - 底部标签栏（液态玻璃透镜：透明透镜罩住图标，长按凸起、滑动拉伸、边缘折射高光；
// 图标文字固定尺寸不缩放不拉伸不重叠，形变只发生在透镜层）
struct LiquidTabBar: View {
    @Binding var tab: Int
    var onSelect: (Int) -> Void
    private let items = [("连接", "tv"), ("应用", "square.grid.2x2.fill"), ("桌面", "house.fill"),
                         ("遥控", "appletvremote.gen4.fill"), ("更多", "ellipsis")]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragIndex: Int? = nil
    @State private var dragCenterX: CGFloat? = nil
    @State private var stretch: CGFloat = 1
    @State private var lastDragX: CGFloat? = nil
    @State private var lastDragTime: Date? = nil
    private let pad: CGFloat = 8
    private let barHeight: CGFloat = 78
    // 震动发生器复用，不在每次手势事件里新建
    private static let impact = UIImpactFeedbackGenerator(style: .medium)
    private static let selection = UISelectionFeedbackGenerator()
    private var pressing: Bool { dragCenterX != nil && !reduceMotion }

    var body: some View {
        GeometryReader { geo in
            let itemW = (geo.size.width - pad * 2) / CGFloat(items.count)
            let active = dragIndex ?? tab
            let restCenter = pad + itemW * (CGFloat(tab) + 0.5)
            let firstCenter = pad + itemW * 0.5
            let lastCenter = pad + itemW * (CGFloat(items.count) - 0.5)
            let lensCenter = dragCenterX.map { min(max($0, firstCenter), lastCenter) } ?? restCenter
            let lensW = (itemW - 2) * (pressing ? stretch : 1)
            let lensH = pressing ? (barHeight - 4) * 1.30 : barHeight - 12
            ZStack(alignment: .leading) {
                // 栏体
                Capsule()
                    .fill(.ultraThinMaterial)
                    .background(Color(red: 0.05, green: 0.06, blue: 0.12).opacity(0.55), in: Capsule())
                    .overlay(Capsule().stroke(
                        LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.10), .white.opacity(0.24)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1.0))
                    .shadow(color: .black.opacity(0.42), radius: 20, y: 9)
                    .frame(width: geo.size.width, height: barHeight)
                // 图标文字层：固定尺寸，永不缩放/拉伸
                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                        VStack(spacing: 4) {
                            Image(systemName: item.1).font(.system(size: 26, weight: .semibold))
                            Text(item.0).font(.system(size: 13, weight: active == i ? .bold : .medium))
                        }
                        .foregroundStyle(active == i ? .white : .white.opacity(0.62))
                        .frame(width: itemW, height: barHeight)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, pad)
                // 图标文字层不挂任何形变/shader：折射只靠透镜层边缘高光，
                // 避免选中图标文字被拉变形重叠（v3.4.4 实机问题，豆包版同结论）
                // 液态玻璃透镜层：罩在图标之上，长按凸起溢出栏高，滑动横向拉伸
                lens
                    .frame(width: lensW, height: lensH)
                    .offset(x: lensCenter - lensW / 2, y: pressing ? -7 : 0)
                    // 只在交互时绘制：拖动中透镜直接跟手（无弹簧追赶、无常驻动画），
                    // 松手才弹簧落位；常态零动画、零重绘。
                    .animation(pressing ? nil
                               : (reduceMotion ? .easeOut(duration: 0.15)
                                  : .spring(response: 0.34, dampingFraction: 0.72)), value: lensCenter)
                    .animation(reduceMotion ? .easeOut(duration: 0.15)
                               : .spring(response: 0.34, dampingFraction: 0.70), value: pressing)
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: barHeight)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let idx = index(at: value.location.x, itemW: itemW)
                        if dragCenterX == nil {
                            Self.impact.prepare()
                            Self.impact.impactOccurred(intensity: 0.8)
                        } else if dragIndex != idx {
                            Self.selection.selectionChanged()
                        }
                        // 滑动速度 → 横向拉伸量（只拉透镜，不动图标）；
                        // 拉伸量量化、位移太小不写状态，减少手势中重绘次数
                        let now = Date()
                        if let lx = lastDragX, let lt = lastDragTime {
                            let dt = max(now.timeIntervalSince(lt), 0.001)
                            let v = abs(value.location.x - lx) / CGFloat(dt)
                            let target = reduceMotion ? 1 : min(1 + v / 3000, 1.32)
                            let quantized = (target * 50).rounded() / 50
                            if quantized != stretch { stretch = quantized }
                        }
                        lastDragX = value.location.x
                        lastDragTime = now
                        if dragCenterX == nil || abs(value.location.x - (dragCenterX ?? 0)) > 0.5 {
                            dragCenterX = value.location.x
                        }
                        if dragIndex != idx { dragIndex = idx }
                    }
                    .onEnded { value in
                        let idx = index(at: value.location.x, itemW: itemW)
                        dragCenterX = nil
                        dragIndex = nil
                        stretch = 1
                        lastDragX = nil
                        lastDragTime = nil
                        tab = idx
                        onSelect(idx)
                    }
            )
        }
        .frame(height: barHeight)
        .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 10)
    }

    /// 透明玻璃透镜：iOS 26 真 glassEffect 折射罩住图标；iOS 18 超薄材质+高光模拟。
    /// 边缘折射高光用角向渐变描边（青/白/粉细边），顶部一道镜面高光。
    @ViewBuilder
    private var lens: some View {
        ZStack {
            if #available(iOS 26.0, *) {
                Capsule().fill(Color.clear)
                    .glassEffect(.clear, in: Capsule())
            } else {
                Capsule().fill(.ultraThinMaterial)
                    .background(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.06), .white.opacity(0.14)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
            }
            // 顶部镜面高光
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(pressing ? 0.50 : 0.32), .white.opacity(0)],
                                     startPoint: .top, endPoint: .center))
                .padding(.horizontal, 8).padding(.top, 3).padding(.bottom, 20)
            // 边缘折射细边
            Capsule().stroke(
                AngularGradient(colors: [.white.opacity(0.85), .cyan.opacity(0.35), .white.opacity(0.12),
                                         .pink.opacity(0.35), .white.opacity(0.85)],
                                center: .center),
                lineWidth: pressing ? 1.7 : 1.1)
        }
        .shadow(color: .black.opacity(pressing ? 0.45 : 0.22), radius: pressing ? 22 : 10, y: pressing ? 11 : 4)
    }

    private func index(at x: CGFloat, itemW: CGFloat) -> Int {
        min(max(Int((x - pad) / itemW), 0), items.count - 1)
    }
}

// MARK: - 主界面
struct ContentView: View {
    @StateObject private var vm = TVViewModel()
    @State private var tab = 0
    @State private var showingFilePicker = false
    @State private var showingAppreciation = false
    @State private var pendingAction: (String, String)?
    @State private var pendingCatalog: (CatalogApp, Bool)?
    @State private var showBatchConfirm = false
    @State private var showRestoreConfirm = false
    @State private var showLaunch = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // 静态背景不随业务状态重绘（共享渲染、只在需要时绘制）
            AuroraBackground().equatable()
            // 液态玻璃底栏：iOS 26+ 用系统原生 TabView（真 Liquid Glass，
            // 长按滑动透镜与系统/Muse 同款，GPU 渲染不掉帧）；
            // iOS 18 用自绘回退栏。研究依据 Apple HIG 与开源 LiquidGlass 实现：
            // 玻璃只在导航层、GlassEffectContainer 分组、regular 变体保文字可读。
            if #available(iOS 26.0, *) {
                nativeTabView
            } else {
                VStack(spacing: 0) {
                    header
                    ZStack {
                        page(0) { connectTab }
                        page(1) { appsTab }
                        page(2) { desktopTab }
                        page(3) { remoteTab }
                        page(4) { moreTab }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    tabBar
                }
            }
            if showLaunch {
                LaunchArcView(reduceMotion: reduceMotion) { showLaunch = false }
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .preferredColorScheme(.dark)
        .buttonStyle(LiquidPress())
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { Self.dismissKeyboard() }
                    .font(.system(size: 16, weight: .semibold))
            }
        }
        .fullScreenCover(isPresented: $showingAppreciation) { AppreciationView() }
        .sensoryFeedback(.selection, trigger: tab)
        .fileImporter(isPresented: $showingFilePicker, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { vm.installAPK(url: url) }
        }
        .alert("确认操作？", isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } })) {
            Button("取消", role: .cancel) { pendingAction = nil }
            Button("继续", role: .destructive) {
                if let (pkg, act) = pendingAction { vm.packageAction(pkg, act) }
                pendingAction = nil
            }
        } message: {
            Text(pendingAction.map { "\($0.1) \($0.0)\n\(PackageInfo.meta(for: $0.0).name) · 建议：\(PackageInfo.meta(for: $0.0).advice)\n警告：若这是唯一原厂桌面，动完主页键无处可去、黑屏反复闪，小米等机型尤其别动原厂桌面。先装好替代桌面。停用≠卸载，停用被拒绝不会自动改卸载。" } ?? "")
        }
        .alert("批量停用广告预装？", isPresented: $showBatchConfirm) {
            Button("取消", role: .cancel) {}
            Button("全部停用", role: .destructive) { vm.batchDisable() }
        } message: {
            Text("将停用以下 \(vm.batchCandidates.count) 个标为可删的预装（受保护包已跳过，停用可恢复）：\n" +
                 vm.batchCandidates.prefix(15).map { "· \(PackageInfo.meta(for: $0).name)" }.joined(separator: "\n") +
                 (vm.batchCandidates.count > 15 ? "\n…等共 \(vm.batchCandidates.count) 个" : ""))
        }
        .alert("还原原厂桌面？", isPresented: $showRestoreConfirm) {
            Button("取消", role: .cancel) {}
            Button("还原", role: .destructive) { vm.restoreFactoryDesktop() }
        } message: {
            Text("将停用第三方桌面（Aerial 等）并启用被停用的原厂桌面候选，然后按主页键。第三方桌面数据保留，应用页点启用可切回。")
        }
        .alert("安装到电视？", isPresented: Binding(get: { pendingCatalog != nil }, set: { if !$0 { pendingCatalog = nil } })) {
            Button("取消", role: .cancel) { pendingCatalog = nil }
            Button("下载并安装") {
                if let (app, home) = pendingCatalog { vm.installCatalogApp(app, setHome: home) }
                pendingCatalog = nil
            }
        } message: {
            Text(pendingCatalog.map { "\($0.0.name) \($0.0.version)\($0.0.variantBadge.map { "（\($0)）" } ?? "")\n\($0.0.desc)\($0.0.variantNote.map { "\n\($0)" } ?? "")\n来源：原工具云端清单，下载后推送电视安装。\($0.1 ? "装完自动核对 HOME 入口并上屏下一步，默认桌面/守护请在电视上手动确认。" : "")" } ?? "")
        }
    }

    static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }

    func page<Content: View>(_ index: Int, @ViewBuilder content: () -> Content) -> some View {
        // 只渲染当前页（五页全保活是卡顿源）；切换只做轻量淡入+微位移
        Group {
            if tab == index {
                content()
                    .transition(reduceMotion ? .opacity
                                : .opacity.combined(with: .offset(y: 10)).combined(with: .scale(scale: 0.995)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15)
                   : .spring(response: 0.30, dampingFraction: 0.88), value: tab)
    }

    var brandLine: String {
        let brand = vm.deviceInfo.first(where: { $0.0 == "品牌" })?.1 ?? ""
        let model = vm.deviceInfo.first(where: { $0.0 == "型号" })?.1 ?? ""
        return [brand, model].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var header: some View {
        HStack(alignment: .center, spacing: 12) {
            IconBadge(symbol: "tv.fill", colors: [.blue, .purple], size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(brandLine.isEmpty ? "TV 桌面工具" : brandLine)
                    .font(.system(size: 20, weight: .bold)).tracking(-0.4).lineLimit(1)
                HStack(spacing: 6) {
                    BreathingDot(on: vm.isConnected)
                    Text(vm.status).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            Spacer()
            if vm.isBusy { ProgressView().tint(.cyan) }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 8)
    }

    var tabBar: some View {
        LiquidTabBar(tab: $tab) { i in
            if i == 2 && vm.catalog.isEmpty { vm.loadCatalog(channel: "desktop", title: "云端桌面") }
        }
    }

    @available(iOS 26.0, *)
    var nativeTabView: some View {
        TabView(selection: $tab) {
            Tab("连接", systemImage: "tv", value: 0) { tabPage { connectTab } }
            Tab("应用", systemImage: "square.grid.2x2.fill", value: 1) { tabPage { appsTab } }
            Tab("桌面", systemImage: "house.fill", value: 2) { tabPage { desktopTab } }
            Tab("遥控", systemImage: "appletvremote.gen4.fill", value: 3) { tabPage { remoteTab } }
            Tab("更多", systemImage: "ellipsis", value: 4) { tabPage { moreTab } }
        }
        .tint(.cyan)
        .onChange(of: tab) { _, i in
            if i == 2 && vm.catalog.isEmpty { vm.loadCatalog(channel: "desktop", title: "云端桌面") }
        }
    }

    func tabPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            header
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func panel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).glassPanel()
    }

    // MARK: 连接页
    var connectTab: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                deviceHero
                panel {
                    SectionHeader(title: "手动连接", subtitle: "同一 Wi-Fi · 电视已开网络调试（5555）")
                    GlassField(placeholder: "电视 IP，如 192.168.1.10", text: $vm.ipAddress, symbol: "network")
                    HStack(spacing: 12) {
                        if vm.isConnected {
                            PrimaryButton(title: "断开连接", symbol: "xmark.circle.fill", colors: [.red, .orange]) { vm.disconnect() }
                        } else {
                            PrimaryButton(title: "连接电视", symbol: "bolt.fill", disabled: vm.isBusy) { Self.dismissKeyboard(); vm.connect() }
                        }
                        GhostButton(title: vm.scanning ? "扫描中…" : "扫描找电视", symbol: "radar", disabled: vm.scanning) { vm.scanLAN() }
                    }
                    if vm.scanning {
                        RadarView()
                        Text("正在扫描局域网…已探 \(vm.scanProgress)/253")
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                            .frame(maxWidth: .infinity)
                    }
                    if !vm.scanMessage.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: vm.foundTVs.isEmpty ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(vm.foundTVs.isEmpty ? .orange : .green)
                            Text(vm.scanMessage).font(.caption).foregroundStyle(.white.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background((vm.foundTVs.isEmpty ? Color.orange : Color.green).opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke((vm.foundTVs.isEmpty ? Color.orange : Color.green).opacity(0.35), lineWidth: 0.8))
                    }
                    ForEach(vm.foundTVs, id: \.self) { ip in
                        Button { vm.connect(to: ip) } label: {
                            HStack(spacing: 12) {
                                IconBadge(symbol: "tv.fill", colors: [.teal, .green], size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ip).font(.system(size: 16, weight: .semibold, design: .monospaced))
                                    Text("开着 ADB · 点此连接").font(.caption).foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.4))
                            }
                            .padding(13)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.8))
                        }
                        .buttonStyle(LiquidPress())
                        .disabled(vm.isBusy)
                        .opacity(vm.isBusy ? 0.5 : 1)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    Text("路由器开了设备隔离/访客网络则连不上。仅无线调试 TLS 的电视暂连不了。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
                if !vm.deviceInfo.isEmpty {
                    panel {
                        HStack {
                            SectionHeader(title: "设备信息")
                            GhostButton(title: "刷新", symbol: "arrow.clockwise") { Task { await vm.loadDeviceInfo() } }
                        }
                        ForEach(vm.deviceInfo, id: \.0) { row in
                            HStack(alignment: .top) {
                                Text(row.0).foregroundStyle(.white.opacity(0.55))
                                Spacer()
                                Text(row.1).multilineTextAlignment(.trailing).fontWeight(.medium)
                            }
                            .font(.subheadline)
                            if row.0 != vm.deviceInfo.last?.0 { Divider().overlay(.white.opacity(0.08)) }
                        }
                    }
                }
                panel {
                    SectionHeader(title: "分品牌开 ADB", subtitle: "电视上先打开网络调试")
                    brandRow("小米 / Redmi", "设置→关于→连按产品型号进开发者模式→账号与安全→开 ADB 调试和安装未知应用", [.orange, .red])
                    brandRow("TCL / 雷鸟", "设置→关于→本机信息→遥控上下左右→更多里开 ADB；安装被拦可检查主页→设置→设备偏好设置→安全性和限制→未知来源（菜单依固件可能不同）", [.red, .pink])
                    brandRow("海信 / Vidda", "设置→关于→连按版本号开开发者模式→开 ADB；工厂菜单只改指定项", [.teal, .blue])
                    brandRow("创维 / 酷开", "设置→关于→连按版本号→开发者选项→开 ADB 调试", [.green, .teal])
                    brandRow("长虹", "设置→关于→连按版本号→开发者选项→开网络调试", [.orange, .yellow])
                    brandRow("华为 / 荣耀", "设置→关于→连按版本号→开发者选项→开 USB/网络调试", [.red, .orange])
                    brandRow("索尼 Bravia", "设置→设备偏好→关于→连按版本号→开发者选项→开 USB 调试", [.gray, .blue])
                    brandRow("三星 / LG", "Tizen/webOS 不是安卓系统，没有 ADB，本工具连不了", [.gray, .indigo])
                    brandRow("其他安卓电视", "设置→关于→连按内部版本号 7 次→开发者选项→USB/无线调试", [.indigo, .purple])
                }
                logCard
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 18)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: vm.foundTVs)
        }
    }

    func brandRow(_ name: String, _ desc: String, _ colors: [Color]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(symbol: "tv", colors: colors, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.bold())
                Text(desc).font(.caption).foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    var deviceHero: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.10, green: 0.25, blue: 0.65),
                                              Color(red: 0.35, green: 0.12, blue: 0.60),
                                              Color(red: 0.05, green: 0.45, blue: 0.55)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle().fill(.white.opacity(0.14)).frame(width: 230, height: 230).offset(x: 130, y: -90)
            Circle().fill(.cyan.opacity(0.25)).frame(width: 180, height: 180).offset(x: -120, y: 90)
            VStack(spacing: 10) {
                Image(systemName: vm.isConnected ? "tv.fill" : "tv.slash")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                Text(brandLine.isEmpty ? (vm.isConnected ? "电视已连接" : "还没连接电视") : brandLine)
                    .font(.system(size: 26, weight: .bold)).tracking(-0.5)
                HStack(spacing: 7) {
                    BreathingDot(on: vm.isConnected)
                    Text(vm.status).font(.subheadline).foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.vertical, 34).padding(.horizontal, 20)
        }
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).stroke(.white.opacity(0.28), lineWidth: 0.9))
        .shadow(color: .blue.opacity(0.35), radius: 24, y: 12)
    }

    var installProgressCard: some View {
        let pct = Int((min(max(vm.progress, 0), 1) * 100).rounded())
        let transferring = vm.installPhase.hasPrefix("正在传输") || vm.installPhase.hasPrefix("正在下载")
        let showTransferProgress = vm.progressTotalBytes > 0 && (transferring || vm.progress >= 1)
        let detail: String = {
            if showTransferProgress {
                return String(format: "已发送 %.1f MB / 总计 %.1f MB",
                              Double(vm.progressSentBytes) / 1_048_576,
                              Double(vm.progressTotalBytes) / 1_048_576)
            }
            if vm.installPhase.contains("检测") { return "只读取电视安装策略，不会修改电视设置" }
            if vm.installPhase.contains("等待电视") { return "可能需要在电视上用遥控器确认；完成后会自动检测结果" }
            if vm.installPhase.contains("安装器") || vm.installPhase.contains("等待你在电视") { return "正在请求电视显示系统安装器，安装权限仍由电视决定" }
            if vm.installPhase.contains("策略禁止") { return "电视拒绝了静默安装，不会绕过设置；将尝试系统安装器" }
            if vm.installPhase.contains("暂未检测") { return "请检查电视上是否有确认窗口；也可回到应用列表刷新" }
            return "电视处理中，等待系统返回实际结果"
        }()
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: transferring ? "arrow.up.doc" : (vm.progress >= 1 ? "checkmark.circle.fill" : "hourglass"))
                    .foregroundStyle(transferring ? Color.cyan : (vm.progress >= 1 ? Color.green : Color.orange))
                Text(vm.installPhase).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                if showTransferProgress {
                    Text("传输 \(pct)%").font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(.cyan)
                }
            }
            if showTransferProgress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.09))
                        Capsule().fill(LinearGradient(colors: [.cyan, .blue, .purple],
                                                      startPoint: .leading, endPoint: .trailing))
                            .frame(width: geo.size.width * min(max(vm.progress, 0), 1))
                            .overlay(alignment: .top) {
                                if vm.progress > 0.02 {
                                    Capsule().fill(.white.opacity(0.30)).frame(height: 2).padding(.horizontal, 4).padding(.top, 1.5)
                                }
                            }
                    }
                }
                .frame(height: 10)
                .animation(.easeOut(duration: 0.14), value: vm.progress)
            } else {
                ProgressView().progressViewStyle(.linear).tint(.cyan).frame(height: 10)
            }
            Text(detail).font(.caption).foregroundStyle(.white.opacity(0.62))
            if showTransferProgress && !transferring {
                Text("100% 仅表示文件已传完，不代表电视已安装成功")
                    .font(.caption2).foregroundStyle(.white.opacity(0.48))
            }
            if !vm.installError.isEmpty {
                Text(vm.installError).font(.caption).foregroundStyle(.orange)
            }
            if vm.isDownloading {
                Button("取消下载") { vm.cancelInstall() }
                    .font(.caption.weight(.semibold)).foregroundStyle(.red)
            }
        }
        .padding(14)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 0.8))
    }

    // MARK: 应用页
    var appsTab: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                PrimaryButton(title: "列出全部应用", symbol: "list.bullet", disabled: !vm.isConnected || vm.isBusy) { vm.loadPackages() }
                GhostButton(title: "选 APK 安装", symbol: "arrow.down.app.fill", disabled: !vm.isConnected || vm.isBusy) { showingFilePicker = true }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 4)
            if !vm.installPhase.isEmpty || !vm.installError.isEmpty { installProgressCard.padding(.horizontal, 16) }
            GlassField(placeholder: "搜索中文名 / 包名", text: $vm.searchText)
                .padding(.horizontal, 16)
            if vm.packages.isEmpty {
                emptyState(symbol: "square.grid.2x2", title: "还没有应用列表",
                           desc: vm.isConnected ? "点上方「列出全部应用」拉取电视里的包" : "先到连接页连上电视")
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 11) {
                        ForEach(vm.filteredPackages, id: \.self) { pkg in appRow(pkg) }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 18)
                }
            }
        }
    }

    func adviceColor(_ advice: String) -> Color {
        advice == "可删" ? .green : advice == "不要动" ? .red : .orange
    }

    func appRow(_ pkg: String) -> some View {
        let meta = PackageInfo.meta(for: pkg)
        let disabled = vm.disabledPackageSet.contains(pkg)
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(DS.hueGradient(pkg))
                        .frame(width: 50, height: 50)
                        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(.white.opacity(0.30), lineWidth: 0.7))
                    Text(String(meta.name.prefix(1))).font(.system(size: 21, weight: .bold)).foregroundStyle(.white)
                }
                .opacity(disabled ? 0.45 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(meta.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                        HStack(spacing: 4) {
                            Circle().fill(adviceColor(meta.advice)).frame(width: 7, height: 7)
                            Text(meta.advice).font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(adviceColor(meta.advice))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(adviceColor(meta.advice).opacity(0.16), in: Capsule())
                        if disabled {
                            Text("已停用").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(.white.opacity(0.09), in: Capsule())
                        }
                    }
                    Text(pkg).font(.system(.caption2, design: .monospaced)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                miniAction("打开", "play.fill", .cyan) { vm.packageAction(pkg, "launch") }
                miniAction("停用", "pause.circle.fill", .orange) { pendingAction = (pkg, "disable") }
                miniAction("启用", "checkmark.circle.fill", .green) { vm.packageAction(pkg, "enable") }
                miniAction("卸载", "trash.fill", .red) { pendingAction = (pkg, "uninstall") }
                miniAction("恢复", "arrow.uturn.backward.circle.fill", .purple) { vm.packageAction(pkg, "restore") }
            }
        }
        .padding(15)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 23, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 23, style: .continuous).stroke(.white.opacity(0.13), lineWidth: 0.75))
    }

    func miniAction(_ title: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(color.opacity(0.14), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.3), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
    }

    func emptyState(symbol: String, title: String, desc: String) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: symbol).font(.system(size: 52, weight: .light)).foregroundStyle(.white.opacity(0.35))
            Text(title).font(.title3.bold())
            Text(desc).font(.subheadline).foregroundStyle(.white.opacity(0.55))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 桌面页
    var desktopTab: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 16) {
                aerialHero
                HStack(spacing: 10) {
                    channelChip("云端桌面", "house.fill", "desktop", [.blue, .purple])
                    channelChip("云端应用", "square.grid.2x2.fill", "apps", [.orange, .pink])
                    channelChip("游戏厅", "gamecontroller.fill", "gamehall", [.green, .teal])
                }
                if !vm.installPhase.isEmpty || !vm.installError.isEmpty { installProgressCard }
                if !vm.desktopNextStep.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "list.number").foregroundStyle(.cyan)
                        Text(vm.desktopNextStep).font(.subheadline).foregroundStyle(.white.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { vm.desktopNextStep = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.45))
                        }.buttonStyle(.plain)
                    }
                    .padding(14)
                    .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.cyan.opacity(0.4), lineWidth: 0.9))
                }
                if vm.catalog.isEmpty {
                    emptyState(symbol: "cloud", title: "清单还没拉下来", desc: "点上方分类，从原工具云端拉取")
                        .frame(height: 220)
                } else {
                    ForEach(vm.catalog) { app in catalogCard(app) }
                }
                panel {
                    SectionHeader(title: "桌面维护", subtitle: "还原与实测")
                    HStack(spacing: 12) {
                        GhostButton(title: "查看桌面候选", symbol: "list.bullet.rectangle", disabled: !vm.isConnected) { vm.restoreAllDesktops() }
                        GhostButton(title: "主页键实测", symbol: "house", disabled: !vm.isConnected) { vm.homeKeyTest() }
                    }
                    Text("一键还原思路：对原厂桌面包在应用页点启用/恢复，再设回默认。删错系统包找不到原包时只能刷官方固件。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
                logCard
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 18)
        }
    }

    var aerialHero: some View {
        // 一键默认装标准版（有 HOME）；清单里只有守护版时才退到守护版
        let aerial = vm.catalog.first(where: { $0.package == "app.orchard.tv" && $0.isStandard })
            ?? vm.catalog.first(where: { $0.package == "app.orchard.tv" })
        return ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Color(red: 0.98, green: 0.55, blue: 0.25),
                                    Color(red: 0.85, green: 0.25, blue: 0.45),
                                    Color(red: 0.25, green: 0.15, blue: 0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(.yellow.opacity(0.55)).frame(width: 150, height: 150).offset(x: 120, y: -70)
            Circle().fill(.white.opacity(0.18)).frame(width: 260, height: 260).offset(x: -90, y: 110)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill").font(.caption)
                    Text("首选推荐 · 开源 MIT").font(.caption.bold())
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.28), in: Capsule())
                Text("Aerial 桌面").font(.system(size: 32, weight: .bold)).tracking(-0.6)
                Text("参照 tvOS 的干净桌面 · 无广告 · 航拍屏保 · 玻璃底板")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.88))
                Text(aerial?.isGuard == true
                     ? "清单里只有守护版：无 HOME，装完要在电视无障碍里开守护"
                     : "一键装标准版（有 HOME 入口，可设默认桌面）；守护版在下方清单，装不上再用")
                    .font(.caption).foregroundStyle(.white.opacity(0.85))
                PrimaryButton(title: aerial?.isGuard == true ? "一键安装守护版" : "一键装标准版并设为桌面", symbol: "sparkles",
                              colors: [.white.opacity(0.95), .white.opacity(0.75)],
                              disabled: !vm.isConnected || vm.isBusy || aerial == nil, darkText: true) {
                    if let aerial { pendingCatalog = (aerial, true) }
                }
                if aerial == nil {
                    Text("先点下方「云端桌面」拉清单，Aerial 出现后这里可一键装")
                        .font(.caption).foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(22)
        }
        .frame(height: 240)
        .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).stroke(.white.opacity(0.3), lineWidth: 0.9))
        .shadow(color: .orange.opacity(0.3), radius: 24, y: 12)
    }

    func channelChip(_ title: String, _ symbol: String, _ channel: String, _ colors: [Color]) -> some View {
        let active = vm.catalogTitle == title
        return Button { vm.loadCatalog(channel: channel, title: title) } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                Text(title).font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 15).padding(.vertical, 11)
            .background(active ? AnyShapeStyle(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                               : AnyShapeStyle(.white.opacity(0.08)), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(active ? 0.35 : 0.14), lineWidth: 0.8))
            .shadow(color: active ? colors.first?.opacity(0.5) ?? .clear : .clear, radius: 10, y: 5)
        }
        .buttonStyle(LiquidPress())
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: active)
    }

    func catalogCard(_ app: CatalogApp) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(DS.hueGradient(app.package.isEmpty ? app.name : app.package))
                    .frame(width: 58, height: 58)
                    .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(.white.opacity(0.3), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
                Text(String(app.name.prefix(1))).font(.system(size: 24, weight: .bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(app.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    if let badge = app.variantBadge {
                        Text(badge).font(.caption2.bold())
                            .foregroundStyle(app.isGuard ? Color.orange : Color.green)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background((app.isGuard ? Color.orange : Color.green).opacity(0.16), in: Capsule())
                    }
                    if !app.version.isEmpty {
                        Text(app.version).font(.caption2).foregroundStyle(.white.opacity(0.6))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.white.opacity(0.09), in: Capsule())
                    }
                }
                Text(app.desc.isEmpty ? app.package : app.desc)
                    .font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(2)
                if let note = app.variantNote {
                    Text(note).font(.caption2)
                        .foregroundStyle(app.isGuard ? Color.orange.opacity(0.9) : Color.green.opacity(0.9))
                        .lineLimit(2)
                }
            }
            Spacer()
            Button {
                pendingCatalog = (app, vm.catalogTitle == "云端桌面")
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(LinearGradient(colors: [.cyan, .blue], startPoint: .top, endPoint: .bottom))
            }
            .buttonStyle(LiquidPress())
            .disabled(!vm.isConnected || vm.isBusy)
            .opacity(vm.isConnected ? 1 : 0.4)
        }
        .padding(16)
        .glassPanel(24)
    }

    // MARK: 遥控页
    var remoteTab: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                panel {
                    SectionHeader(title: "遥控器", subtitle: vm.isConnected ? "按键直达电视" : "先连接电视才能用")
                    dpad.frame(maxWidth: .infinity).padding(.vertical, 6)
                    HStack(spacing: 10) {
                        remotePill("返回", "arrow.uturn.backward", 4)
                        remotePill("主页", "house.fill", 3)
                        remotePill("菜单", "line.3.horizontal", 82)
                    }
                    HStack(spacing: 10) {
                        remotePill("音量−", "speaker.minus.fill", 25)
                        remotePill("静音", "speaker.slash.fill", 164)
                        remotePill("音量+", "speaker.plus.fill", 24)
                    }
                    HStack(spacing: 10) {
                        remotePill("电源", "power", 26)
                        remotePill("信号源", "rectangle.on.rectangle", 178)
                        remotePill("设置", "gearshape.fill", 176)
                    }
                }
                panel {
                    SectionHeader(title: "电视截图", subtitle: "看看电视现在显示什么")
                    PrimaryButton(title: "截取电视画面", symbol: "camera.fill", colors: [.purple, .pink],
                                  disabled: !vm.isConnected || vm.isBusy) { vm.takeScreenshot() }
                    if let shot = vm.screenshot {
                        Image(uiImage: shot).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 0.8))
                            .shadow(color: .black.opacity(0.4), radius: 14, y: 8)
                            .transition(.scale(scale: 0.96).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.45, dampingFraction: 0.85), value: vm.screenshot != nil)
                panel {
                    SectionHeader(title: "文字 / 链接推送", subtitle: "手机打字，电视上屏")
                    GlassField(placeholder: "要发到电视的文字（搜索框先点出键盘）", text: $vm.pushText, symbol: "keyboard")
                    PrimaryButton(title: "发送文字到电视", symbol: "paperplane.fill", colors: [.teal, .green],
                                  disabled: !vm.isConnected || vm.pushText.isEmpty) { Self.dismissKeyboard(); vm.sendTextToTV() }
                    Text("英文直达；中文需电视装有 ADBKeyboard 输入法，否则可能不上字。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                    GlassField(placeholder: "链接，如 bilibili.com", text: $vm.pushLink, symbol: "link")
                    GhostButton(title: "在电视打开链接", symbol: "safari.fill",
                                disabled: !vm.isConnected || vm.pushLink.isEmpty) { Self.dismissKeyboard(); vm.openLinkOnTV() }
                }
                panel {
                    SectionHeader(title: "电视控制", subtitle: "息屏 · 亮度 · 音量 · 信号源 · 定时")
                    HStack(spacing: 10) {
                        remotePill("息屏", "moon.fill", 223)
                        remotePill("亮屏", "sun.max.fill", 224)
                        remotePill("信号源", "rectangle.on.rectangle", 178)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "sun.min.fill").foregroundStyle(.white.opacity(0.6))
                        Slider(value: $vm.brightness, in: 10...255, step: 5) { if !$0 { vm.setBrightness() } }
                            .tint(.orange).disabled(!vm.isConnected)
                        Image(systemName: "sun.max.fill").foregroundStyle(.orange)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill").foregroundStyle(.white.opacity(0.6))
                        Slider(value: $vm.volume, in: 0...30, step: 1) { if !$0 { vm.setVolume() } }
                            .tint(.cyan).disabled(!vm.isConnected)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.cyan)
                    }
                    HStack(spacing: 10) {
                        GhostButton(title: "30分钟后息屏", symbol: "timer", disabled: !vm.isConnected) { vm.sleepTimer(minutes: 30) }
                        GhostButton(title: "1小时后息屏", symbol: "timer", disabled: !vm.isConnected) { vm.sleepTimer(minutes: 60) }
                    }
                }
                logCard
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 18)
        }
    }

    var dpad: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color(red: 0.16, green: 0.17, blue: 0.24),
                                              Color(red: 0.05, green: 0.05, blue: 0.09)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 248, height: 248)
                .overlay(Circle().stroke(LinearGradient(colors: [.white.opacity(0.4), .white.opacity(0.05)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                .shadow(color: .black.opacity(0.55), radius: 24, y: 14)
            Circle().stroke(.white.opacity(0.07), lineWidth: 1).frame(width: 168, height: 168)
            dpadKey("chevron.up", 19, "上").offset(y: -86)
            dpadKey("chevron.down", 20, "下").offset(y: 86)
            dpadKey("chevron.left", 21, "左").offset(x: -86)
            dpadKey("chevron.right", 22, "右").offset(x: 86)
            Button { vm.keyEvent(23, "确认") } label: {
                Text("确认").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 92, height: 92)
                    .background(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 0.9))
                    .shadow(color: .blue.opacity(0.55), radius: 16, y: 7)
            }
            .buttonStyle(LiquidPress(cornerRadius: 46)).disabled(!vm.isConnected).opacity(vm.isConnected ? 1 : 0.45)
        }
        .frame(width: 260, height: 260)
    }

    func dpadKey(_ symbol: String, _ code: Int, _ name: String) -> some View {
        Button { vm.keyEvent(code, name) } label: {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 62, height: 62)
                .background(.white.opacity(0.09), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 0.8))
        }
        .buttonStyle(LiquidPress(cornerRadius: 31)).disabled(!vm.isConnected).opacity(vm.isConnected ? 1 : 0.45)
    }

    func remotePill(_ title: String, _ symbol: String, _ code: Int) -> some View {
        Button { vm.keyEvent(code, title) } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                Text(title).font(.system(size: 15, weight: .medium))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).padding(.vertical, 13)
            .opacity(vm.isConnected ? 1 : 0.45)
        }
        .glassPanel(19)
        .buttonStyle(LiquidPress(cornerRadius: 19)).disabled(!vm.isConnected)
    }

    // MARK: 更多页
    var moreTab: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                if !vm.installPhase.isEmpty || !vm.installError.isEmpty { installProgressCard }
                panel {
                    SectionHeader(title: "Shell 命令", subtitle: "高级玩家通道")
                    GlassField(placeholder: "如 getprop ro.product.model", text: $vm.command, symbol: "terminal.fill")
                    HStack(spacing: 10) {
                        PrimaryButton(title: "执行命令", symbol: "play.fill", colors: [.indigo, .blue],
                                      disabled: !vm.isConnected || vm.isBusy) { Self.dismissKeyboard(); vm.runCommand() }
                        GhostButton(title: "收藏", symbol: "star.fill",
                                    disabled: vm.command.trimmingCharacters(in: .whitespaces).isEmpty) { vm.addFavorite() }
                    }
                }
                panel {
                    SectionHeader(title: "维护")
                    HStack(spacing: 10) {
                        maintTile("清理缓存", "sparkles", [.teal, .green]) { vm.maintenance("trim") }
                        maintTile("电视设置", "gearshape.fill", [.gray, .indigo]) { vm.maintenance("settings") }
                        maintTile("重启电视", "arrow.clockwise.circle.fill", [.red, .orange]) { vm.maintenance("reboot") }
                    }
                    Text("用完关掉电视网络调试，避免同网他人连接。开机广告是固件播的，换桌面去不掉。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
                panel {
                    SectionHeader(title: "存储详情", subtitle: "分区占用一览")
                    PrimaryButton(title: "读取存储占用", symbol: "internaldrive.fill", colors: [.indigo, .purple],
                                  disabled: !vm.isConnected || vm.isBusy) { vm.loadStorage() }
                    ForEach(vm.storageRows, id: \.0) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(row.0).font(.subheadline.bold())
                                Spacer()
                                Text(row.2).font(.caption).foregroundStyle(.white.opacity(0.6))
                            }
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(.white.opacity(0.10)).frame(height: 10)
                                    Capsule().fill(LinearGradient(colors: row.1 > 0.85 ? [.red, .orange] : [.cyan, .blue],
                                                                   startPoint: .leading, endPoint: .trailing))
                                        .frame(width: max(10, g.size.width * row.1), height: 10)
                                }
                            }
                            .frame(height: 10)
                        }
                    }
                    GhostButton(title: "一键清理缓存", symbol: "sparkles", disabled: !vm.isConnected || vm.isBusy) { vm.maintenance("trim") }
                }
                panel {
                    SectionHeader(title: "批量清理 / 导出", subtitle: "广告预装一键停用，清单可分享")
                    HStack(spacing: 10) {
                        PrimaryButton(title: "批量停用可删预装", symbol: "wand.and.stars", colors: [.orange, .red],
                                      disabled: !vm.isConnected || vm.isBusy || vm.packages.isEmpty) { showBatchConfirm = true }
                        GhostButton(title: "导出应用清单", symbol: "square.and.arrow.up",
                                    disabled: vm.packages.isEmpty) { vm.makeExport() }
                    }
                    if let text = vm.exportText {
                        ShareLink(item: text) {
                            Label("分享清单（\(vm.packages.count) 个应用）", systemImage: "doc.text.fill")
                                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.cyan)
                        }
                    }
                    Text("先在应用页列出全部应用。批量只停用标为可删的，受保护包跳过，停用可恢复。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
                panel {
                    SectionHeader(title: "桌面还原", subtitle: "切回原厂桌面")
                    PrimaryButton(title: "一键还原原厂桌面", symbol: "arrow.uturn.backward.circle.fill",
                                  colors: [.purple, .indigo],
                                  disabled: !vm.isConnected || vm.isBusy) { showRestoreConfirm = true }
                }
                panel {
                    SectionHeader(title: "快捷命令库", subtitle: "收藏常用命令，一键执行")
                    if vm.favorites.isEmpty {
                        Text("在上方 Shell 命令里填好命令，点收藏加入这里。")
                            .font(.caption).foregroundStyle(.white.opacity(0.5))
                    }
                    ForEach(vm.favorites, id: \.self) { cmd in
                        HStack(spacing: 10) {
                            Button { vm.shellLogged(cmd) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "play.circle.fill").foregroundStyle(.cyan)
                                    Text(cmd).font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.white).lineLimit(1)
                                }
                            }
                            .buttonStyle(LiquidPress()).disabled(!vm.isConnected)
                            Spacer()
                            Button { vm.removeFavorite(cmd) } label: {
                                Image(systemName: "trash").foregroundStyle(.red.opacity(0.8))
                            }
                        }
                        .padding(11)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    }
                }
                panel {
                    SectionHeader(title: "赞赏支持", subtitle: "这个工具帮到你的话，请作者喝杯咖啡")
                    Button { showingAppreciation = true } label: {
                        HStack(spacing: 12) {
                            IconBadge(symbol: "heart.fill", colors: [.pink, .orange], size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("打开赞赏码").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                                Text("微信扫一扫 · 金额随意 · 谢谢你").font(.caption).foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.4))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(LiquidPress())
                }
                panel {
                    SectionHeader(title: "关于")
                    HStack(spacing: 12) {
                        IconBadge(symbol: "tv.fill", colors: [.blue, .purple], size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("TV桌面工具 iOS版").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                            Text("版本 3.5.0 · 开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                    }
                    Text("tvOS 影院风界面 · 液态玻璃 · 极光底色 · 悬浮胶囊标签栏 · 局域网扫描 · 设备识别 · 371 条预装包中文对照与删除建议 · 云端桌面/应用/游戏厅 · 一键换 Aerial 桌面 · 圆形遥控盘 · 电视截图。Aerial 为开源 MIT 项目，借鉴设计不复制代码。云端清单来源为原工具接口。")
                        .font(.caption).foregroundStyle(.white.opacity(0.55))
                }
                logCard
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 18)
        }
    }

    func maintTile(_ title: String, _ symbol: String, _ colors: [Color], action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 9) {
                IconBadge(symbol: symbol, colors: colors, size: 44)
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
            .opacity(vm.isConnected && !vm.isBusy ? 1 : 0.45)
        }
        .glassPanel(21)
        .buttonStyle(LiquidPress())
        .disabled(!vm.isConnected || vm.isBusy)
    }

    var logCard: some View {
        LogCardView(store: vm.logStore)
    }
}

struct LogCardView: View {
    @ObservedObject var store: LogStore
    @State private var followsBottom = true

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionHeader(title: "日志")
                    Spacer()
                    if !followsBottom {
                        GhostButton(title: "回到底部", symbol: "arrow.down.to.line") {
                            followsBottom = true
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("logBottom", anchor: .bottom) }
                        }
                    }
                    if !store.text.isEmpty {
                        GhostButton(title: "清空", symbol: "trash") { store.clear() }
                    }
                }
                ScrollView {
                    Text(store.text.isEmpty ? "（暂无）" : store.text)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("logBottom")
                }
                .frame(maxHeight: 220)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 28
                } action: { _, atBottom in
                    followsBottom = atBottom
                }
                .onChange(of: store.text) { _, _ in
                    guard followsBottom else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo("logBottom", anchor: .bottom)
                    }
                }
                .onAppear { proxy.scrollTo("logBottom", anchor: .bottom) }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).glassPanel()
        }
    }
}

// MARK: - 赞赏页
struct AppreciationView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false

    var body: some View {
        ZStack {
            AuroraBackground()
            VStack(spacing: 20) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                Spacer()
                Image(systemName: "heart.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(LinearGradient(colors: [.pink, .orange],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                Text("谢谢你的支持")
                    .font(.system(size: 26, weight: .bold)).tracking(-0.4).foregroundStyle(.white)
                Text("这个工具是免费做的，帮到你的话\n扫码请作者喝杯咖啡，金额随意。")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                Image("Appreciation")
                    .resizable().scaledToFit()
                    .frame(maxWidth: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(.white.opacity(0.18), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
                Text("微信扫一扫赞赏")
                    .font(.caption).foregroundStyle(.white.opacity(0.5))
                Button {
                    if let img = UIImage(named: "Appreciation") {
                        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                        saved = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                } label: {
                    Label(saved ? "已保存到相册" : "保存赞赏码到相册",
                          systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 26).padding(.vertical, 14)
                        .background(LinearGradient(colors: [.pink, .orange],
                                                   startPoint: .leading, endPoint: .trailing),
                                    in: Capsule())
                        .shadow(color: .pink.opacity(0.45), radius: 14, y: 6)
                }
                .buttonStyle(LiquidPress())
                Spacer()
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .preferredColorScheme(.dark)
    }
}

/// 开机启动弧线展开：一条光弧画出圆环、图标浮现后淡出，约 1.1 秒，点按可跳过。
struct LaunchArcView: View {
    let reduceMotion: Bool
    var onDone: () -> Void
    @State private var trim: CGFloat = 0
    @State private var shown = false
    var body: some View {
        ZStack {
            AuroraBackground()
            VStack(spacing: 18) {
                ZStack {
                    Circle().stroke(.white.opacity(0.10), lineWidth: 3).frame(width: 132, height: 132)
                    Circle()
                        .trim(from: 0, to: trim)
                        .stroke(LinearGradient(colors: [.cyan, .blue, .purple],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .frame(width: 132, height: 132)
                        .rotationEffect(.degrees(-90))
                        .shadow(color: .blue.opacity(0.6), radius: 10)
                    Image(systemName: "tv.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .scaleEffect(shown ? 1 : 0.7).opacity(shown ? 1 : 0)
                }
                Text("TV 桌面工具").font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                    .opacity(shown ? 1 : 0).offset(y: shown ? 0 : 8)
                Text("开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.55))
                    .opacity(shown ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onDone() }
        .onAppear {
            if reduceMotion {
                shown = true; trim = 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { onDone() }
            } else {
                withAnimation(.easeOut(duration: 0.72)) { trim = 1 }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82).delay(0.20)) { shown = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                    withAnimation(.easeOut(duration: 0.3)) { onDone() }
                }
            }
        }
    }
}

struct BreathingDot: View {
    let on: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle().fill(on ? Color.green.opacity(0.18) : Color.clear)
                .frame(width: 18, height: 18)
            Circle().fill(on ? Color.green : Color.white.opacity(0.3))
                .frame(width: 9, height: 9)
                .shadow(color: on ? .green.opacity(0.55) : .clear, radius: 3)
        }
        .frame(width: 18, height: 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: on)
    }
}

struct RadarView: View {
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            // 静态圈用 Canvas 一次画完，不参与每帧重绘
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                for i in 1...3 {
                    let r = CGFloat(i) * 26
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    ctx.stroke(Path(ellipseIn: rect),
                               with: .color(.cyan.opacity(0.35 - Double(i) * 0.08)), lineWidth: 1)
                }
                let dot = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
                ctx.fill(Path(ellipseIn: dot), with: .color(.cyan))
            }
            // 扫掠只做旋转变换（GPU 合成），无阴影无模糊，不抢主线程
            Capsule().fill(LinearGradient(colors: [.cyan.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing))
                .frame(width: 78, height: 3)
                .offset(x: 39)
                .rotationEffect(.degrees(sweep ? 360 : 0))
        }
        .frame(height: 170)
        .frame(maxWidth: .infinity)
        .onAppear { if !reduceMotion { withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) { sweep = true } } }
    }
}
