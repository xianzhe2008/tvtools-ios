import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension ContentView {
    // MARK: 遥控页
    var remoteTab: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 16) {
                panel {
                    SectionHeader(title: "遥控器", subtitle: vm.isConnected ? "按键直达电视" : "先连接电视才能用")
                    if !vm.settingsNote.isEmpty { Text(vm.settingsNote).font(.caption).foregroundStyle(.mint) }
                    dpad.frame(maxWidth: .infinity).padding(.vertical, 6)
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
                    HStack(spacing: 10) {
                        GhostButton(title: "网络设置", symbol: "wifi", disabled: !vm.isConnected || vm.isBusy) {
                            vm.shellLogged("am start -a android.settings.WIFI_SETTINGS", label: "网络设置启动请求")
                        }
                        GhostButton(title: "系统设置", symbol: "gearshape", disabled: !vm.isConnected || vm.isBusy) {
                            vm.openTVSettings()
                        }
                    }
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
                    .background(LinearGradient(colors: [.teal, .mint.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 0.9))
                    .shadow(color: .teal.opacity(0.30), radius: 16, y: 7)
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


}
