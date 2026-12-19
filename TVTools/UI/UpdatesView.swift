import SwiftUI

extension ContentView {
    var updatesPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("云端更新", systemImage: "icloud.and.arrow.down").font(.headline)
                Spacer()
                if vm.checkingUpdates { ProgressView() }
                Button("检查更新") { Task { await vm.checkUpdates(manual: true) } }
                    .buttonStyle(.bordered).disabled(vm.checkingUpdates)
            }
            Text("当前 \(AuthorNotice.version)  ·  规则 \(vm.feed?.revision ?? 0)  ·  \(vm.updateNote)")
                .font(.caption).foregroundStyle(.secondary)
            if let feed = vm.feed, vm.hasUpdate {
                Text("新版 \(feed.version) · \(ByteCountFormatter.string(fromByteCount: Int64(feed.bytes), countStyle: .file))").bold()
                Text(feed.notes).font(.footnote)
                Link("下载新版 IPA", destination: feed.ipa).buttonStyle(.borderedProminent).tint(.mint)
                Text("SHA-256  \(feed.sha256)").font(.caption2.monospaced()).textSelection(.enabled)
            }
            Toggle("自动检查更新", isOn: $autoUpdate).tint(.mint)
            Text("启动时检查，每 6 小时最多自动更新一次。同步内置软件版本和安装规则。客户端升级需要重新签名，电视应用由你选择安装。")
                .font(.caption).foregroundStyle(.secondary)
            Link("打开官方下载页", destination: UpdateFeed.base).font(.footnote).foregroundStyle(.mint)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).glassPanel()
    }
    var displayPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("电视常显与唤醒", systemImage: "sun.max").font(.headline)
            ForEach([DisplayOption.ambient, .awake]) { option in
                HStack {
                    Text(option.rawValue).font(.subheadline)
                    Spacer()
                    Button("开启") { vm.displaySetting(option, enabled: true) }
                    Button("关闭") { vm.displaySetting(option, enabled: false) }
                }.buttonStyle(.bordered).disabled(!vm.isConnected || vm.isBusy || vm.sendingSettings)
            }
            Text("AOD 需要固件支持，关机或断电时无法显示。保持唤醒只影响交流供电时的自动休眠，部分电视会忽略。持续显示可能耗电或产生残影，用完请关闭。")
                .font(.caption).foregroundStyle(.secondary)
            if !vm.displayNote.isEmpty { Text(vm.displayNote).font(.footnote).foregroundStyle(.mint) }
            Button("打开电视显示设置") { vm.openPanel(.display) }
                .buttonStyle(.bordered).disabled(!vm.isConnected || vm.isBusy || vm.sendingSettings)
        }.padding(16).glassPanel()
    }
    var tvInstallOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                ForEach([TVViewModel.TVPanel.sources, .security, .developer]) { panel in
                    Button(panel.rawValue) { vm.openPanel(panel) }
                }
            } label: {
                Label("电视安装设置", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }.buttonStyle(.bordered).tint(.mint)
                .disabled(vm.isBusy || vm.sendingSettings || !vm.isConnected)
            if !vm.settingsNote.isEmpty { Text(vm.settingsNote).font(.footnote).foregroundStyle(.mint) }
        }
    }
}
