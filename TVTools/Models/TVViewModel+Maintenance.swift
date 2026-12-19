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
    /// 从 resolve/query --brief 输出里提取组件名（pkg/.Activity 或 pkg/full.Class）。
    /// 只接受无空格、包名带点的行；排除系统选择器 ResolverActivity。
    nonisolated func parseActivityComponents(_ out: String) -> [String] {
        var result: [String] = []
        for raw in out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // dumpsys 行形如 "9a1b2c com.tcl.settings/.MainActivity filter ..."，
            // 逐词找含 "/" 的词；--brief 输出整行就是组件名，同样适用。
            for token in line.split(separator: " ") {
                let t = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"',"))
                guard t.contains("/"), !t.contains("://") else { continue }
                let parts = t.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, parts[0].contains("."), !parts[1].isEmpty,
                      parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" }),
                      parts[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "$" }),
                      !t.contains("ResolverActivity") else { continue }
                if !result.contains(t) { result.append(t) }
            }
        }
        return result
    }
    /// 电视设置：TCL x32a0 实机标准 SETTINGS 解析不到（No activity found），
    /// 改为只读多路解析候选入口，逐个启动并查前台验证。
    /// 边界：只启动系统解析器（resolve/query）返回的已导出官方入口，
    /// dumpsys 发现但解析器不返回的组件视为未确认导出，跳过不硬启动。
    func openTVSettings() {
        guard isConnected, !isBusy else { appendLog("请连接电视并等待当前任务完成"); return }
        isBusy = true
        installError = ""
        installPhase = "正在查找电视设置入口…"
        Task {
            let before = await topActivity()
            appendLog("打开电视设置：按键前前台=\(before.isEmpty ? "(查不到)" : before.prefix(140))")
            var candidates: [String] = []
            let addCandidates: @MainActor ([String], String) -> Void = { comps, source in
                for c in comps where !candidates.contains(c) {
                    // 桌面本体不是设置入口，排除，避免把灵控桌面当设置打开
                    if c.hasPrefix("com.tcl.cyberui/") { continue }
                    candidates.append(c)
                    self.appendLog("设置候选[\(source)]: \(c)")
                }
            }
            let resolve: @MainActor (String, String) async -> [String] = { label, cmd in
                let out = (try? await self.client.shell(cmd)) ?? ""
                let comps = self.parseActivityComponents(out)
                self.appendLog("解析[\(label)]: \(comps.isEmpty ? "无（\(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))）" : comps.joined(separator: ", "))")
                return comps
            }
            // 1) 全局标准入口多种 action/category（只读解析）
            addCandidates(await resolve("SETTINGS", "cmd package resolve-activity --brief -a android.settings.SETTINGS 2>/dev/null"), "SETTINGS")
            addCandidates(await resolve("SETTINGS query", "cmd package query-activities --brief -a android.settings.SETTINGS 2>/dev/null"), "SETTINGS query")
            addCandidates(await resolve("TV_SETTINGS", "cmd package resolve-activity --brief -a android.settings.TV_SETTINGS 2>/dev/null"), "TV_SETTINGS")
            // 2) 找含 settings 的包，知名包优先
            let pmOut = (try? await client.shell("pm list packages 2>/dev/null | grep -i setting")) ?? ""
            var settingPkgs = Array(DesktopParser.packages(pmOut) ?? [])
            let known = ["com.tcl.settings", "com.android.tv.settings", "com.android.settings"]
            settingPkgs.sort { a, b in
                let ia = known.firstIndex(of: a) ?? 99, ib = known.firstIndex(of: b) ?? 99
                return ia != ib ? ia < ib : a < b
            }
            // 已知包即使 grep 没扫到也纳入只读解析（解析不到自然无候选，不硬启动）
            for k in known where !settingPkgs.contains(k) { settingPkgs.append(k) }
            settingPkgs = Array(settingPkgs.prefix(6))
            appendLog("含 settings 的包: \(settingPkgs.isEmpty ? "(无)" : settingPkgs.joined(separator: ", "))")
            // 3) 每包多组合解析 + dumpsys 发现交叉验证
            for pkg in settingPkgs {
                addCandidates(await resolve("\(pkg) MAIN+LEANBACK", "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER -p \(pkg) 2>/dev/null"), "\(pkg) LEANBACK")
                addCandidates(await resolve("\(pkg) MAIN+LAUNCHER", "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p \(pkg) 2>/dev/null"), "\(pkg) LAUNCHER")
                addCandidates(await resolve("\(pkg) MAIN", "cmd package query-activities --brief -a android.intent.action.MAIN -p \(pkg) 2>/dev/null"), "\(pkg) MAIN")
                addCandidates(await resolve("\(pkg) SETTINGS", "cmd package resolve-activity --brief -a android.settings.SETTINGS -p \(pkg) 2>/dev/null"), "\(pkg) SETTINGS")
                // dumpsys 只读发现：记录该包声明的入口，与解析器结果对照；
                // 解析器没返回的只记录不启动（未确认导出）。
                let dump = (try? await client.shell("dumpsys package \(pkg) 2>/dev/null | grep -E 'android.intent.action.MAIN|LEANBACK_LAUNCHER|android.intent.category.LAUNCHER|android.settings.SETTINGS' -B 1 | head -40")) ?? ""
                let dumpComps = parseActivityComponents(dump).filter { $0.hasPrefix(pkg + "/") }
                if !dumpComps.isEmpty {
                    appendLog("dumpsys[\(pkg)] 声明入口: \(dumpComps.joined(separator: ", "))")
                    for c in dumpComps where !candidates.contains(c) {
                        // 显式组件再向解析器确认一次导出状态，确认到才加入候选
                        let check = await resolve("确认导出 \(c)", "cmd package query-activities --brief -n \(shellQuote(c)) 2>/dev/null")
                        if check.contains(c) {
                            addCandidates([c], "dumpsys+解析器确认")
                        } else {
                            appendLog("跳过 \(c)：dumpsys 有声明但解析器未返回，未确认导出，不硬启动")
                        }
                    }
                }
            }
            // 4) 逐个启动候选并查前台验证
            var failures: [String] = []
            for comp in candidates.prefix(8) {
                let pkg = String(comp.split(separator: "/").first ?? "")
                appendLog("尝试打开设置入口: \(comp)")
                let out = (try? await client.shell("am start -n \(shellQuote(comp)) --user 0")) ?? ""
                let reply = out.trimmingCharacters(in: .whitespacesAndNewlines)
                appendLog("启动回复[\(comp)]: \(reply.isEmpty ? "(无输出)" : reply.prefix(200))")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let top = await topActivity()
                appendLog("启动后前台: \(top.isEmpty ? "(查不到)" : top.prefix(160))")
                let replyError = reply.localizedCaseInsensitiveContains("error")
                    || reply.localizedCaseInsensitiveContains("exception")
                    || reply.localizedCaseInsensitiveContains("unable to resolve")
                    || reply.localizedCaseInsensitiveContains("permission denial")
                if !pkg.isEmpty, DesktopParser.foreground(top)?.package == pkg, !replyError {
                    installPhase = "电视设置已打开 ✓"
                    installError = ""
                    appendLog("电视设置已打开并经前台验证: \(comp)")
                    isBusy = false
                    return
                }
                failures.append("\(comp)：\(replyError ? String(reply.prefix(90)) : "前台未切到该包")")
            }
            installPhase = ""
            installError = candidates.isEmpty
                ? "电视设置没打开：这台电视没解析到已导出的设置入口。请用遥控器手动开：主页 → 设置（齿轮图标）→ 设备偏好设置/系统 → 安全性和限制 → 未知来源。"
                : "电视设置没打开：试了 \(min(candidates.count, 8)) 个候选入口都没切到前台（\(failures.joined(separator: "；").prefix(220))）。请用遥控器手动开：主页 → 设置（齿轮图标）→ 设备偏好设置/系统 → 安全性和限制 → 未知来源。"
            appendLog("电视设置打开失败，候选 \(candidates.count) 个全部未通过前台验证，已提示手动路径")
            isBusy = false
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
