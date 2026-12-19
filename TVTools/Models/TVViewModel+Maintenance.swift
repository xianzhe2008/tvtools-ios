import SwiftUI
import UIKit
import CryptoKit

extension TVViewModel {
    func loadStorage() {
        guard isConnected, !isBusy else { return }
        isBusy = true
        Task {
            var rows: [(String, Double, String)] = []
            for (label, path) in [("数据分区", "/data"), ("系统分区", "/system"), ("缓存分区", "/cache")] {
                // Android 9 老固件 df 输出会换行/列名不同：全量 token 化，
                // 找「总量 已用 可用 百分比%」数字序列，不按固定列号硬套
                guard let out = try? await client.shell("df -k \(path)") else { continue }
                let tokens = out.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
                var parsed: (total: Double, used: Double, pct: String)? = nil
                if tokens.count >= 4 {
                    for i in 0...(tokens.count - 4) {
                        if let total = Double(tokens[i]), let used = Double(tokens[i + 1]),
                           Double(tokens[i + 2]) != nil, tokens[i + 3].hasSuffix("%"), total > 0 {
                            parsed = (total, used, tokens[i + 3])
                            break
                        }
                    }
                }
                if let p = parsed {
                    let gb = { (kb: Double) in String(format: "%.1fG", kb / 1048576) }
                    rows.append((label, p.used / p.total, "\(gb(p.used)) / \(gb(p.total)) · \(p.pct)"))
                } else {
                    appendLog("\(label) df 解析失败，电视原始输出: \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
                }
            }
            storageRows = rows
            appendLog(rows.isEmpty ? "存储读取失败" : "存储详情已更新")
            isBusy = false
        }
    }
    func addFavorite() {
        let c = command.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty, !favorites.contains(c) else { return }
        favorites.append(c)
        UserDefaults.standard.set(favorites, forKey: "fav_cmds")
    }
    func removeFavorite(_ c: String) {
        favorites.removeAll { $0 == c }
        UserDefaults.standard.set(favorites, forKey: "fav_cmds")
    }
    func openTVSettings(home: Bool = false) {
        guard isConnected, !isBusy, !sendingSettings else { return }
        sendingSettings = true
        settingsNote = home ? "正在请求主页选择…" : "正在发送设置键…"
        Task {
            defer { sendingSettings = false }
            do {
                let command = home ? "am start -a android.settings.HOME_SETTINGS" : "input keyevent 176"
                let answer = try await client.shellOnce(command)
                appendLog("设置请求 \(answer.prefix(160))")
                settingsNote = home
                    ? "请在电视上选择主页。如果没有弹窗，请手动进入设置 → 默认应用 → 主页。"
                    : "设置键已发送。若无响应，请用电视遥控器打开设置。"
            } catch {
                settingsNote = "设置请求未确认，请用电视遥控器打开。"
            }
        }
    }

    func maintenance(_ kind: String) {
        switch kind {
        case "trim": shellLogged("pm trim-caches 1024M", label: "清理缓存")
        case "reboot": shellLogged("reboot", label: "重启电视")
        case "home": keyEvent(3, "主页")
        case "settings": openTVSettings()
        default: break
        }
    }
}
