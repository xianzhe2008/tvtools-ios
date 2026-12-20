import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject var vm = TVViewModel()
    @AppStorage("tvtools.autoFeed") var autoUpdate = true
    @State var tab = 0
    @State var showingFilePicker = false
    @State var localAPK: URL?
    @State var showingAppreciation = false
    @State var pendingAction: (String, String)?
    @State var pendingCatalog: (CatalogApp, Bool)?
    @State var showUndoAds = false
    @State var showBatchConfirm = false
    @State var showRestoreConfirm = false
    @State var storePage = 0
    @State var storeQuery = ""
    @State var selectedItem: StoreItem?
    @State var showCloud = false
    @State var showInstallLog = false
    @State var showLaunch = true
    @State var showingAuthorNotice = false
    @AppStorage("tvtools.lastAuthorNoticeVersion") private var seenAuthorVersion = ""
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    private var pages: some View {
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
    }

    private var shell: some View {
        pages
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in vm.sceneChanged(phase) }
        .task(id: autoUpdate) {
            if autoUpdate { await vm.checkUpdates() }
        }
        .buttonStyle(LiquidPress())
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { Self.dismissKeyboard() }
                    .font(.system(size: 16, weight: .semibold))
            }
        }
    }

    private var launchAndFiles: some View {
        shell
        .onChange(of: showLaunch) { _, visible in
            if !visible && seenAuthorVersion != AuthorNotice.version { showingAuthorNotice = true }
        }
        .sheet(isPresented: $showingAuthorNotice) {
            AuthorNotice {
                seenAuthorVersion = AuthorNotice.version
                showingAuthorNotice = false
            }
        }
        .fullScreenCover(isPresented: $showingAppreciation) { AppreciationView() }
        .sensoryFeedback(.selection, trigger: tab)
        .fileImporter(isPresented: $showingFilePicker, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { localAPK = url }
        }
    }

    private var localInstall: some View {
        launchAndFiles
        .alert("本地 APK", isPresented: Binding(get: { localAPK != nil }, set: { if !$0 { localAPK = nil } }), presenting: localAPK) { url in
            if !vm.deniedInSession {
                Button("直接安装到电视") { vm.installAPK(url: url, mode: .direct) }
            }
            Button("在电视上确认安装") { vm.installAPK(url: url, mode: .confirm) }
            Button("仅传文件") { vm.installAPK(url: url, mode: .save) }
            Button("取消", role: .cancel) {}
        } message: { url in
            Text("请核对来源。文件名为 " + url.lastPathComponent)
        }
    }

    private var applicationActions: some View {
        localInstall
        .alert("确认操作？", isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } })) {
            Button("取消", role: .cancel) { pendingAction = nil }
            Button("继续", role: .destructive) {
                if let (pkg, act) = pendingAction { vm.packageAction(pkg, act) }
                pendingAction = nil
            }
        } message: {
            Text(pendingAction.map { "\($0.1) \($0.0)\n\(PackageInfo.meta(for: $0.0).name) · 建议：\(PackageInfo.meta(for: $0.0).advice)\n警告：若这是唯一原厂桌面，动完主页键无处可去、黑屏反复闪，小米等机型尤其别动原厂桌面。先装好替代桌面。停用≠卸载，停用被拒绝不会自动改卸载。" } ?? "")
        }
        .alert("停用这些广告组件？", isPresented: $showBatchConfirm) {
            Button("取消", role: .cancel) {}
            Button("停用", role: .destructive) { vm.batchDisable() }
        } message: {
            Text("仅对可核实原状态的系统组件操作。可能影响电视功能。\n" + vm.batchCandidates.joined(separator: "\n"))
        }
        .alert("恢复本次停用的组件？", isPresented: $showUndoAds) {
            Button("取消", role: .cancel) {}
            Button("恢复") { vm.batchDisable(restore: true) }
        } message: {
            Text(vm.adBackup.keys.sorted().joined(separator: "\n"))
        }
        .alert("还原原厂桌面？", isPresented: $showRestoreConfirm) {
            Button("取消", role: .cancel) {}
            Button("打开设置") { vm.restoreFactoryDesktop() }
        } message: {
            Text("打开电视设置，由你手动选择原厂主页应用。不会停用、卸载或清除任何桌面；若原厂桌面已停用，先在应用页确认并启用。")
        }
    }

    private var storeInstall: some View {
        applicationActions
        .alert(selectedItem?.name ?? "获取 APK", isPresented: Binding(
            get: { selectedItem != nil }, set: { if !$0 { selectedItem = nil } }
        ), presenting: selectedItem) { (item: StoreItem) in
            if vm.isConnected && item.supports(vm.sdkInt) {
                if !vm.deniedInSession {
                    Button("直接安装到电视") { vm.fetch(item) }
                    if !DeliveryPolicy.preferFile(brand: vm.brandKind, banner: vm.client.deviceBanner, sdk: vm.sdkInt) && vm.sdkInt >= 21 {
                        Button("兼容安装 · 先传完整 APK") { vm.fetch(item, mode: .fileInstall) }
                    }
                }
                Button("在电视上确认安装") { vm.fetch(item, mode: .confirm) }
                Button("仅传文件到 Download") { vm.fetch(item, mode: .save) }
            }
            Button("下载到 iPhone") { vm.fetch(item, export: true) }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("\(item.info)\n\(item.package) · \(item.version)\n来自 GitHub 发布页，核对 SHA-256 后交付。\(item.desktop ? "不会自动改主页或移除原厂桌面。" : "")\n直接安装可能没有弹窗。检测到静默安装受限时，改为请求电视确认一次。")
        }
    }

    var body: some View {
        storeInstall
        .alert("安装到电视？", isPresented: Binding(get: { pendingCatalog != nil }, set: { if !$0 { pendingCatalog = nil } }), presenting: pendingCatalog) { (entry: (CatalogApp, Bool)) in
            if !vm.deniedInSession {
                Button("直接安装到电视") { vm.installCatalogApp(entry.0, setHome: entry.1) }
            }
            Button("在电视上确认安装") { vm.installCatalogApp(entry.0, setHome: entry.1, mode: .confirm) }
            Button("仅传文件") { vm.installCatalogApp(entry.0, setHome: entry.1, mode: .save) }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("\(entry.0.name) \(entry.0.version)\n\(entry.0.desc)\n原工具云端清单，未提供发布方校验值。请确认来源可信。")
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
            IconBadge(symbol: "tv.fill", colors: [.mint, .teal], size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(brandLine.isEmpty ? "TV 桌面工具" : brandLine)
                    .font(.system(size: 20, weight: .bold)).tracking(-0.4).lineLimit(1)
                HStack(spacing: 6) {
                    BreathingDot(on: vm.isConnected)
                    Text(vm.status).font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            Spacer()
            if vm.hasUpdate && tab != 4 {
                Button { tab = 4 } label: { Label("新版", systemImage: "arrow.down.circle.fill").font(.caption.bold()) }
                    .buttonStyle(.bordered).tint(.mint)
            }
            if vm.isBusy { ProgressView().tint(.cyan) }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 8)
    }

    var tabBar: some View {
        LiquidTabBar(tab: $tab) { _ in }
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
        .tint(.mint)

    }

    func tabPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            header
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
                .phaseAnimator([false, true], trigger: tab) { view, active in
                    view
                        .opacity(active && !reduceMotion ? 0.93 : 1)
                        .offset(y: active && !reduceMotion ? 3 : 0)
                } animation: { active in active ? nil : .smooth(duration: 0.2) }
        }
    }

    func panel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) { content() }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).glassPanel()
    }

}
