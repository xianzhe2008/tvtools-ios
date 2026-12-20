import Foundation

extension TVViewModel {
    static let feedKey = "tvtools.feed.v1"
    static var buildNumber: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 34 }
    var hasUpdate: Bool { (feed?.build ?? 0) > Self.buildNumber }
    var storeItems: [StoreItem] { StoreItem.items.map { feed?.apply($0) ?? $0 } }
    func checkUpdates(manual: Bool = false) async {
        guard !checkingUpdates else { return }
        let defaults = UserDefaults.standard
        let last = defaults.double(forKey: "tvtools.feed.last")
        if !manual && feed != nil && (0..<21600).contains(Date().timeIntervalSince1970 - last) { return }
        checkingUpdates = true
        defer { checkingUpdates = false }
        do {
            let url = UpdateFeed.endpoint
            let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let (stream, response) = try await URLSession.shared.bytes(for: req)
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
                  response.expectedContentLength <= 65536 else { throw URLError(.badServerResponse) }
            let data = try await Self.readFeed(stream)
            try Task.checkCancellation()
            let new = try UpdateFeed.decode(data, minimum: feed?.revision ?? 0)
            guard new.build >= (feed?.build ?? 0) else { throw URLError(.cannotParseResponse) }
            defaults.set(data, forKey: Self.feedKey)
            defaults.set(Date().timeIntervalSince1970, forKey: "tvtools.feed.last")
            feed = new
            updateNote = hasUpdate ? "有新版本可下载" : "已检查，暂无新版"
        } catch {
            if !Task.isCancelled { updateNote = feed == nil ? "暂时无法更新，使用内置配置" : "网络或清单异常，保留上次配置" }
        }
    }
    nonisolated static func readFeed(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await b in bytes {
            guard data.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(b)
        }
        return data
    }

    func displaySetting(_ option: DisplayOption, enabled: Bool) {
        guard !isBusy, !sendingSettings, let host = client.connectedHost else { return }
        isBusy = true
        displayNote = "正在检查电视支持情况…"
        Task {
            defer { isBusy = false; syncConnection() }
            do {
                let read = "settings get " + option.key
                let old = try await client.shell(read).trimmingCharacters(in: .whitespacesAndNewlines)
                var support = ""
                if option == .ambient {
                    support = try await client.shell("cmd overlay lookup android android:bool/config_dozeAlwaysOnDisplayAvailable").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                guard let next = option.next(old, enabled: enabled, capability: support) else {
                    displayNote = "无法确认电视支持「\(option.rawValue)」，没有写入。可查看电视显示设置。"
                    return
                }
                guard client.connectedHost == host else { throw ADBError.notConnected }
                if String(next) != old {
                    let reply = try await client.shellOnce("settings put \(option.key) \(next)")
                    if !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        appendLog("电视显示设置 \(reply.prefix(160))")
                    }
                }
                let actual = try await client.shell(read).trimmingCharacters(in: .whitespacesAndNewlines)
                guard client.connectedHost == host, actual == String(next) else {
                    displayNote = "电视未确认保存「\(option.rawValue)」，请检查系统设置。"
                    return
                }
                displayNote = "\(option.rawValue) · 已读回\(enabled ? "开启" : "关闭")值。实际显示效果取决于电视固件。"
                appendLog(displayNote)
            } catch {
                displayNote = "设置结果未确认，请重连后检查。"
                appendLog("显示设置 \(error.localizedDescription)")
            }
        }
    }

    enum TVPanel: String, CaseIterable, Identifiable {
        case sources = "安装未知应用", security = "安全设置", developer = "开发者选项", display = "显示设置"
        var id: String { rawValue }
        var action: String {
            switch self {
            case .sources: return "MANAGE_UNKNOWN_APP_SOURCES"
            case .security: return "SECURITY_SETTINGS"
            case .developer: return "APPLICATION_DEVELOPMENT_SETTINGS"
            case .display: return "DISPLAY_SETTINGS"
            }
        }
    }
    func openPanel(_ panel: TVPanel) {
        guard isConnected, !isBusy, !sendingSettings else { return }
        sendingSettings = true
        settingsNote = "正在打开\(panel.rawValue)…"
        Task {
            defer { sendingSettings = false; syncConnection() }
            do {
                let response = try await client.shellOnce("am start -W -a android.settings." + panel.action, timeout: 12)
                appendLog("\(panel.rawValue) \(response.prefix(180))")
                if DeliveryPolicy.installerError(response) {
                    settingsNote = "电视未提供这个入口，请从电视系统设置手动查找。"
                } else {
                    settingsNote = "已请求打开\(panel.rawValue)，请在电视上确认。"
                }
            } catch { settingsNote = "未确认打开，请使用电视遥控器检查设置。" }
        }
    }
}
