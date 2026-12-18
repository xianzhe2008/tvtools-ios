import SwiftUI
import UniformTypeIdentifiers
import Network

// MARK: - Liquid Glass 辅助（iOS 26+ 真玻璃，低版本材质回退）
struct GlassCard: ViewModifier {
    var radius: CGFloat = 22
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius))
                .overlay(RoundedRectangle(cornerRadius: radius).stroke(.white.opacity(0.18), lineWidth: 1))
        }
    }
}
extension View { func glassCard(_ r: CGFloat = 22) -> some View { modifier(GlassCard(radius: r)) } }

@MainActor
final class TVViewModel: ObservableObject {
    @Published var ipAddress = UserDefaults.standard.string(forKey: "tv_ip") ?? ""
    @Published var status = "未连接"
    @Published var isConnected = false
    @Published var isBusy = false
    @Published var log = ""
    @Published var command = ""
    @Published var packages: [String] = []
    @Published var disabledPackages: [String] = []
    @Published var searchText = ""
    @Published var deviceInfo: [(String, String)] = []
    @Published var foundTVs: [String] = []
    @Published var scanning = false
    @Published var catalog: [CatalogApp] = []
    @Published var catalogTitle = ""
    @Published var screenshot: UIImage?
    @Published var progress: Double = 0
    let client = ADBClient()
    static let cloudBase = "https://tvdesktop-tools.app.workbuddy.host/"
    static let shareCode = "AYDOJGBW5N"

    var filteredPackages: [String] {
        if searchText.isEmpty { return packages }
        return packages.filter { $0.localizedCaseInsensitiveContains(searchText) || PackageInfo.meta(for: $0).name.contains(searchText) }
    }
    func appendLog(_ text: String) { log += text.hasSuffix("\n") ? text : text + "\n" }

    func connect(to hostInput: String? = nil) {
        let host = (hostInput ?? ipAddress).trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { appendLog("先填电视 IP，或点扫描找电视"); return }
        ipAddress = host
        UserDefaults.standard.set(host, forKey: "tv_ip")
        isBusy = true
        status = "连接中…电视弹授权框就用遥控器点允许"
        Task {
            do {
                try await client.connect(host: host)
                isConnected = true
                status = "已连接 \(host):5555"
                appendLog("连接成功 \(client.deviceBanner)")
                await loadDeviceInfo()
            } catch {
                isConnected = false; status = "连接失败"
                appendLog("连接失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }
    func disconnect() {
        client.disconnect(); isConnected = false; status = "未连接"
        appendLog("已断开。用完记得在电视上关网络调试。")
    }
    func loadDeviceInfo() async {
        let props = [("品牌","ro.product.brand"),("型号","ro.product.model"),("设备","ro.product.device"),
                     ("Android","ro.build.version.release"),("SDK","ro.build.version.sdk"),
                     ("固件","ro.build.display.id"),("CPU","ro.product.cpu.abi")]
        var rows: [(String,String)] = []
        for (label, key) in props {
            if let v = try? await client.shell("getprop \(key)") {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { rows.append((label, t)) }
            }
        }
        if let home = try? await client.shell("cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME") {
            rows.append(("当前桌面", home.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let df = try? await client.shell("df -h /data | tail -1") {
            rows.append(("存储", df.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        deviceInfo = rows
    }
    // 局域网扫描 5555
    func scanLAN() {
        scanning = true; foundTVs = []
        appendLog("扫描局域网电视（5555 端口）…")
        Task {
            guard let local = Self.localIP() else {
                appendLog("拿不到手机局域网 IP，先连 Wi-Fi"); scanning = false; return
            }
            let prefix = local.split(separator: ".").prefix(3).joined(separator: ".")
            appendLog("本机 \(local)，扫描 \(prefix).1-254")
            var found: [String] = []
            await withTaskGroup(of: String?.self) { group in
                for i in 1...254 {
                    let host = "\(prefix).\(i)"
                    if host == local { continue }
                    group.addTask { await Self.probe(host) ? host : nil }
                }
                for await r in group { if let r { found.append(r) } }
            }
            foundTVs = found.sorted()
            appendLog(found.isEmpty ? "没扫到开着 ADB 的电视：确认电视已开网络调试、同一 Wi-Fi、路由器没开设备隔离" : "扫到: \(foundTVs.joined(separator: ", "))")
            scanning = false
        }
    }
    static func localIP() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let name = String(cString: p.pointee.ifa_name)
            if name == "en0", p.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(p.pointee.ifa_addr, socklen_t(p.pointee.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                addr = String(cString: host)
            }
            ptr = p.pointee.ifa_next
        }
        return addr
    }
    static func probe(_ host: String) async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: 5555, using: .tcp)
            var done = false
            let finish: (Bool) -> Void = { ok in
                if !done { done = true; conn.cancel(); cont.resume(returning: ok) }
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
    func shellLogged(_ cmd: String, label: String? = nil) {
        isBusy = true; appendLog("$ \(cmd)")
        Task {
            do {
                let out = try await client.shell(cmd)
                appendLog((label.map { $0 + ": " } ?? "") + (out.isEmpty ? "(无输出)" : out))
            } catch { appendLog("失败: \(error.localizedDescription)") }
            isBusy = false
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
    func keyEvent(_ code: Int, _ name: String) {
        Task { _ = try? await client.shell("input keyevent \(code)"); appendLog("遥控: \(name)") }
    }
    func takeScreenshot() {
        isBusy = true
        Task {
            do {
                _ = try await client.shell("screencap -p /data/local/tmp/tvshot.png")
                let data = try await client.pullFile(remotePath: "/data/local/tmp/tvshot.png")
                screenshot = UIImage(data: data)
                appendLog("截图已拉回 \(data.count / 1024)KB")
            } catch { appendLog("截图失败: \(error.localizedDescription)") }
            isBusy = false
        }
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
            } catch { appendLog("安装失败: \(error.localizedDescription)") }
            isBusy = false; progress = 0
        }
    }
    func pushAndInstall(tempURL: URL, remotePath: String, setHomePackage: String?) async throws {
        try await client.pushFile(localURL: tempURL, remotePath: remotePath) { [weak self] f in
            Task { @MainActor in self?.progress = f }
        }
        appendLog("推送完成，安装中…电视弹确认框就用遥控器点继续")
        _ = try? await client.shell("settings put global verifier_verify_adb_installs 0")
        let out = try await client.shell("pm install -r \(remotePath)")
        appendLog("安装结果: \(out.isEmpty ? "(无输出)" : out)")
        if let pkg = setHomePackage, out.contains("Success") {
            await setupDesktop(package: pkg)
        }
        loadPackages()
    }
    func setupDesktop(package pkg: String) async {
        appendLog("设置桌面 \(pkg) …")
        let cmds = [
            "pm grant \(pkg) android.permission.WRITE_SECURE_SETTINGS",
            "appops set \(pkg) SYSTEM_ALERT_WINDOW allow",
            "cmd package set-home-activity --user 0 \(pkg)/.MainActivity",
            "am start -n \(pkg)/.MainActivity",
            "input keyevent 3",
        ]
        for c in cmds {
            let out = (try? await client.shell(c)) ?? ""
            appendLog("$ \(c)\n\(out.isEmpty ? "(无输出)" : out)")
        }
        appendLog("若按主页键仍回原桌面：在电视上打开新桌面，按提示开启桌面守护（无障碍）和通知使用权，或在系统设置里选它为默认桌面并点始终。原厂桌面先别删。")
        await loadDeviceInfo()
    }
    // 云端清单（原包同源接口，标注来源）
    func loadCatalog(channel: String, title: String) {
        catalogTitle = title; isBusy = true
        let urlStr = "\(Self.cloudBase)\(channel)/apps.json?sharecode=\(Self.shareCode)"
        appendLog("拉取\(title)清单（来源: 原工具云端）…")
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: URL(string: urlStr)!)
                let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let apps = (obj?["apps"] as? [[String: Any]]) ?? []
                catalog = apps.map { a in
                    CatalogApp(name: a["name"] as? String ?? "?",
                               package: a["pkg"] as? String ?? "",
                               version: a["ver"] as? String ?? "",
                               url: "\(Self.cloudBase)\(channel)/\(a["apk"] as? String ?? "")?sharecode=\(Self.shareCode)",
                               desc: a["desc"] as? String ?? "")
                }
                appendLog("\(title)共 \(catalog.count) 条")
            } catch { appendLog("清单拉取失败: \(error.localizedDescription)") }
            isBusy = false
        }
    }
    func installCatalogApp(_ app: CatalogApp, setHome: Bool) {
        isBusy = true
        appendLog("下载 \(app.name) …")
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: URL(string: app.url)!)
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(app.package).apk")
                try data.write(to: tempURL)
                appendLog("下载完成 \(data.count / 1024)KB，推送到电视…")
                try await pushAndInstall(tempURL: tempURL, remotePath: "/data/local/tmp/\(app.package).apk",
                                         setHomePackage: setHome ? app.package : nil)
            } catch { appendLog("云端安装失败: \(error.localizedDescription)") }
            isBusy = false; progress = 0
        }
    }
    func maintenance(_ kind: String) {
        switch kind {
        case "trim": shellLogged("pm trim-caches 1024M", label: "清理缓存")
        case "reboot": shellLogged("reboot", label: "重启电视")
        case "home": keyEvent(3, "主页")
        case "settings": shellLogged("am start -a android.settings.SETTINGS", label: "打开设置")
        default: break
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = TVViewModel()
    @State private var tab = 0
    @State private var showingFilePicker = false
    @State private var pendingAction: (String, String)? // pkg, action
    @State private var pendingCatalog: (CatalogApp, Bool)?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.03, green: 0.05, blue: 0.12), Color(red: 0.08, green: 0.10, blue: 0.28), Color(red: 0.02, green: 0.14, blue: 0.20)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Group {
                    switch tab {
                    case 0: connectTab
                    case 1: appsTab
                    case 2: desktopTab
                    case 3: remoteTab
                    default: moreTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                tabBar
            }
        }
        .preferredColorScheme(.dark)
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
        .alert("安装到电视？", isPresented: Binding(get: { pendingCatalog != nil }, set: { if !$0 { pendingCatalog = nil } })) {
            Button("取消", role: .cancel) { pendingCatalog = nil }
            Button("下载并安装") {
                if let (app, home) = pendingCatalog { vm.installCatalogApp(app, setHome: home) }
                pendingCatalog = nil
            }
        } message: {
            Text(pendingCatalog.map { "\($0.0.name) \($0.0.version)\n\($0.0.desc)\n来源：原工具云端清单，下载后推送电视安装。\($0.1 ? "装完自动设为桌面并启动。" : "")" } ?? "")
        }
    }

    var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("TV 桌面工具").font(.title2.bold())
                Text(vm.status).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Circle().fill(vm.isConnected ? Color.green : Color.gray).frame(width: 12, height: 12)
            if vm.isBusy { ProgressView().scaleEffect(0.8) }
        }
        .padding(.horizontal).padding(.top, 8).padding(.bottom, 6)
    }
    var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(Array([("连接","tv"),("应用","square.grid.2x2"),("桌面","house"),("遥控","appletvremote.gen4"),("更多","ellipsis.circle")].enumerated()), id: \.offset) { i, item in
                Button {
                    tab = i
                    if i == 2 && vm.catalog.isEmpty { vm.loadCatalog(channel: "desktop", title: "云端桌面") }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: item.1).font(.system(size: 20))
                        Text(item.0).font(.caption2)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .foregroundStyle(tab == i ? Color.cyan : Color.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
        .glassCard(26)
        .padding(.horizontal, 12).padding(.bottom, 6)
    }
    func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).glassCard()
    }
    var connectTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                card("连接电视") {
                    HStack {
                        TextField("电视 IP，如 192.168.1.10", text: $vm.ipAddress)
                            .keyboardType(.numbersAndPunctuation).autocapitalization(.none).disableAutocorrection(true)
                            .padding(10).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        if vm.isConnected {
                            Button("断开") { vm.disconnect() }.buttonStyle(.bordered)
                        } else {
                            Button("连接") { vm.connect() }.buttonStyle(.borderedProminent).disabled(vm.isBusy)
                        }
                    }
                    Button(vm.scanning ? "扫描中…" : "扫描局域网找电视") { vm.scanLAN() }
                        .buttonStyle(.bordered).disabled(vm.scanning)
                    ForEach(vm.foundTVs, id: \.self) { ip in
                        Button("📺 \(ip)  点此连接") { vm.connect(to: ip) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("前提：同一 Wi-Fi，电视已开网络调试/ADB（5555）。路由器开了设备隔离/访客网络则连不上。仅无线调试 TLS 的电视暂连不了。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !vm.deviceInfo.isEmpty {
                    card("设备信息") {
                        ForEach(vm.deviceInfo, id: \.0) { row in
                            HStack { Text(row.0).foregroundStyle(.secondary); Spacer(); Text(row.1).multilineTextAlignment(.trailing) }
                                .font(.subheadline)
                        }
                        Button("刷新") { Task { await vm.loadDeviceInfo() } }.font(.caption)
                    }
                }
                card("分品牌开 ADB 速查") {
                    Text("小米/Redmi：设置→关于→连按产品型号进开发者模式→账号与安全→开 ADB 调试和安装未知应用\nTCL/雷鸟：设置→关于→本机信息→遥控上下左右→更多里开 ADB\n海信/Vidda：工厂菜单路径复杂且有风险，只改指定项\n其他：设置→关于→连按内部版本号7次→开发者选项→USB/无线调试")
                        .font(.caption).foregroundStyle(.secondary)
                }
                logCard
            }.padding()
        }
    }
    var appsTab: some View {
        VStack(spacing: 10) {
            HStack {
                Button("列出全部应用") { vm.loadPackages() }.buttonStyle(.borderedProminent).disabled(!vm.isConnected || vm.isBusy)
                Button("选 APK 安装") { showingFilePicker = true }.buttonStyle(.bordered).disabled(!vm.isConnected || vm.isBusy)
            }.padding(.horizontal).padding(.top, 4)
            if vm.progress > 0 { ProgressView(value: vm.progress).padding(.horizontal) }
            TextField("搜索中文名/包名", text: $vm.searchText)
                .autocapitalization(.none).disableAutocorrection(true)
                .padding(10).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal)
            List(vm.filteredPackages, id: \.self) { pkg in
                let meta = PackageInfo.meta(for: pkg)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(meta.name).font(.subheadline.bold())
                        Text(meta.advice).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(meta.advice == "可删" ? Color.green.opacity(0.3) : meta.advice == "不要动" ? Color.red.opacity(0.3) : Color.orange.opacity(0.3), in: Capsule())
                        if vm.disabledPackages.contains(pkg) { Text("已停用").font(.caption2).foregroundStyle(.secondary) }
                    }
                    Text(pkg).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    HStack(spacing: 14) {
                        Button("打开") { vm.packageAction(pkg, "launch") }
                        Button("停用") { pendingAction = (pkg, "disable") }
                        Button("启用") { vm.packageAction(pkg, "enable") }
                        Button("卸载") { pendingAction = (pkg, "uninstall") }.foregroundStyle(.red)
                        Button("恢复") { vm.packageAction(pkg, "restore") }
                    }.font(.caption).buttonStyle(.plain).foregroundStyle(.cyan)
                }
                .listRowBackground(Color.white.opacity(0.04))
            }
            .scrollContentBackground(.hidden)
        }
    }
    var desktopTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                card("换桌面（推荐 Aerial）") {
                    Text("Aerial 是参照 tvOS 的开源干净桌面（MIT），无广告、航拍屏保、玻璃底板。装完自动授权并设为桌面；原厂桌面先留着别删，确认新桌面稳了再说。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("云端桌面") { vm.loadCatalog(channel: "desktop", title: "云端桌面") }.buttonStyle(.bordered)
                        Button("云端应用") { vm.loadCatalog(channel: "apps", title: "云端应用") }.buttonStyle(.bordered)
                        Button("游戏厅") { vm.loadCatalog(channel: "gamehall", title: "游戏厅") }.buttonStyle(.bordered)
                    }.font(.caption)
                }
                if vm.progress > 0 { ProgressView(value: vm.progress) }
                ForEach(vm.catalog) { app in
                    card(app.name) {
                        Text("\(app.version) · \(app.package)").font(.caption).foregroundStyle(.secondary)
                        Text(app.desc).font(.caption)
                        Button(vm.catalogTitle == "云端桌面" ? "一键安装并设为桌面" : "下载并安装到电视") {
                            pendingCatalog = (app, vm.catalogTitle == "云端桌面")
                        }
                        .buttonStyle(.borderedProminent).disabled(!vm.isConnected || vm.isBusy)
                    }
                }
                card("桌面维护") {
                    Button("查看桌面候选") { vm.restoreAllDesktops() }.disabled(!vm.isConnected)
                    Button("主页键实测") { vm.keyEvent(3, "主页") }.disabled(!vm.isConnected)
                    Text("一键还原思路：对原厂桌面包在应用页点启用/恢复，再设回默认。删错系统包找不到原包时只能刷官方固件。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                logCard
            }.padding()
        }
    }
    var remoteTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                card("遥控器") {
                    VStack(spacing: 12) {
                        remoteBtn("chevron.up", 19, "上")
                        HStack(spacing: 28) {
                            remoteBtn("chevron.left", 21, "左")
                            Button("确认") { vm.keyEvent(23, "确认") }
                                .frame(width: 84, height: 84).glassCard(42).font(.headline)
                            remoteBtn("chevron.right", 22, "右")
                        }
                        remoteBtn("chevron.down", 20, "下")
                        HStack(spacing: 16) {
                            labeledBtn("返回", 4); labeledBtn("主页", 3); labeledBtn("菜单", 82)
                        }
                        HStack(spacing: 16) {
                            labeledBtn("音量-", 25); labeledBtn("静音", 164); labeledBtn("音量+", 24)
                        }
                        HStack(spacing: 16) {
                            labeledBtn("电源", 26); labeledBtn("信号源", 178); labeledBtn("设置", 176)
                        }
                    }.frame(maxWidth: .infinity)
                }
                card("电视截图") {
                    Button("截取电视画面") { vm.takeScreenshot() }.buttonStyle(.borderedProminent).disabled(!vm.isConnected || vm.isBusy)
                    if let shot = vm.screenshot {
                        Image(uiImage: shot).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                }
                logCard
            }.padding()
        }
    }
    func remoteBtn(_ icon: String, _ code: Int, _ name: String) -> some View {
        Button { vm.keyEvent(code, name) } label: {
            Image(systemName: icon).font(.title2).frame(width: 64, height: 52)
        }.glassCard(18).disabled(!vm.isConnected)
    }
    func labeledBtn(_ name: String, _ code: Int) -> some View {
        Button(name) { vm.keyEvent(code, name) }
            .padding(.horizontal, 14).padding(.vertical, 10).glassCard(16).disabled(!vm.isConnected)
    }
    var moreTab: some View {
        ScrollView {
            VStack(spacing: 14) {
                card("Shell 命令") {
                    HStack {
                        TextField("如 getprop ro.product.model", text: $vm.command)
                            .autocapitalization(.none).disableAutocorrection(true)
                            .padding(10).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        Button("执行") { vm.runCommand() }.buttonStyle(.borderedProminent).disabled(!vm.isConnected || vm.isBusy)
                    }
                }
                card("维护") {
                    HStack {
                        Button("清理缓存") { vm.maintenance("trim") }
                        Button("打开电视设置") { vm.maintenance("settings") }
                        Button("重启电视") { vm.maintenance("reboot") }.foregroundStyle(.red)
                    }.font(.caption).disabled(!vm.isConnected || vm.isBusy)
                    Text("用完关掉电视网络调试，避免同网他人连接。开机广告是固件播的，换桌面去不掉。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                card("关于 v2") {
                    Text("液态玻璃界面 · 图标 · 局域网扫描 · 设备识别 · 371 条预装包中文对照与删除建议 · 云端桌面/应用/游戏厅 · 一键换桌面 · 遥控器 · 电视截图。桌面推荐 Aerial（开源 MIT，借鉴设计不复制代码）。云端清单来源为原工具接口。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                logCard
            }.padding()
        }
    }
    var logCard: some View {
        card("日志") {
            Text(vm.log.isEmpty ? "（暂无）" : vm.log)
                .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
