import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ContentView {
    var remoteTab: some View {
        RemoteSurface(vm: vm, connect: { tab = 0 }) { remoteExtras }
    }

    var remoteExtras: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                panel {
                    SectionHeader(title: "电视设置")
                    HStack {
                        GhostButton(title: "网络设置", symbol: "wifi", disabled: !vm.isConnected || vm.isBusy) {
                            vm.shellLogged("am start -a android.settings.WIFI_SETTINGS", label: "网络设置启动请求")
                        }
                        GhostButton(title: "系统设置", symbol: "gearshape", disabled: !vm.isConnected || vm.isBusy) {
                            vm.openTVSettings()
                        }
                    }
                    if !vm.settingsNote.isEmpty { Text(vm.settingsNote).font(.caption) }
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


}

private struct RemoteSurface<Extras: View>: View {
    @ObservedObject var vm: TVViewModel
    let connect: () -> Void
    let extras: () -> Extras
    @State private var showTools = false
    @State private var powerPrompt = false
    @AppStorage("tvtools.remote.touch") private var touch = false
    @AppStorage("tvtools.remote.right") private var right = true

    var body: some View {
        GeometryReader { geo in
            let short = geo.size.height < 515
            let gap: CGFloat = geo.size.height < 402 ? 5 : (short ? 8 : 13)
            let key: CGFloat = short ? 46 : 58
            let reserved: CGFloat = !short && geo.size.height >= 558 ? 42 : 0
            let available: CGFloat = geo.size.height - (3 * key) - (5 * gap) - 56 - reserved
            let deck: CGFloat = max(154, min(318, geo.size.width - 32, available))
            VStack(spacing: gap) {
                controlsHeader
                Spacer(minLength: 0)
                if reserved > 0 && !vm.settingsNote.isEmpty {
                    Text(vm.settingsNote).font(.caption).foregroundStyle(.secondary).lineLimit(2).frame(maxHeight: 28)
                }
                HStack(spacing: 10) {
                    remoteKey("音量减", "speaker.minus.fill", 25, height: key, repeatable: true)
                    remoteKey("静音", "speaker.slash.fill", 164, height: key)
                    remoteKey("音量加", "speaker.plus.fill", 24, height: key, repeatable: true)
                }
                Group {
                    if touch && vm.isConnected {
                        ThumbTrackpad(send: send)
                    } else {
                        pad(size: deck)
                    }
                }.frame(width: deck, height: deck)
                .disabled(!vm.isConnected).opacity(vm.isConnected ? 1 : 0.45)
                HStack(spacing: 10) {
                    if !right { backKey(key) }
                    remoteKey("菜单", "line.3.horizontal", 82, height: key, caption: true)
                    remoteKey("主页", "house.fill", 3, height: key, caption: true)
                    if right { backKey(key) }
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 16).padding(.bottom, geo.size.height < 402 ? 4 : 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .confirmationDialog("切换电视电源？", isPresented: $powerPrompt, titleVisibility: .visible) {
            Button("发送电源键", role: .destructive) { send(26, "电源") }
            Button("取消", role: .cancel) {}
        } message: { Text("电视待机后，手机可能无法再次唤醒它。") }
        .sheet(isPresented: $showTools) {
            NavigationStack {
                VStack {
                    Picker("常用手", selection: $right) {
                        Text("返回键靠左").tag(false)
                        Text("返回键靠右").tag(true)
                    }.pickerStyle(.segmented).padding(.horizontal)
                    extras()
                }
                .navigationTitle("遥控工具").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { showTools = false } }
                }
            }.preferredColorScheme(.dark)
        }
    }

    @ViewBuilder private var controlsHeader: some View {
                HStack(spacing: 10) {
                    Button { powerPrompt = true } label: {
                        Image(systemName: "power").font(.title3.bold()).foregroundStyle(.red)
                            .frame(width: 48, height: 48)
                            .background(Color.red.opacity(0.13), in: Circle())
                            .contentShape(Circle())
                    }.accessibilityLabel("电视电源").disabled(!vm.isConnected)
                    Spacer()
                    Button { showTools = true } label: {
                        Label("工具", systemImage: "slider.horizontal.3").font(.subheadline.bold())
                            .padding(.horizontal, 16).frame(height: 46)
                            .background(.white.opacity(0.09), in: Capsule())
                    }
                    Button { vm.openTVSettings() } label: {
                        Image(systemName: "gearshape.fill").font(.title3)
                            .frame(width: 48, height: 48)
                            .background(.white.opacity(0.09), in: Circle())
                    }.accessibilityLabel("电视设置")
                        .disabled(!vm.isConnected || vm.isBusy || vm.sendingSettings)
                }
                if !vm.isConnected {
                    Button("连接电视") { connect() }.frame(minHeight: 38).foregroundStyle(.mint)
                } else {
                    Picker("操作方式", selection: $touch) {
                        Text("方向键").tag(false)
                        Text("触控板").tag(true)
                    }.pickerStyle(.segmented).frame(maxWidth: 285)
                }
    }

    private func send(_ code: Int, _ name: String) {
        guard vm.isConnected else { return }
        if [19,20,21,22,24,25].contains(code), vm.keyDraining { return }
        vm.keyEvent(code, name)
    }

    private func backKey(_ height: CGFloat) -> some View {
        remoteKey("返回", "arrow.uturn.backward", 4, height: height, caption: true, accent: true)
    }

    private func remoteKey(_ title: String, _ icon: String, _ code: Int, height: CGFloat,
                           repeatable: Bool = false, caption: Bool = false, accent: Bool = false) -> some View {
        Button { send(code, title) } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: caption ? 19 : 23, weight: .semibold))
                if caption { Text(title).font(.system(size: 12, weight: .medium)) }
            }
            .frame(maxWidth: .infinity).frame(height: height)
            .foregroundStyle(accent ? Color.mint : Color.white)
            .background(accent ? Color.mint.opacity(0.16) : Color.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title).buttonRepeatBehavior(repeatable ? .enabled : .disabled)
        .buttonStyle(LiquidPress()).disabled(!vm.isConnected).opacity(vm.isConnected ? 1 : 0.45)
    }

    private func pad(size: CGFloat) -> some View {
        let space: CGFloat = size < 220 ? 5 : 9
        let edge = (size - space * 2) * 0.306
        let center = size - 2 * (edge + space)
        return VStack(spacing: space) {
            arrow("上", "chevron.up", 19, size * 0.56, edge)
            HStack(spacing: space) {
                arrow("左", "chevron.left", 21, edge, center)
                Button { send(23, "确认") } label: {
                    Text("确认").font(.system(size: min(22, center / 3), weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: center, height: center)
                        .background(LinearGradient(colors: [.mint, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.35)))
                        .contentShape(Rectangle())
                }.buttonStyle(LiquidPress(cornerRadius: center / 2))
                arrow("右", "chevron.right", 22, edge, center)
            }
            arrow("下", "chevron.down", 20, size * 0.56, edge)
        }
        .background(Circle().fill(.white.opacity(0.035)))
    }

    private func arrow(_ title: String, _ icon: String, _ code: Int, _ w: CGFloat, _ h: CGFloat) -> some View {
        Button { send(code, title) } label: {
            Image(systemName: icon).font(.system(size: 25, weight: .semibold))
                .frame(width: w, height: h)
                .background(.white.opacity(0.105), in: RoundedRectangle(cornerRadius: min(w,h) * 0.39))
                .contentShape(Rectangle())
        }
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(title)
        .buttonStyle(LiquidPress(cornerRadius: min(w,h) * 0.39))
    }
}

private struct ThumbTrackpad: View {
    let send: (Int, String) -> Void
    @GestureState private var offset = CGSize.zero
    @State private var feedback = 0
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 36).fill(.white.opacity(0.08))
            RoundedRectangle(cornerRadius: 36).stroke(.mint.opacity(0.25))
            VStack(spacing: 12) {
                Image(systemName: "hand.draw.fill").font(.largeTitle)
                    .foregroundStyle(.mint)
                    .offset(x: min(30, max(-30, offset.width * 0.35)),
                            y: min(30, max(-30, offset.height * 0.35)))
                Text("滑动方向 · 轻点确认").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($offset) { value, state, _ in state = value.translation }
            .onEnded { value in
                guard let command = RemoteGesture.command(x: value.translation.width, y: value.translation.height) else { return }
                send(command.0, command.1)
                feedback += 1
            })
        .sensoryFeedback(.selection, trigger: feedback)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("触控板")
        .accessibilityAction { send(23, "确认") }
        .accessibilityAction(named: Text("上")) { send(19, "上") }
        .accessibilityAction(named: Text("下")) { send(20, "下") }
        .accessibilityAction(named: Text("左")) { send(21, "左") }
        .accessibilityAction(named: Text("右")) { send(22, "右") }
    }
}
