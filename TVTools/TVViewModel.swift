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
    @Published var adBackup: [String:Int] = [:]
    @Published var adStatus = ""
    @Published var updateNote = ""
    @Published var blocked = Set<String>()
    @Published var pmBlocked = false
    var feed: UpdateFeed?
    var resumeHost: String?
    func resumeConnection() {
        guard let host = resumeHost, !isBusy, host == ipAddress else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                _ = try await client.shell("echo tvtools")
                guard resumeHost == host, client.connectedHost == host else { return }
                resumeHost = host
                isConnected = true
                status = "已连接 \(host):5555"
            } catch { appendLog("恢复连接失败，请检查电视授权。") }
        }
    }
    func checkUpdates() async {
        updateNote = "正在检查…"
        do {
            let (data, response) = try await URLSession.shared.data(from: UpdateFeed.endpoint)
            guard response.url == UpdateFeed.endpoint, (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let next = try UpdateFeed.decode(data, minimum: feed?.revision ?? 0)
            feed = next
            if let current = AppVersion.build {
                if next.build > current {
                    updateNote = "可用版本 \(next.version)（\(next.build)） · \(next.notes)"
                } else if next.build == current {
                    updateNote = "已是更新源最新版本 \(next.version)（\(next.build)）"
                } else {
                    updateNote = "本机 \(AppVersion.version)（\(current)）比更新源 \(next.version)（\(next.build)）新"
                }
            } else {
                updateNote = "本机版本信息无法读取；更新源版本 \(next.version)（\(next.build)）"
            }
            loadCatalog(channel: "desktop", title: "云端桌面")
        } catch { updateNote = "更新源暂不可用，仍可使用内置桌面。" }
    }
    let logStore = LogStore()
    /// 电视安卓 SDK 版本，命令方案按版本选（老固件没有新命令）
    var sdkInt = 0
    /// 识别到的品牌大类，用于兼容提示
    @Published var brandKind = "" 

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
        resumeHost = nil; adBackup = [:]; adStatus = ""; pmBlocked = false; blocked = []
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
                resumeHost = host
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
        resumeHost = nil; adBackup = [:]; adStatus = ""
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
    func fileImportFailed(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError { return }
        installError = "无法读取选中的文件：\(error.localizedDescription)。请在「文件」App 先下载到本机后重选。"
        appendLog("本地文件选择失败：\(error.localizedDescription)")
    }
    func installAPK(url: URL, setHomePackage: String? = nil, folder: URL? = nil) {
        guard !isBusy else { installError = "已有任务正在进行，请等待完成。"; return }
        guard isConnected, let host = client.connectedHost else {
            installError = "电视未连接。请重新连接后手动选择 APK。"
            return
        }
        isBusy = true
        clearTransferProgress()
        installError = ""
        desktopNextStep = ""
        installPhase = "正在读取并校验本地 APK…"
        let fileName = UUID().uuidString + ".apk"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        let remotePath = "/data/local/tmp/\(fileName)"
        appendLog("开始读取本地 APK；通过结构校验后才会传输")
        Task {
            defer {
                try? FileManager.default.removeItem(at: tempURL)
                isBusy = false
                clearTransferProgress()
            }
            do {
                // Hold security scope during background file provider access only.
                try await Task.detached(priority: .userInitiated) {
                    try APKImport.stage(url, to: tempURL, folder: folder)
                }.value
            } catch {
                installError = "未向电视传输：\(error.localizedDescription)"
                appendLog("本地 APK 未通过读取/校验：\(error.localizedDescription)")
                return
            }
            guard isConnected, client.connectedHost == host else {
                installError = "校验完成，但电视连接已变化。未传输，请重新连接后手动选择 APK。"
                return
            }
            appendLog("本地 APK 结构校验通过；由电视系统最终确认安装")
            installPhase = "校验通过，准备传输…"
            do {
                try await pushAndInstall(tempURL: tempURL, remotePath: remotePath, setHomePackage: setHomePackage)
            } catch {
                installError = "安装未完成：\(error.localizedDescription)"
                appendLog("安装失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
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
    func topActivity() async -> String {
        let out = (try? await client.shell("dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|mResumedActivity' | head -2")) ?? ""
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func pushAndInstall(tempURL: URL, remotePath: String, setHomePackage: String?, expectedPackage: String? = nil) async throws {
        let key = expectedPackage ?? "local"
        guard !pmBlocked, !blocked.contains(key), let host = client.connectedHost else {
            throw DeliveryError("当前连接无法直装，请检查电视设置。")
        }
        let policy = await detectInstallPolicy()
        guard policy.pmAllowed else {
            pmBlocked = true
            throw DeliveryError("电视禁止直装。请在电视设置中核实安装权限，再重新连接。")
        }
        guard client.connectedHost == host else { throw ADBError.notConnected }
        let n = try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard n > 0, n <= 512 * 1048576 else { throw DeliveryError("安装包大小无效") }
        beginTransfer(totalBytes: Int64(n), label: "正在传输…")
        let generation = progressGeneration
        let report: (Int64,Int64) -> Void = { [weak self] a,b in
            Task { @MainActor in self?.updateProgress(sentBytes: a, totalBytes: b, generation: generation) }
        }
        let reply: String
        if sdkInt >= 21 {
            reply = try await client.sessionInstall(localURL: tempURL, progress: report) {
                guard self.client.connectedHost == host else { throw ADBError.notConnected }
                self.installPhase = "安装请求已提交，等待电视确认"
            }
        } else {
            let path = "/data/local/tmp/tvtools-\(UUID().uuidString).apk"
            try await client.pushFile(localURL: tempURL, remotePath: path, progress: report)
            guard await client.checkAPK(path, expected: Int64(n), digest: nil) == .verified,
                  client.connectedHost == host else { throw DeliveryError("电视未确认文件，已停止。") }
            reply = try await client.shellOnce("pm install -r \(path)", timeout: 120)
            _ = try? await client.shellOnce("rm -f \(path)")
        }
        appendLog("安装回执 \(reply.prefix(480))")
        if DeliveryPolicy.denied(reply) { pmBlocked = true }
        if reply.lowercased().contains("disable install launcher app not signature by tcl") {
            blocked.insert(key)
            throw DeliveryError("TCL 拒绝了此桌面的签名。已停止重复提交，原厂桌面保持不变。")
        }
        guard DeliveryPolicy.succeeded(reply) else {
            throw DeliveryError("未确认安装，不自动重试。\(reply.prefix(220))")
        }
        if let pkg = setHomePackage { await setupDesktop(package: pkg) }
        else { desktopNextStep = "电视返回安装成功，请在应用列表查看。" }
    }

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
        } else {
            desktopNextStep = "未检测到可用 HOME 入口。守护版不提供标准主页，请保留原厂桌面。"
        }
        await loadDeviceInfo()
    }
    var sources: [StoreItem] {
        var items = StoreItem.items.map { item in
            item.package.hasPrefix("app.orchard.tv") ? item : (feed?.apply(item) ?? item)
        }
        if let guardItem = APKSource.guardEdition { items.insert(guardItem, at: 1) }
        return items
    }
    func loadCatalog(channel: String, title: String) {
        catalogTitle = title
        catalog = sources.filter { $0.desktop == (channel == "desktop") }.map {
            CatalogApp(catalogID: $0.url, name: $0.name, package: $0.package, version: $0.version, url: $0.url, desc: $0.info)
        }
    }
    func installCatalogApp(_ app: CatalogApp, setHome: Bool) {
        guard !isBusy else { installError = "已有任务在进行，等它完成或先取消。"; return }
        guard isConnected, !pmBlocked, !blocked.contains(app.url),
              let item = sources.first(where: { $0.url == app.url && $0.package == app.package }),
              item.supports(sdkInt) else { installError = "请检查电视连接、版本兼容性和安装限制。"; return }
        isBusy = true
        installError = ""
        desktopNextStep = ""
        installPhase = "正在下载 \(app.name)…"
        appendLog("下载 \(app.name) …")
        installTask = Task {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(app.package).apk")
            do {
                guard let url = URL(string: app.url) else { throw URLError(.badURL) }
                if let name = APKSource.resource(item.package, hash: item.hash, bytes: item.bytes),
                   let file = Bundle.main.url(forResource: name, withExtension: "apk") {
                    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
                    guard bytes.count == item.bytes, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == item.hash else { throw DeliveryError("内置包校验失败") }
                    appendLog("已验证内置包 \(name)")
                    try await pushAndInstall(tempURL: file, remotePath: "", setHomePackage: item.package, expectedPackage: item.url)
                    isBusy = false; clearTransferProgress()
                    return
                }
                progressGeneration += 1
                let token = progressGeneration
                let dl = APKDownloader(); downloader = dl; isDownloading = true
                dl.onProgress = { [weak self] written, expected in
                    Task { @MainActor in
                        guard let self, self.isDownloading, self.progressGeneration == token else { return }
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
                try Task.checkCancellation()
                guard data.count == item.bytes, sha == item.hash else { throw DeliveryError("APK 大小或 SHA-256 不匹配") }
                try data.write(to: tempURL, options: .atomic)
                appendLog("下载完成并校验：\(data.count) 字节，SHA-256 \(sha.prefix(16))…，开始传输到电视")
                installPhase = "下载完成，准备传输…"
                progress = 0; progressSentBytes = 0; progressTotalBytes = 0
                try await pushAndInstall(tempURL: tempURL, remotePath: "/data/local/tmp/\(app.package).apk",
                                         setHomePackage: setHome ? app.package : nil,
                                         expectedPackage: item.url)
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
    static func isProtectedPackage(_ pkg: String) -> Bool {
        pkg == "android" || pkg == "com.spocky.projengmenu" || pkg == TVDesktopRelease.package || PackageInfo.meta(for: pkg).advice == "不要动" ||
        ["systemui", "settings", "packageinstaller", "launcher", "desktop", "home", "inputmethod", "permissioncontroller", "orchard.tv"].contains {
            pkg.lowercased().contains($0)
        }
    }

    var batchCandidates: [String] {
        packages.filter { pkg in
            AdReview.known.contains(pkg) && !disabledPackageSet.contains(pkg) &&
            !Self.isProtectedPackage(pkg)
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
            defer { isBusy = false }
            let desktopReport = await DesktopService.inspect { try await self.client.shellOnce($0) }
            let report = desktopReport
            guard report.canChangeApps, let system = report.systemPackages,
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
                disabledPackages = try await client.shellOnce("pm list packages -d").split(separator: "\n").map { String($0.dropFirst(8)) }; disabledPackageSet = Set(disabledPackages)
                adStatus = "已核实\(restore ? "恢复" : "停用") \(completed)/\(requested.count) 项。其余未操作或未确认。"
            } catch {
                adStatus = "操作中断，已核实 \(completed) 项。请检查应用列表，未自动重试。"
                appendLog(error.localizedDescription)
            }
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
        // 由任务统一清理后释放忙状态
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


struct DeliveryError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
