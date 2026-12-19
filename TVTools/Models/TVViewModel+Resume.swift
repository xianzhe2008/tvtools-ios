import SwiftUI
import UIKit

extension TVViewModel {
    func finishBackgroundTime() {
        let id = backgroundTime
        backgroundTime = .invalid
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .background {
            resumeTask?.cancel()
            needsResume = sessionHost != nil
            if isBusy && !installPhase.isEmpty && backgroundTime == .invalid {
                backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "Finish TV transfer") { [weak self] in
                    Task { @MainActor in self?.finishBackgroundTime() }
                }
            }
            return
        }
        guard phase == .active else { return }
        finishBackgroundTime()
        guard needsResume, let host = sessionHost else { return }
        needsResume = false
        resumeTask = Task { [weak self] in
            guard let self else { return }
            while isBusy || sendingSettings || keyDraining {
                do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            }
            guard !Task.isCancelled, sessionHost == host else { return }
            if !client.isConnected { connect(to: host); return }
            isBusy = true
            do {
                let reply = try await client.shellOnce("echo TVTOOLS_READY", timeout: 4)
                guard reply.trimmingCharacters(in: .whitespacesAndNewlines) == "TVTOOLS_READY",
                      client.connectedHost == host else { throw ADBError.notConnected }
                syncConnection()
                if pendingDelivery && installSubmitted { await readDeliveryResult() }
                isBusy = false
            } catch {
                isBusy = false
                guard !Task.isCancelled, sessionHost == host else { return }
                appendLog("返回前台，连接已失效，尝试恢复原电视")
                connect(to: host)
            }
        }
    }
}
