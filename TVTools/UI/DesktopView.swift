import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
    var desktopTab: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 14) {
                Picker("桌面与软件", selection: $storePage) {
                    Text("Aerial").tag(0)
                    Text("电视软件").tag(1)
                    Text("更多桌面").tag(2)
                }.pickerStyle(.segmented)
                if !vm.installPhase.isEmpty || !vm.installError.isEmpty || !vm.receipt.isEmpty { installProgressCard }
                if !vm.desktopNextStep.isEmpty {
                    Text(vm.desktopNextStep).font(.footnote).foregroundStyle(.mint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !vm.isConnected {
                    Button { tab = 0 } label: {
                        Label("连接电视 · 同一 Wi-Fi", systemImage: "wifi").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered).tint(.mint)
                } else if vm.deniedInSession {
                    Label("电视已拒绝静默安装。可选择「在电视上确认安装」，只请求一次。", systemImage: "hand.tap")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if vm.isConnected { tvInstallOptions }
                if storePage == 0 {
                    aerialPanel
                } else {
                    GlassField(placeholder: "搜索名称或用途", text: $storeQuery)
                    let results = vm.storeItems.filter {
                        $0.desktop == (storePage == 2) && (storeQuery.isEmpty ||
                        ($0.name + $0.package + $0.info).localizedCaseInsensitiveContains(storeQuery))
                    }
                    if results.isEmpty { Text("没有匹配的项目").foregroundStyle(.secondary) }
                    ForEach(results) { item in storeRow(item) }
                }
                if storePage != 1 { desktopControlPanel }
                GhostButton(title: "从「文件」选择本地 APK", symbol: "folder", disabled: !vm.isConnected || vm.isBusy) {
                    showingFilePicker = true
                }
                DisclosureGroup("更多云端资源", isExpanded: $showCloud) {
                    if showCloud {
                        HStack(spacing: 6) {
                            channelChip("云端桌面", "house.fill", "desktop", [.blue,.purple])
                            channelChip("云端应用", "square.grid.2x2", "apps", [.orange,.pink])
                            channelChip("游戏厅", "gamecontroller", "gamehall", [.green,.teal])
                        }.disabled(vm.catalogLoading)
                        if !vm.catalogNotice.isEmpty { Text(vm.catalogNotice).font(.caption) }
                        ForEach(vm.catalog) { app in catalogCard(app) }
                    }
                }.padding(14).glassPanel()
                DisclosureGroup("诊断日志", isExpanded: $showInstallLog) {
                    if showInstallLog { logCard }
                }.padding(14).glassPanel()
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .onChange(of: storePage) { _, _ in storeQuery = "" }
    }

    var aerialPanel: some View {
        let item = vm.aerialItem
        return VStack(alignment: .leading, spacing: 15) {
            HStack {
                Image(systemName: "mountain.2.fill").font(.title2).foregroundStyle(.mint)
                Text(item.name).font(.title2.bold())
                Spacer()
                Text(item.version).font(.caption.monospaced())
            }
            if APKStorage.bundled(item.package, hash: item.hash, bytes: item.bytes) != nil {
                Label("已内置 · 同一局域网即可传给电视", systemImage: "checkmark.circle.fill")
                    .font(.caption.bold()).foregroundStyle(.mint)
            }
            Text(vm.aerialSummary).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if vm.isConnected && vm.aerialPresent {
                PrimaryButton(title: "打开 Aerial 试用", symbol: "play.fill", colors: [.mint, .cyan],
                              disabled: vm.isBusy, darkText: true) { vm.previewAerial() }
            }
            if vm.aerialHome != nil && vm.isConnected {
                Button("选择默认主页") { vm.openTVSettings(home: true) }
                    .buttonStyle(.bordered).disabled(vm.isBusy || vm.sendingSettings)
            }
            if vm.isConnected && !vm.desktopStatus.isEmpty {
                Text(vm.desktopStatus).font(.footnote).foregroundStyle(.mint).textSelection(.enabled)
            }
            Divider()
            Text("先试用，再选主页").font(.headline)
            if vm.isConnected && item.supports(vm.sdkInt) && !vm.aerialPresent {
                PrimaryButton(title: "一键部署 Aerial", symbol: "arrow.down.to.line", colors: [.mint, .cyan],
                              disabled: vm.isBusy || vm.sendingSettings, darkText: true) {
                    vm.fetch(item, mode: .deploy)
                }
            }
            if vm.isConnected, vm.sdkInt >= 21, !vm.aerialPresent, let guardItem = APKSource.guardEdition {
                Button { selectedItem = guardItem } label: {
                    Label("选择 Aerial 守护版 · 离线", systemImage: "shield")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.bordered).disabled(vm.isBusy || vm.sendingSettings)
                Text("守护版和标准版使用相同包名，不能并存。守护版没有标准主页入口。安装后点「打开 Aerial 试用」，不会自动开启辅助功能或停用原桌面。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("核对 APK 后交给电视安装器。支持的 TCL 机型直接写入安装会话，成功时可能没有弹窗。若电视要求确认，请看电视屏幕。")
                .font(.footnote).lineSpacing(4)
            Text("保留原厂桌面。部分电视限制更换主页，固件开机广告可能仍会出现。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button { selectedItem = item } label: {
                    Label(vm.aerialPresent ? "获取安装包" : "更多安装方式", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.bold()).padding(12)
                        .background(.mint, in: Capsule()).foregroundStyle(.black)
                }.disabled(vm.isBusy)
                Spacer()
                Link("GitHub 发布页", destination: item.release).font(.footnote).foregroundStyle(.mint)
            }
        }
        .padding(19).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.05, green: 0.28, blue: 0.30), Color(red: 0.07, green: 0.10, blue: 0.20)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 25))
        .overlay(RoundedRectangle(cornerRadius: 25).stroke(.mint.opacity(0.24)))
    }

    func storeRow(_ item: StoreItem) -> some View {
        let compatible = !vm.isConnected || item.supports(vm.sdkInt)
        let installed = vm.isConnected && (vm.packages.contains(item.package) || vm.desktopReport?.enabledPackages?.contains(item.package) == true)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                IconBadge(symbol: item.symbol, colors: item.desktop ? [.teal,.indigo] : [.indigo,.purple], size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.headline)
                    Text("\(item.version) · \(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("获取") { selectedItem = item }.buttonStyle(.bordered).tint(.mint).disabled(vm.isBusy)
            }
            Text(item.info).font(.footnote).foregroundStyle(.secondary)
            if !compatible { Text("系统版本不匹配，仅支持保存文件").font(.caption).foregroundStyle(.orange) }
            HStack {
                Link("GitHub 发布页", destination: item.release).foregroundStyle(.mint)
                Spacer()
                if installed {
                    Button("打开试用") {
                        if item.package == TVDesktopRelease.package { vm.previewOfficialDesktop() }
                        else if let home = vm.desktopReport?.candidates.first(where: { $0.package == item.package }) { vm.previewDesktop(home) }
                        else { vm.packageAction(item.package, "launch") }
                    }.disabled(vm.isBusy)
                }
            }.font(.footnote)
        }.padding(16).glassPanel()
    }

    var desktopControlPanel: some View {
        panel {
            SectionHeader(title: "桌面控制中心", subtitle: "检测 → 预览 → 手动切换 → 实测")
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("系统默认解析").font(.caption).foregroundStyle(.secondary)
                    Text(vm.desktopReport?.current?.package ?? "尚未确认")
                        .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                }
                Spacer()
                Image(systemName: vm.desktopReport?.current == nil ? "questionmark.circle" : "house.fill")
                    .foregroundStyle(.mint)
            }
            if storePage != 0 && !vm.desktopStatus.isEmpty {
                Text(vm.desktopStatus).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                GhostButton(title: "刷新桌面", symbol: "arrow.clockwise", disabled: !vm.isConnected || vm.isBusy) { vm.restoreAllDesktops() }
                GhostButton(title: "实测主页键", symbol: "house", disabled: !vm.isConnected || vm.isBusy) { vm.homeKeyTest() }
            }
            if let report = vm.desktopReport {
                ForEach(report.candidates) { home in
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: report.current == home ? "house.fill" : "rectangle.grid.2x2")
                            .foregroundStyle(report.current == home ? Color.mint : Color.secondary)
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(home.package == TVDesktopRelease.package ? "TV Desktop" : PackageInfo.meta(for: home.package).name)
                                .font(.subheadline.weight(.semibold))
                            Text(home.id).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text((report.isSystem(home) == true ? "系统应用" : report.isSystem(home) == false ? "非系统应用" : "类型未知") +
                                 (report.current == home ? " · 默认解析" : "") +
                                 (report.isEnabled(home) == false ? " · 未启用" : ""))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button("预览") { vm.previewDesktop(home) }
                            .font(.caption.weight(.semibold)).foregroundStyle(.mint)
                            .disabled(!vm.isConnected || vm.isBusy || report.isEnabled(home) == false)
                    }
                    Divider()
                }
                if !report.querySupported {
                    Text("旧固件可能不支持 HOME 查询。无法确认时不会自动修改默认桌面或停用应用。")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            HStack(spacing: 10) {
                GhostButton(title: "打开电视设置", symbol: "gearshape", disabled: !vm.isConnected || vm.isBusy) { vm.openTVSettings() }
                GhostButton(title: "恢复原厂桌面", symbol: "arrow.uturn.backward", disabled: !vm.isConnected || vm.isBusy) { showRestoreConfirm = true }
            }

            Text("在电视默认应用中手动选择主页应用；预览不切换默认值。不要停用或卸载原厂桌面。")
                .font(.caption).foregroundStyle(.secondary)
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
            .padding(.horizontal, 6).padding(.vertical, 11).minimumScaleFactor(0.75)
            .background(active ? AnyShapeStyle(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                               : AnyShapeStyle(.white.opacity(0.08)), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(active ? 0.35 : 0.14), lineWidth: 0.8))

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


}
