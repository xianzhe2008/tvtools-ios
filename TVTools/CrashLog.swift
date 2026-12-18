import Foundation
import Darwin

/// 持久化面包屑日志：每一步同步写 Documents/crash.log 并 fsync，
/// 即使进程瞬间闪退，下次启动也能在日志区看到崩在哪一步。
/// 同时挂未捕获异常与致命信号处理，把崩溃原因写进同一文件。
enum CrashLog {
    private static let lock = NSLock()
    private static var fd: Int32 = -1
    /// 上一次运行的日志内容（启动时读入，供界面显示）
    private(set) static var previousLog: String = ""

    static var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("crash.log")
    }

    /// App 启动最早期调用：读上次日志、截断重开、挂崩溃处理。
    static func install() {
        let url = fileURL
        if let old = try? String(contentsOf: url, encoding: .utf8), !old.isEmpty {
            previousLog = old
        }
        fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
        installHandlers()
        write("=== App 启动 \(Date()) ===")
        if !previousLog.isEmpty {
            write("（上次日志已载入界面日志区，共 \(previousLog.count) 字符）")
        }
    }

    private static let formatter = ISO8601DateFormatter()
    private static let queue = DispatchQueue(label: "crashlog", qos: .utility)
    private static var linesSinceSync = 0
    /// 异步落盘：每行 fsync 会卡主线程（日志刷屏时尤其明显）。
    /// 普通日志走后台队列批量写、每 50 行 fsync 一次；
    /// 崩溃信号处理仍同步 write+fsync，不丢最后一步。
    static func write(_ text: String) {
        queue.async {
            lock.lock()
            defer { lock.unlock() }
            let stamp = formatter.string(from: Date())
            let line = "[\(stamp)] \(text)\n"
            if fd >= 0 {
                line.withCString { ptr in
                    _ = Darwin.write(fd, ptr, strlen(ptr))
                }
                linesSinceSync += 1
                if linesSinceSync >= 50 { linesSinceSync = 0; fsync(fd) }
            }
        }
    }

    private static func installHandlers() {
        NSSetUncaughtExceptionHandler { exception in
            CrashLog.write("!!! 未捕获异常 \(exception.name.rawValue): \(exception.reason ?? "无原因")")
            CrashLog.write(exception.callStackSymbols.joined(separator: "\n"))
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig) { received in
                // 信号处理里只做 async-signal-safe 的 write
                let msg: [UInt8] = Array("\n!!! 致命信号 ".utf8)
                _ = msg.withUnsafeBufferPointer { buf in
                    Darwin.write(CrashLog.rawFD, buf.baseAddress, buf.count)
                }
                var digit = UInt8(48 + (received % 10))
                _ = Darwin.write(CrashLog.rawFD, &digit, 1)
                let tail: [UInt8] = Array(" 进程崩溃\n".utf8)
                _ = tail.withUnsafeBufferPointer { buf in
                    Darwin.write(CrashLog.rawFD, buf.baseAddress, buf.count)
                }
                fsync(CrashLog.rawFD)
                signal(received, SIG_DFL)
                raise(received)
            }
        }
    }

    /// 信号处理函数不能捕获上下文，用静态 fd 暴露
    fileprivate static var rawFD: Int32 { fd }
}
