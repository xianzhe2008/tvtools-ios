import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
    // MARK: 桌面页
    var desktopTab: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 16) {
                officialDesktopHero
                desktopControlPanel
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
                logCard
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 18)
        }
    }

    var officialDesktopHero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("TV Desktop", systemImage: "tv")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text("v" + TVDesktopRelease.version)
                    .font(.caption.monospaced()).foregroundStyle(.mint)
            }
            // Original, schematic TV display inspired by a minimal launcher:
            // clean rows of app tiles, no upstream artwork or screenshots.
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("你的电视，你的桌面").font(.headline)
                    Text("轻量应用网格 · 保留原厂桌面")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 7) {
                        ForEach(["play.rectangle", "music.note", "photo", "gearshape"], id: \.self) { symbol in
                            Image(systemName: symbol)
                                .font(.system(size: 16, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
            }
            .padding(14)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 14))
            Text("来源：zzusec/tv-desktop · Android API 19+ 编译兼容，具体固件需实测。下载时核对官方 SHA-256。")
                .font(.caption).foregroundStyle(.secondary)
            PrimaryButton(title: "安装官方 TV Desktop", symbol: "arrow.down.to.line",
                          colors: [.mint, .teal],
                          disabled: !vm.isConnected || vm.isBusy, darkText: true) {
                showOfficialInstallConfirm = true
            }
            GhostButton(title: "启动预览（不改默认桌面）", symbol: "play.rectangle", disabled: !vm.isConnected || vm.isBusy) {
                vm.previewOfficialDesktop()
            }
            Link(destination: TVDesktopRelease.releaseURL) {
                Label("查看 GitHub 发布与兼容说明", systemImage: "arrow.up.right")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(.mint)
        }
        .padding(20)
        .background(Color(red: 0.08, green: 0.17, blue: 0.19), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(.mint.opacity(0.22), lineWidth: 1))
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
            if !vm.desktopStatus.isEmpty {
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


}
