import SwiftUI
import UniformTypeIdentifiers

struct APKFolderView: View {
    @ObservedObject var vm: TVViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var directory: URL?
    @State private var entries: [APKFolder.Entry] = []
    @State private var error = ""
    @State private var pending: APKFolder.Entry?
    @State private var loading = false
    @State private var generation = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section("无需选择灰色 APK 文件") {
                    Text("1. 在「文件」App 找到 APK，建议把它下载或存到「我的 iPhone」或 iCloud Drive 的「下载」文件夹。")
                    Text("2. 点击「选择 APK 所在文件夹」，浏览到该文件夹，再点右上角「打开」。不需要点灰色的 APK 文件。")
                    Text("3. 返回后从下方列表选中 APK，确认才会校验安装。")
                    Button {
                        picking = true
                    } label: {
                        Label("选择 APK 所在文件夹", systemImage: "folder.badge.plus")
                    }.disabled(loading)
                    if let directory {
                        Text("当前目录：\(directory.lastPathComponent)").foregroundStyle(.secondary)
                        Button("刷新 APK 列表") { refresh(directory) }.disabled(loading)
                    }
                }
                Section("目录中的 APK") {
                    if loading { ProgressView("读取文件列表…") }
                    if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                    if !loading && entries.isEmpty {
                        Text(directory == nil ? "尚未选择文件夹" : "未发现 APK。请确认文件完整下载，且位于当前文件夹（不是子文件夹）。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(entries) { entry in
                        Button { pending = entry } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.url.lastPathComponent).font(.headline)
                                if let bytes = entry.bytes {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.disabled(!vm.isConnected || vm.isBusy)
                    }
                    if !vm.isConnected {
                        Text("已可浏览文件；安装前请连接电视。").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("本地 APK 导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let folder = urls.first { directory = folder; refresh(folder) }
                case .failure(let failure):
                    let ns = failure as NSError
                    if ns.domain != NSCocoaErrorDomain || ns.code != NSUserCancelledError {
                        error = "文件夹无法打开：\(failure.localizedDescription)"
                    }
                }
            }
            .alert("校验并安装到电视？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button("取消", role: .cancel) { pending = nil }
                Button("校验并安装") {
                    if let pending, let directory {
                        vm.installAPK(url: pending.url, folder: directory)
                        self.pending = nil
                        dismiss()
                    }
                }
            } message: {
                Text((pending?.url.lastPathComponent ?? "") + "\n确认来源可信。校验通过后才发往电视，系统最终决定是否允许安装。")
            }
        }
    }

    private func refresh(_ folder: URL) {
        entries = []
        error = ""
        loading = true
        let token = UUID()
        generation = token
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try APKFolder.list(folder) }
            }.value
            guard generation == token else { return }
            loading = false
            switch result {
            case .success(let found): entries = found
            case .failure(let failure): error = "无法读取目录：\(failure.localizedDescription)。请重新选择文件夹。"
            }
        }
    }
}
