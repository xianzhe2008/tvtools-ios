import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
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
                            PrimaryButton(title: "断开连接", symbol: "xmark.circle.fill", colors: [.red, .orange], disabled: vm.isBusy) { vm.disconnect() }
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
                            GhostButton(title: "刷新", symbol: "arrow.clockwise", disabled: vm.isBusy || !vm.isConnected) { vm.refreshDeviceInfo() }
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


}
