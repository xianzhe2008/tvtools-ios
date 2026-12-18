import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class TVViewModel: ObservableObject {
    @Published var ipAddress = ""
    @Published var status = "未连接"
    @Published var isConnected = false
    @Published var isBusy = false
    @Published var log = ""
    @Published var command = ""
    @Published var packages: [String] = []
    @Published var searchText = ""

    let client = ADBClient()

    var filteredPackages: [String] {
        if searchText.isEmpty { return packages }
        return packages.filter { $0.localizedCaseInsensitiveContains(searchText) }
    }

    func appendLog(_ text: String) {
        log += text.hasSuffix("\n") ? text : text + "\n"
    }

    func connect() {
        let host = ipAddress.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            appendLog("先填电视 IP（电视 设置 → 关于 → 状态 里看）")
            return
        }
        isBusy = true
        status = "连接中…电视若弹授权框，用遥控器点允许并勾选一律允许"
        Task {
            do {
                try await client.connect(host: host)
                isConnected = true
                status = "已连接 \(host):5555"
                appendLog("连接成功，设备信息: \(client.deviceBanner)")
            } catch {
                isConnected = false
                status = "连接失败"
                appendLog("连接失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }

    func disconnect() {
        client.disconnect()
        isConnected = false
        status = "未连接"
        appendLog("已断开。用完记得在电视上关掉网络调试/ADB。")
    }

    func runCommand() {
        let cmd = command.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty else { return }
        isBusy = true
        appendLog("$ \(cmd)")
        Task {
            do {
                let output = try await client.shell(cmd)
                appendLog(output.isEmpty ? "(无输出)" : output)
            } catch {
                appendLog("执行失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }

    func loadPackages() {
        isBusy = true
        Task {
            do {
                let output = try await client.shell("pm list packages")
                packages = output
                    .split(separator: "\n")
                    .map { $0.replacingOccurrences(of: "package:", with: "").trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .sorted()
                appendLog("共 \(packages.count) 个包")
            } catch {
                appendLog("列包失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }

    func disablePackage(_ package: String) {
        runPackageAction("pm disable-user --user 0 \(package)", label: "停用 \(package)")
    }

    func uninstallPackage(_ package: String) {
        runPackageAction("pm uninstall --user 0 \(package)", label: "卸载 \(package)")
    }

    private func runPackageAction(_ cmd: String, label: String) {
        isBusy = true
        appendLog("$ \(cmd)")
        Task {
            do {
                let output = try await client.shell(cmd)
                appendLog("\(label) 结果: \(output.isEmpty ? "(无输出)" : output)")
                if output.contains("Success") || output.contains("disabled") {
                    loadPackages()
                }
            } catch {
                appendLog("\(label) 失败: \(error.localizedDescription)")
            }
            isBusy = false
        }
    }

    func installAPK(url: URL) {
        isBusy = true
        let fileName = url.lastPathComponent
        let remotePath = "/data/local/tmp/\(fileName)"
        appendLog("推送 \(fileName) 到 \(remotePath) …")
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                // 先拷到临时目录，避免安全作用域在异步期间失效
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: tempURL)
                try FileManager.default.copyItem(at: url, to: tempURL)
                try await client.pushFile(localURL: tempURL, remotePath: remotePath) { [weak self] fraction in
                    Task { @MainActor in
                        self?.status = "推送中 \(Int(fraction * 100))%"
                    }
                }
                appendLog("推送完成，开始安装…电视若弹确认框，用遥控器点继续安装")
                let output = try await client.shell("pm install -r \(remotePath)")
                appendLog("安装结果: \(output.isEmpty ? "(无输出)" : output)")
                status = "已连接"
            } catch {
                appendLog("安装失败: \(error.localizedDescription)")
                status = "已连接"
            }
            isBusy = false
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = TVViewModel()
    @State private var showingFilePicker = false
    @State private var pendingDisable: String?
    @State private var pendingUninstall: String?

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("连接电视")) {
                    HStack {
                        TextField("电视 IP，如 192.168.1.10", text: $vm.ipAddress)
                            .keyboardType(.numbersAndPunctuation)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        if vm.isConnected {
                            Button("断开") { vm.disconnect() }
                        } else {
                            Button("连接") { vm.connect() }
                                .disabled(vm.isBusy)
                        }
                    }
                    Text(vm.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("前提：手机和电视同一 Wi-Fi；电视已打开网络调试/ADB（5555 端口）。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Shell 命令")) {
                    HStack {
                        TextField("如 getprop ro.product.model", text: $vm.command)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button("执行") { vm.runCommand() }
                            .disabled(!vm.isConnected || vm.isBusy)
                    }
                }

                Section(header: Text("已装应用")) {
                    Button("列出全部包名") { vm.loadPackages() }
                        .disabled(!vm.isConnected || vm.isBusy)
                    if !vm.packages.isEmpty {
                        TextField("搜索包名", text: $vm.searchText)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                    ForEach(vm.filteredPackages, id: \.self) { package in
                        HStack {
                            Text(package)
                                .font(.system(.footnote, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Button("停用") { pendingDisable = package }
                                .font(.footnote)
                                .disabled(vm.isBusy)
                            Button("卸载") { pendingUninstall = package }
                                .font(.footnote)
                                .foregroundColor(.red)
                                .disabled(vm.isBusy)
                        }
                    }
                }

                Section(header: Text("安装 APK")) {
                    Button("选择 APK 推送并安装") { showingFilePicker = true }
                        .disabled(!vm.isConnected || vm.isBusy)
                    Text("文件先推到 /data/local/tmp/，再 pm install -r 安装。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("日志")) {
                    Text(vm.log.isEmpty ? "（暂无）" : vm.log)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("TV 桌面工具")
            .fileImporter(
                isPresented: $showingFilePicker,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    vm.installAPK(url: url)
                }
            }
            .alert("确认停用？", isPresented: Binding(
                get: { pendingDisable != nil },
                set: { if !$0 { pendingDisable = nil } }
            )) {
                Button("取消", role: .cancel) { pendingDisable = nil }
                Button("停用", role: .destructive) {
                    if let package = pendingDisable { vm.disablePackage(package) }
                    pendingDisable = nil
                }
            } message: {
                Text("将停用 \(pendingDisable ?? "")。警告：如果这是电视唯一的原厂桌面，停用后主页键无处可去，屏幕会黑、反复闪，严重时只能刷机。小米等机型尤其不要动原厂桌面。先装好替代桌面再动它。")
            }
            .alert("确认卸载？", isPresented: Binding(
                get: { pendingUninstall != nil },
                set: { if !$0 { pendingUninstall = nil } }
            )) {
                Button("取消", role: .cancel) { pendingUninstall = nil }
                Button("卸载", role: .destructive) {
                    if let package = pendingUninstall { vm.uninstallPackage(package) }
                    pendingUninstall = nil
                }
            } message: {
                Text("将卸载 \(pendingUninstall ?? "")（用户级卸载）。警告：如果这是电视唯一的原厂桌面，卸载后会黑屏、主页键失效，严重时只能恢复出厂或刷机。系统预装包原包还在系统分区可装回；自己装的应用卸载后需重新找 APK。")
            }
        }
        .navigationViewStyle(.stack)
    }
}
