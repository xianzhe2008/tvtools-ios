import SwiftUI

@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var text = ""
    private var pendingText = ""
    private var flushScheduled = false

    func append(_ line: String) {
        pendingText += line.hasSuffix("\n") ? line : line + "\n"
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.flushScheduled = false
            guard !self.pendingText.isEmpty else { return }
            self.text += self.pendingText
            self.pendingText = ""
            // UI 只渲染最近 8K 字符；完整面包屑日志仍异步写入 crash.log。
            if self.text.count > 12_000 { self.text = String(self.text.suffix(8_000)) }
        }
    }

    func replace(_ value: String) {
        pendingText = ""
        text = value
    }

    func clear() {
        pendingText = ""
        text = ""
    }
}
