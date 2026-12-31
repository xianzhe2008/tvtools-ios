import SwiftUI
import UniformTypeIdentifiers
import Network
import CryptoKit

// MARK: - 主界面
struct ContentView: View {
    @Environment(\.scenePhase) var scenePhase
    @AppStorage("authorNotice5") var accepted = false
    @AppStorage("xzCountAllowed") private var countAllowed = false
    @AppStorage("xzCounted") private var counted = false
    @State private var audience = "—"
    @MainActor private func visit() async {
        guard accepted, countAllowed, !CommandLine.arguments.contains("-tvtools-selftest") else { return }
        let op = counted ? "get" : "hit"
        guard let url = URL(string: "https://countapi.mileshilliard.com/api/v1/\(op)/xztv8d72a91ios") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            struct Total: Decodable { let key: String; let value: Int }
            let item = try JSONDecoder().decode(Total.self, from: data)
            guard (response as? HTTPURLResponse)?.statusCode == 200, item.key == "xztv8d72a91ios", item.value >= 0 else { audience = "暂不可用"; return }
            counted = true
            audience = item.value.formatted()
        } catch { if !Task.isCancelled { audience = "暂不可用" } }
    }
    @State private var touchMode = true
    @StateObject private var vm = TVViewModel()
    @State private var tab = 0
    @State private var showingFilePicker = false
    @State private var showingFolderPicker = false
    @State private var pendingLocalAPK: URL?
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
        .task(id: accepted && countAllowed) { await visit() }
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
        .sheet(isPresented: Binding(get: { !accepted }, set: { _ in })) { AuthorNotice { accepted = true } }
        .onChange(of: scenePhase) { old, phase in
            if old == .inactive && phase == .active { vm.resumeConnection() }
        }
        // Files providers can report an APK as an unknown/dynamic type or ZIP.
        // Let users select it first; the install path validates the actual bytes.
        .fileImporter(isPresented: $showingFilePicker,
                      allowedContentTypes: [.item, .data, UTType(filenameExtension: "apk") ??
                                            UTType(importedAs: "org.android.package-archive", conformingTo: .data)],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { pendingLocalAPK = url }
            case .failure(let error):
                vm.fileImportFailed(error)
            }
        }
        .sheet(isPresented: $showingFolderPicker) {
            APKFolderView(vm: vm)
        }
        .alert("安装 APK 到电视？", isPresented: Binding(get: { pendingLocalAPK != nil }, set: { if !$0 { pendingLocalAPK = nil } })) {
            Button("取消", role: .cancel) { pendingLocalAPK = nil }
            Button("校验并安装") {
                if let url = pendingLocalAPK { vm.installAPK(url: url) }
                pendingLocalAPK = nil
            }
        } message: {
            Text((pendingLocalAPK?.lastPathComponent ?? "") + "\n确认来源可信。先校验，再发往当前已连接的电视。")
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
            Text("将停用以下 \(vm.batchCandidates.count) 个候选广告组件（受保护包已跳过，停用可恢复）：\n" +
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
            Text(pendingCatalog.map { "\($0.0.name) \($0.0.version)\($0.0.variantBadge.map { "（\($0)）" } ?? "")\n\($0.0.desc)\($0.0.variantNote.map { "\n\($0)" } ?? "")\n来源：内置或项目发布页，校验后请求安装。\($0.1 ? "装完自动核对 HOME 入口并上屏下一步，默认桌面/守护请在电视上手动确认。" : "")" } ?? "")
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
            if vm.installPhase.contains("本地 APK") { return "正在读取 iPhone 文件，校验通过后才会开始传输。" }
            if !vm.installError.isEmpty && !vm.isBusy { return "本次操作已停止，请按提示处理后手动重试。" }
            if vm.installPhase.contains("检测") { return "只读取电视安装策略，不会修改电视设置" }
            if vm.installPhase.contains("等待电视") { return "可能需要在电视上用遥控器确认；完成后会自动检测结果" }
            if vm.installPhase.contains("安装器") || vm.installPhase.contains("等待你在电视") { return "正在请求电视显示系统安装器，安装权限仍由电视决定" }
            if vm.installPhase.contains("策略禁止") { return "电视拒绝了静默安装，不会绕过设置；将尝试系统安装器" }
            if vm.installPhase.contains("暂未检测") { return "请检查电视上是否有确认窗口；也可回到应用列表刷新" }
            return "电视处理中，等待系统返回实际结果"
        }()
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: !vm.installError.isEmpty && !vm.isBusy ? "exclamationmark.circle" :
                      (transferring ? "arrow.up.doc" : (vm.progress >= 1 ? "checkmark.circle.fill" : "hourglass")))
                    .foregroundStyle(transferring ? Color.cyan : (vm.progress >= 1 ? Color.green : Color.orange))
                Text(vm.installPhase.isEmpty ? (!vm.installError.isEmpty ? "操作未完成" : "安装任务") : vm.installPhase)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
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
            } else if vm.isBusy {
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
            GhostButton(title: "APK 灰色选不了？选择文件夹", symbol: "folder.fill", disabled: vm.isBusy) { showingFolderPicker = true }
                .padding(.horizontal, 16)
            Text("单个 APK 灰色时，点上方文件夹入口：选择「下载」整个文件夹（不是 APK），然后在本应用的文件列表里选包。微信收到的 APK 先保存到「文件」App。")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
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
                    emptyState(symbol: "cloud", title: "清单还没拉下来", desc: "点上方分类查看已校验来源")
                        .frame(height: 220)
                } else {
                    ForEach(vm.catalog.filter { !$0.package.hasPrefix("app.orchard.tv") }) { app in catalogCard(app).disabled(vm.pmBlocked || vm.blocked.contains(app.url)) }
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
        panel {
            SectionHeader(title: "Aerial 离线桌面", subtitle: "标准版与守护版共用包名，安装前请核对版本")
            Text("守护版没有标准 HOME 入口。Lite 适用于 Android 4.x。请保留原厂桌面。").font(.footnote)
            ForEach(vm.sources.filter { $0.package.hasPrefix("app.orchard.tv") }, id: \.url) { item in
                Button {
                    pendingCatalog = (CatalogApp(catalogID: item.url, name: item.name, package: item.package, version: item.version, url: item.url, desc: item.info),true)
                } label: {
                    HStack { Label(item.name, systemImage: item.symbol); Spacer()
                        Text(!item.supports(vm.sdkInt) ? "不适用" : vm.blocked.contains(item.url) || vm.pmBlocked ? "受限" : "安装")
                    }.frame(minHeight: 48)
                }.disabled(!vm.isConnected || vm.isBusy || vm.pmBlocked || vm.blocked.contains(item.url) || !item.supports(vm.sdkInt))
            }
        }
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
                    Picker("遥控方式", selection: $touchMode) {
                        Text("触控板").tag(true)
                        Text("方向键").tag(false)
                    }.pickerStyle(.segmented)
                    if touchMode {
                        ZStack {
                            RoundedRectangle(cornerRadius: 32).fill(.ultraThinMaterial)
                            Label("滑动方向 · 轻点确认", systemImage: "hand.draw")
                        }.frame(height: 242).contentShape(Rectangle())
                        .highPriorityGesture(DragGesture(minimumDistance: 0).onEnded { g in
                            if vm.isConnected, let (key,name) = RemoteGesture.command(x: g.translation.width, y: g.translation.height) {
                                UISelectionFeedbackGenerator().selectionChanged()
                                vm.keyEvent(key,name)
                            }
                        })
                    } else { dpad.frame(maxWidth: .infinity).padding(.vertical, 6) }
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
                    MediaControls(model: vm)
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
                    Text(vm.adStatus).font(.footnote)
                    Button("恢复本次连接停用的广告组件") { vm.batchDisable(restore: true) }
                        .disabled(vm.adBackup.isEmpty || vm.isBusy || !vm.isConnected)
                    SectionHeader(title: "批量清理 / 导出", subtitle: "广告预装一键停用，清单可分享")
                    HStack(spacing: 10) {
                        PrimaryButton(title: "停用已识别广告项", symbol: "wand.and.stars", colors: [.orange, .red],
                                      disabled: !vm.isConnected || vm.isBusy || vm.batchCandidates.isEmpty) { showBatchConfirm = true }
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
                    SectionHeader(title: "iPhone 累计访客", subtitle: "按参与统计的安装估算 · 重装可能重复")
                    Toggle("参与访客统计", isOn: $countAllowed)
                    if countAllowed { Text(audience).font(.title.bold()).foregroundStyle(.mint) }
                    Text("CountAPI 会收到请求 IP 和平台类别，不发送电视地址、设备编号或应用列表。关闭后停止请求。").font(.caption).foregroundStyle(.secondary)
                    Link("查看各端访客", destination: URL(string: "https://xianzhe2008.github.io/tv/#visitors")!)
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
                            Text("版本 \(AppVersion.version)（\(AppVersion.buildLabel)）预览版 · 开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                    }
                    Button("检查更新") { Task { await vm.checkUpdates() } }
                    Text(vm.updateNote).font(.footnote)
                    Link("项目发布页", destination: URL(string:"https://github.com/xianzhe2008/tvtools-ios/releases")!)
                    Button("免费声明与版权归属") { accepted = false }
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

private struct MediaControls: View {
    @ObservedObject var model: TVViewModel
    @State private var digits = false
    @AppStorage("remote.pad.last") var preferNumbers = false
    private func key(_ title: String, _ code: Int) -> some View {
        Button {
            model.keyEvent(code, title)
        } label: {
            Text(title).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(.white.opacity(0.095), in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(LiquidPress(cornerRadius: 16))
        .disabled(!model.isConnected || model.isBusy)
    }
    var body: some View {
        VStack(spacing: 12) {
            Picker("控制模式", selection: $preferNumbers) {
                Text("影音控制").tag(false)
                Text("频道键盘").tag(true)
            }.pickerStyle(.segmented)
            if preferNumbers {
                ForEach(0..<3, id: \.self) { row in
                    HStack {
                        ForEach(1..<4, id: \.self) { col in
                            key(String(row * 3 + col), 7 + row * 3 + col)
                        }
                    }
                }
                HStack { key("删除",67); key("0",7); key("确认",66) }
                HStack { key("频道 −",167); key("节目单",172); key("频道 +",166) }
            } else {
                HStack { key("快退",89); key("播放 / 暂停",85); key("快进",90) }
                HStack { key("上一首",88); key("停止",86); key("下一首",87) }
                HStack { key("字幕",175); key("搜索",84); key("最近任务",187) }
            }
            Text("按键响应取决于电视和播放器。").font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("打开电视助手") {
                    model.shellLogged("am start -n cn.xianzhe.tvtools.tv21/cn.xianzhe.tools.Main", label: "电视助手")
                }.disabled(!model.isConnected || model.isBusy)
                Spacer()
                Link("下载助手", destination: URL(string:"https://xianzhe2008.github.io/tv/get.html")!)
            }.font(.subheadline.bold()).tint(.mint).frame(minHeight: 44)
        }
    }
}

