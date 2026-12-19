import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
    // MARK: 应用页
    var appsTab: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                PrimaryButton(title: "列出全部应用", symbol: "list.bullet", disabled: !vm.isConnected || vm.isBusy) { vm.loadPackages() }
                GhostButton(title: "选 APK 安装", symbol: "arrow.down.app.fill", disabled: !vm.isConnected || vm.isBusy) { showingFilePicker = true }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 4)
            Button {
                storePage = 1; tab = 2
            } label: {
                Label("浏览电视软件库", systemImage: "square.grid.2x2.fill")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }.buttonStyle(.bordered).tint(.mint).padding(.horizontal, 16)
            if !vm.installPhase.isEmpty || !vm.installError.isEmpty || !vm.receipt.isEmpty {
                installProgressCard.padding(.horizontal, 16)
            }
            GlassField(placeholder: "搜索中文名 / 包名", text: $vm.searchText)
                .padding(.horizontal, 16)
            if vm.packages.isEmpty {
                emptyState(symbol: "square.grid.2x2", title: "还没有应用列表",
                           desc: vm.isConnected ? "点上方「列出全部应用」拉取电视里的包" : "先到连接页连上电视")
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 11) {
                        appShortcuts
                        ForEach(vm.filteredPackages, id: \.self) { pkg in appRow(pkg) }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 18)
                }
            }
        }
    }

    var appShortcuts: some View {
        panel {
            SectionHeader(title: "常用应用", subtitle: "手机快捷入口 · 隐藏不会修改电视")
            if vm.visibleShortcuts.isEmpty {
                Text("点击下方应用旁的星标加入快捷网格。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {
                    ForEach(vm.visibleShortcuts, id: \.self) { pkg in
                        Button {
                            vm.packageAction(pkg, "launch")
                        } label: {
                            VStack(spacing: 8) {
                                Image(systemName: "app.fill").font(.title2).foregroundStyle(.mint)
                                Text(PackageInfo.meta(for: pkg).name)
                                    .font(.caption.weight(.medium)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: 78)
                            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                        }
                        .disabled(!vm.isConnected || vm.isBusy || vm.disabledPackageSet.contains(pkg))
                        .contextMenu {
                            Button("隐藏手机快捷入口", systemImage: "eye.slash") { vm.hideShortcut(pkg, hidden: true) }
                            Button("移出常用应用", systemImage: "star.slash") { vm.toggleShortcut(pkg) }
                        }
                    }
                }
            }
            if !vm.hiddenShortcuts.isEmpty {
                DisclosureGroup("已隐藏的手机快捷入口（\(vm.hiddenShortcuts.count)）") {
                    ForEach(vm.hiddenShortcuts, id: \.self) { pkg in
                        HStack {
                            Text(PackageInfo.meta(for: pkg).name).font(.caption)
                            Spacer()
                            Button("恢复") { vm.hideShortcut(pkg, hidden: false) }
                                .font(.caption.weight(.medium)).foregroundStyle(.mint)
                        }
                    }
                }.font(.subheadline)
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
                Button { vm.toggleShortcut(pkg) } label: {
                    Image(systemName: vm.shortcutPackages.contains(pkg) ? "star.fill" : "star")
                        .foregroundStyle(vm.shortcutPackages.contains(pkg) ? Color.mint : Color.secondary)
                        .padding(8)
                }
                .accessibilityLabel(vm.shortcutPackages.contains(pkg) ? "移出常用应用" : "加入常用应用")
            }
            HStack(spacing: 8) {
                miniAction("打开", "play.fill", .cyan) { vm.packageAction(pkg, "launch") }
                miniAction("停用", "pause.circle.fill", .orange) { pendingAction = (pkg, "disable") }
                    .disabled(TVViewModel.isProtectedPackage(pkg) || vm.desktopReport?.protectedPackages.contains(pkg) == true)
                miniAction("启用", "checkmark.circle.fill", .green) { vm.packageAction(pkg, "enable") }
                miniAction("卸载", "trash.fill", .red) { pendingAction = (pkg, "uninstall") }
                    .disabled(TVViewModel.isProtectedPackage(pkg) || vm.desktopReport?.protectedPackages.contains(pkg) == true)
                miniAction("恢复", "arrow.uturn.backward.circle.fill", .purple) { vm.packageAction(pkg, "restore") }
            }
            .disabled(!vm.isConnected || vm.isBusy)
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


}
