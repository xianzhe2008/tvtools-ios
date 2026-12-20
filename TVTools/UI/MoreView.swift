import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
    // MARK: 更多页
    var moreTab: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 16) {
                if !vm.installPhase.isEmpty || !vm.installError.isEmpty { installProgressCard }
                updatesPanel
                displayPanel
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
                    if !vm.settingsNote.isEmpty { Text(vm.settingsNote).font(.caption).foregroundStyle(.mint) }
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
                    SectionHeader(title: "广告组件 / 导出", subtitle: "已匹配 \(vm.batchCandidates.count) 项，操作前可核对包名")
                    HStack(spacing: 10) {
                        PrimaryButton(title: "核对并停用", symbol: "wand.and.stars", colors: [.orange, .red],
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
                    if !vm.adBackup.isEmpty {
                        GhostButton(title: "恢复本次停用的组件", symbol: "arrow.uturn.backward", disabled: vm.isBusy || !vm.isConnected) { showUndoAds = true }
                    }
                    if !vm.adStatus.isEmpty { Text(vm.adStatus).font(.footnote).foregroundStyle(.mint) }
                    Text("只处理已知广告组件，保留原厂桌面。恢复记录限本次连接，重连后可到「应用」手动启用。无法保证移除固件开机广告或视频内广告。")
                        .font(.caption).foregroundStyle(.white.opacity(0.5))
                }
                panel {
                    SectionHeader(title: "桌面还原", subtitle: "切回原厂桌面")
                    PrimaryButton(title: "打开原厂桌面恢复指引", symbol: "arrow.uturn.backward.circle.fill",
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
                            Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4.4.4") · 开发者：贤哲").font(.caption).foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                    }
                    Text("局域网 ADB · 应用管理 · Aerial 与电视软件校验下载 · HOME 候选与预览 · 手机常用应用网格 · 遥控与截图。桌面设计参考 zzusec/tv-desktop，未复制其界面资源；原云端清单仍可使用。")
                        .font(.caption).foregroundStyle(.white.opacity(0.55))
                    Button { showingAuthorNotice = true } label: {
                        Label("免费声明与版权归属", systemImage: "checkmark.shield.fill")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .foregroundStyle(.mint)
                    }
                    Link("清理思路参考 · CleanYourTV", destination: URL(string: "https://github.com/Gathin23/cleanyourtv")!)
                        .font(.caption).foregroundStyle(.mint)
                    Link("Aerial 项目与许可", destination: URL(string: "https://github.com/pengchujin/aerial-tv")!)
                        .font(.caption).foregroundStyle(.mint)
                    Link("TV Desktop 项目与许可", destination: URL(string: TVDesktopRelease.repository)!)
                        .font(.caption).foregroundStyle(.mint)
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
