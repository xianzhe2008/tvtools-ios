import SwiftUI
import UIKit
import CryptoKit

extension TVViewModel {
    func keyEvent(_ code: Int, _ name: String) {
        guard isConnected else { return }
        if code == 176 { openTVSettings(); return }
        // 按键先入队合并：连按方向键攒成一批，经长连接 shell 流一次发出，
        // 不再每键新建 ADB 流等进程退出（老电视上每键慢几百毫秒）。
        pendingKeys.append((code, name))
        guard !keyDraining else { return }
        keyDraining = true
        Task {
            while !pendingKeys.isEmpty {
                try? await Task.sleep(nanoseconds: 30_000_000)
                let batch = pendingKeys
                pendingKeys = []
                do {
                    try await client.sendKeys(batch.map { $0.0 })
                    let names = batch.map { $0.1 }
                    appendLog("遥控: " + (names.count > 4
                        ? "\(names.prefix(4).joined(separator: " "))…共\(names.count)键"
                        : names.joined(separator: " ")))
                } catch { appendLog("遥控失败: \(error.localizedDescription)") }
            }
            keyDraining = false
        }
    }
    func takeScreenshot() {
        guard !isBusy, isConnected else { return }
        isBusy = true
        Task {
            // 路径一：screencap -p 直接流式输出 PNG，不落文件，绕开 TCL 目录权限。
            // exec 通道会把 stderr 混进来，按 PNG 头定位真正图片起点。
            for attempt in 1...2 {
                do {
                    let raw = try await client.execBinary("screencap -p")
                    if let png = Self.extractPNG(raw), let img = UIImage(data: png) {
                        screenshot = img
                        appendLog("截图已拉回 \(png.count / 1024)KB（直流通道）")
                        isBusy = false
                        return
                    }
                    appendLog("截图直流第\(attempt)次拿到 \(raw.count) 字节但不是有效 PNG: \(String(decoding: raw.prefix(80), as: UTF8.self))")
                } catch {
                    appendLog("截图直流第\(attempt)次失败: \(error.localizedDescription)")
                }
            }
            // 路径二：写 /sdcard 再拉回（/data/local/tmp 在 TCL shell 下无权限）
            do {
                let out = try await client.shell("screencap -p /sdcard/tvshot.png; ls -l /sdcard/tvshot.png")
                appendLog("截图落盘: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
                let data = try await client.pullFile(remotePath: "/sdcard/tvshot.png")
                guard let png = Self.extractPNG(data), let img = UIImage(data: png) else {
                    throw ADBError.syncFailed("拉回 \(data.count) 字节但不是有效 PNG")
                }
                screenshot = img
                appendLog("截图已拉回 \(png.count / 1024)KB（/sdcard 通道）")
            } catch { appendLog("截图失败: \(error.localizedDescription)") }
            isBusy = false
        }
    }
    /// 从可能混有报错文本的数据里切出 PNG（校验 8 字节签名）。
    static func extractPNG(_ data: Data) -> Data? {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let bytes = [UInt8](data)
        guard bytes.count > sig.count else { return nil }
        for i in 0...(bytes.count - sig.count) where Array(bytes[i..<(i + sig.count)]) == sig {
            return Data(bytes[i...])
        }
        return nil
    }
    func sendTextToTV() {
        let t = pushText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let isASCII = t.allSatisfy { $0.isASCII }
        if isASCII {
            let esc = t.replacingOccurrences(of: " ", with: "%s")
            shellLogged("input text \(shellQuote(esc))", label: "文字已发送")
        } else {
            // 中文走 ADBKeyboard 广播（电视装有该输入法时生效），并尝试 input text 兜底
            let b64 = Data(t.utf8).base64EncodedString()
            shellLogged("am broadcast -a ADB_INPUT_B64 --es msg \(shellQuote(b64)); input text \(shellQuote(t.replacingOccurrences(of: " ", with: "%s")))",
                        label: "中文已发送（若电视没上字：需在电视安装并启用 ADBKeyboard 输入法，或改发英文/拼音）")
        }
    }
    func openLinkOnTV() {
        var u = pushLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return }
        if !u.contains("://") { u = "https://" + u }
        shellLogged("am start -a android.intent.action.VIEW -d \(shellQuote(u))", label: "已在电视打开链接")
    }
    func setBrightness() {
        let v = Int(brightness)
        // 写完立刻回读验证，日志里能看出电视到底听不听系统亮度
        shellLogged("settings put system screen_brightness_mode 0; settings put system screen_brightness \(v); echo 回读模式=$(settings get system screen_brightness_mode) 回读亮度=$(settings get system screen_brightness)",
                    label: "亮度设 \(v)/255（回读一致才算生效；部分电视背光不听系统亮度）", busy: false)
    }
    func setVolume() {
        let v = Int(volume)
        // cmd media_session 是新系统命令，安卓9 报 No shell command implementation。
        // 改用 media volume（安卓9 自带），失败再 service call audio 兜底，最后回读。
        Task {
            // 新系统（SDK31+）优先 cmd media_session，老固件用 media volume
            if sdkInt >= 31 {
                let out = (try? await client.shell("cmd media_session volume --stream 3 --set \(v)")) ?? ""
                if !out.contains("No shell") && !out.lowercased().contains("error") {
                    appendLog("音量 \(v) 已设（media_session）")
                    return
                }
            }
            let out = (try? await client.shell("media volume --stream 3 --set \(v) --show")) ?? ""
            let failed = out.isEmpty || out.lowercased().contains("error")
                || out.contains("No shell") || out.contains("not found")
            if failed {
                let svc = (try? await client.shell("service call audio 3 i32 3 i32 \(v) i32 1")) ?? ""
                appendLog("音量 \(v)：media volume 不可用（\(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))），已走 service call audio: \(svc.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))")
            } else {
                appendLog("音量 \(v): \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))")
            }
        }
    }
    func sleepTimer(minutes: Int) {
        shellLogged("nohup sh -c 'sleep \(minutes * 60); input keyevent 223' >/dev/null 2>&1 & echo ok",
                    label: "\(minutes) 分钟后息屏已设定（电视重启则失效）")
    }
}
