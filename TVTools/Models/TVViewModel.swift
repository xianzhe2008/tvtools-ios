import SwiftUI
import UIKit
import Network
import CryptoKit

@MainActor
final class TVViewModel: ObservableObject {
    @Published var ipAddress = UserDefaults.standard.string(forKey: "tv_ip") ?? ""
    @Published var checkingUpdates = false
    @Published var updateNote = "可手动检查"
    @Published var displayNote = ""
    @Published var feed: UpdateFeed? = UserDefaults.standard.data(forKey: TVViewModel.feedKey).flatMap { try? UpdateFeed.decode($0) }
    @Published var status = "未连接"
    @Published var isConnected = false
    var sessionHost: String?
    var needsResume = false
    var resumeTask: Task<Void, Never>?
    var backgroundTime: UIBackgroundTaskIdentifier = .invalid
    @Published var isBusy = false {
        didSet { if !isBusy { finishBackgroundTime() } }
    }
    @Published var command = ""
    @Published var packages: [String] = []
    @Published var disabledPackages: [String] = []
    @Published var disabledPackageSet: Set<String> = []
    @Published var adBackup: [String: Int] = [:]
    @Published var adStatus = ""
    @Published var searchText = ""
    // These are iPhone-only shortcut settings, never TV package changes.
    @Published var shortcutPackages: [String] = UserDefaults.standard.stringArray(forKey: "tv_quick_apps") ?? []
    @Published var hiddenShortcuts: [String] = UserDefaults.standard.stringArray(forKey: "tv_hidden_quick_apps") ?? []
    var visibleShortcuts: [String] {
        shortcutPackages.filter { packages.contains($0) && !hiddenShortcuts.contains($0) }
    }
    func toggleShortcut(_ pkg: String) {
        guard AndroidIdentifier.validPackage(pkg) else { return }
        if shortcutPackages.contains(pkg) { shortcutPackages.removeAll { $0 == pkg }; hiddenShortcuts.removeAll { $0 == pkg } }
        else { shortcutPackages.append(pkg) }
        persistShortcuts()
    }
    func hideShortcut(_ pkg: String, hidden: Bool) {
        guard shortcutPackages.contains(pkg) else { return }
        hiddenShortcuts.removeAll { $0 == pkg }
        if hidden { hiddenShortcuts.append(pkg) }
        persistShortcuts()
    }
    private func persistShortcuts() {
        UserDefaults.standard.set(shortcutPackages, forKey: "tv_quick_apps")
        UserDefaults.standard.set(hiddenShortcuts, forKey: "tv_hidden_quick_apps")
    }
    @Published var deviceInfo: [(String, String)] = []
    @Published var foundTVs: [String] = []
    @Published var scanning = false
    @Published var scanMessage = ""
    @Published var scanProgress = 0
    @Published var catalog: [CatalogApp] = []
    @Published var catalogLoading = false
    @Published var catalogNotice = ""
    @Published var receipt = ""
    @Published var savedPath = ""
    @Published var savedPackage: String?
    @Published var shareAPK: URL?
    @Published var settingsNote = ""
    @Published var sendingSettings = false
    @Published var deniedInSession = false
    @Published var hasRequestedInstaller = false
    var savedDigest: String?
    var savedLength: Int64 = 0
    var previousInstall: String?
    var deliveryHost: String?
    var deliveryBanner = ""
    var installSubmitted = false
    var pendingDelivery: Bool { deliveryHost != nil && (!savedPath.isEmpty || installSubmitted) }
    var savedIsDesktop = false
    var scanTask: Task<Void, Never>?
    @Published var catalogTitle = ""
    @Published var screenshot: UIImage?
    @Published var progress: Double = 0
    @Published var installPhase = ""
    @Published var progressSentBytes: Int64 = 0
    @Published var progressTotalBytes: Int64 = 0
    @Published var installError = ""
    /// 安装成功后自动核对 HOME 的下一步（上屏常驻卡，不只写日志）
    @Published var desktopNextStep = ""
    @Published var aerialVersion = ""
    @Published var desktopReport: DesktopReport?
    @Published var desktopStatus = ""
    var installTask: Task<Void, Never>?
    var downloader: APKDownloader?
    @Published var isDownloading = false
    var progressGeneration = 0
    var lastProgressUI = Date.distantPast
    @Published var pushText = ""
    @Published var pushLink = ""
    @Published var brightness: Double = 160
    @Published var volume: Double = 10
    @Published var storageRows: [(String, Double, String)] = []
    @Published var exportText: String? = nil
    @Published var favorites: [String] = UserDefaults.standard.stringArray(forKey: "fav_cmds") ?? []
    var pendingKeys: [(Int, String)] = []
    var keyDraining = false
    var writableDir: String?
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
                guard connected == self.client.isConnected else { return }
                self.syncConnection()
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

    func syncConnection() {
        if let host = client.connectedHost {
            isConnected = true
            status = "已连接 \(host):5555"
        } else {
            isConnected = false
            desktopReport = nil
            pendingKeys = []
            if status.hasPrefix("已连接") { status = "连接已断开，请重新连接" }
        }
    }

    func connect(to hostInput: String? = nil) {
        CrashLog.write("点连接按钮 hostInput=\(hostInput ?? "(手动IP)") ip框=\(ipAddress) isBusy=\(isBusy)")
        guard !isBusy, !keyDraining, !sendingSettings else { appendLog("正在连接中，别重复点，等日志出结果"); return }
        let host = (hostInput ?? ipAddress).trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { appendLog("先填电视 IP，或点扫描找电视"); return }
        stopScan()
        if sessionHost != host { sessionHost = nil; needsResume = false; resumeTask?.cancel() }
        adBackup = [:]; adStatus = ""
        let resumeDelivery = pendingDelivery && deliveryHost == host
        if !resumeDelivery { resetDelivery(); deniedInSession = false }
        settingsNote = ""; displayNote = ""
        isConnected = false
        ipAddress = host
        UserDefaults.standard.set(host, forKey: "tv_ip")
        // 切电视清旧状态：上一台的应用列表/可写目录/SDK 不能串到新电视上
        packages = []; disabledPackages = []; disabledPackageSet = []; deviceInfo = []; storageRows = []
        screenshot = nil; writableDir = nil; sdkInt = 0; brandKind = ""
        aerialVersion = ""; desktopReport = nil; desktopStatus = ""; desktopNextStep = ""; pendingKeys = []
        appendLog("点连接 \(host):5555，开始…")
        isBusy = true
        status = "连接中…电视弹授权框就用遥控器点允许"
        CrashLog.write("状态已更新 isBusy=true status=连接中，启动连接 Task")
        Task {
            CrashLog.write("连接 Task 已启动")
            do {
                try await client.connect(host: host)
                CrashLog.write("client.connect 返回成功，准备更新 UI 已连接状态")
                syncConnection()
                guard isConnected else { throw ADBError.notConnected }
                sessionHost = host
                if resumeDelivery && client.deviceBanner != deliveryBanner {
                    resetDelivery()
                    deniedInSession = false
                    appendLog("电视标识变化，已清除旧安装记录")
                }
                appendLog("连接成功 \(client.deviceBanner)")
                CrashLog.write("UI 已更新为已连接，0.5秒后拉取设备信息")
                try? await Task.sleep(nanoseconds: 500_000_000)
                await loadDeviceInfo()
                if pendingDelivery && client.isConnected { await readDeliveryResult() }
                syncConnection()
                CrashLog.write("设备信息加载完成")
            } catch {
                isConnected = false; status = "连接失败"
                appendLog("连接失败: \(error.localizedDescription)\n下一步：\(failureAdvice(error))")
            }
            isBusy = false
        }
    }
    func disconnect() {
        guard !isBusy, !keyDraining, !sendingSettings else { appendLog("请等当前操作完成再断开"); return }
        sessionHost = nil; needsResume = false; resumeTask?.cancel()
        adBackup = [:]; adStatus = ""
        client.disconnect(); resetDelivery(); displayNote = ""; settingsNote = ""; isConnected = false; status = "未连接"
        aerialVersion = ""; desktopReport = nil; desktopStatus = ""; pendingKeys = []
        appendLog("已断开。用完记得在电视上关网络调试。")
    }
    func refreshDeviceInfo() {
        guard !isBusy, isConnected else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            await loadDeviceInfo()
        }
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
            for line in DesktopParser.lines(all) {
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
        deviceInfo = rows
        await inspectDesktops()
        if let home = desktopReport?.current { rows.append(("当前桌面", home.id)) }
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
        if t.contains("xiaomi") || t.contains("redmi") || t.contains("mitv") || t.contains("小米") || t.contains("红米") { return "小米/Redmi" }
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
        case "小米/Redmi": return "先传输并校验 APK，再请求安装。请留意电视上的确认框，保留原厂桌面。"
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
    func stopScan() {
        guard scanning else { return }
        scanTask?.cancel()
        scanning = false
        scanMessage = "已停止搜索"
    }

    func scanLAN() {
        guard !scanning else { return }
        scanning = true; foundTVs = []; scanMessage = ""; scanProgress = 0
        appendLog("扫描局域网电视（5555 端口）…")
        scanTask = Task {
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
                guard !Task.isCancelled else { return }
                if batchStart % 32 == 0 || batchStart + 16 >= hosts.count {
                    scanProgress = min(batchStart + 16, hosts.count)
                }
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
        guard isConnected, !busy || !isBusy else { return }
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
    // MARK: v3.3 丰富化
    func shellQuote(_ t: String) -> String { "'" + t.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
