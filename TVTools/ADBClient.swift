import Foundation
import Network
import CryptoKit

enum ADBError: Error, LocalizedError {
    case notConnected
    case connectionFailed(String)
    case protocolError(String)
    case timeout(String)
    case syncFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接电视"
        case .connectionFailed(let m): return "连接失败: \(m)"
        case .protocolError(let m): return "ADB 协议错误: \(m)"
        case .timeout(let step): return "超时（卡在：\(step)）"
        case .syncFailed(let m): return "文件推送失败: \(m)"
        }
    }
}

struct ADBMessage {
    let command: UInt32
    let arg0: UInt32
    let arg1: UInt32
    let payload: Data
}

enum ADBCommand {
    static let cnxn: UInt32 = 0x4e58_4e43 // "CNXN"
    static let auth: UInt32 = 0x4854_5541 // "AUTH"
    static let open: UInt32 = 0x4e45_504f // "OPEN"
    static let okay: UInt32 = 0x5941_4b4f // "OKAY"
    static let wrte: UInt32 = 0x4554_5257 // "WRTE"
    static let clse: UInt32 = 0x4553_4c43 // "CLSE"
    static let known: Set<UInt32> = [cnxn, auth, open, okay, wrte, clse]

    static func name(_ command: UInt32) -> String {
        switch command {
        case cnxn: return "CNXN"
        case auth: return "AUTH"
        case open: return "OPEN"
        case okay: return "OKAY"
        case wrte: return "WRTE"
        case clse: return "CLSE"
        default: return String(format: "未知命令0x%08x", command)
        }
    }
}

/// 异步互斥锁：ADB 只有一个读等待槽，所有操作（shell/推送/拉取/按键/安装）
/// 必须串行执行。旧版并发操作会互相吃消息、报并发读取冲突、遥控变慢。
private final class AsyncMutex {
    private let lock = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if !locked { locked = true; lock.unlock(); cont.resume() }
            else { waiters.append(cont); lock.unlock() }
        }
    }
    func release() {
        lock.lock()
        if waiters.isEmpty { locked = false; lock.unlock() }
        else { let next = waiters.removeFirst(); lock.unlock(); next.resume() }
    }
}

/// 一次性续体守卫：无论状态回调、超时、取消谁先到，只 resume 一次。
/// CheckedContinuation 重复 resume 是 fatal error，这是旧版闪退的高危点之一。
private final class OnceGuard {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// 在 I/O 线程侧节流进度通知，避免每个 ADB 小数据包都唤醒主线程。
private final class TransferProgressReporter {
    private let callback: (Int64, Int64) -> Void
    private let lock = NSLock()
    private var lastSent: Int64 = -1
    private var lastTotal: Int64 = -1

    init(_ callback: @escaping (Int64, Int64) -> Void) { self.callback = callback }

    func report(_ sent: Int64, _ total: Int64) {
        let safeTotal = max(total, 0)
        let safeSent = min(max(sent, 0), safeTotal)
        lock.lock()
        let reset = safeTotal != lastTotal || safeSent == 0
        let threshold = max(Int64(64 * 1024), safeTotal / 100)
        let shouldSend = reset || lastSent < 0 || safeSent >= safeTotal || safeSent - lastSent >= threshold
        if shouldSend {
            lastSent = safeSent
            lastTotal = safeTotal
        }
        lock.unlock()
        if shouldSend { callback(safeSent, safeTotal) }
    }
}

/// ADB 无线连接客户端（TCP 5555 明文 ADB）。
/// 线程模型：所有可变状态（连接、缓冲区、等待者）只在 lock 保护下访问，
/// continuation 一律在锁外 resume 且每个等待者只被取走一次。
/// 旧版 buffer/waiters 被主线程与接收队列并发改动、disconnect 与收包同时
/// resume 同一个 continuation，点连接时可直接崩溃，本版全部串行化。
/// 任何异常（TCL 空响应、乱数据、超大长度、连接被拒、授权弹窗久等）
/// 都只抛错并写日志，绝不闪退。
final class ADBClient {
    private let queue = DispatchQueue(label: "adb.client")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var buffer = Data()
    private var generation = 0
    private var nextLocalID: UInt32 = 1
    private var connectedFlag = false
    private var banner = ""
    private var logHandler: ((String) -> Void)?
    private var stateHandler: ((Bool) -> Void)?
    /// 最近一次成功连接的目标，连接被电视掐断后命令自动重连用。
    private var lastHost: String?
    private let opMutex = AsyncMutex()
    /// 遥控长连接 shell 流：打开一次反复发 input keyevent，不每键新建流。
    private var keyLocalID: UInt32 = 0
    private var keyRemoteID: UInt32 = 0
    private var installChunk = 4096
    private var lastPort: UInt16 = 5555

    private struct Waiter {
        let id: UUID
        let count: Int
        let step: String
        let continuation: CheckedContinuation<Data, Error>
    }
    private var waiter: Waiter?

    /// 单条 ADB 消息载荷上限（我们声明 maxdata 256KB，放宽到 1MB 容忍固件差异）。
    private static let maxPayload = 1_048_576
    /// 接收缓冲区上限，防异常固件灌数据撑爆内存。
    private static let maxBuffer = 16 * 1_048_576

    var isConnected: Bool { locked { connectedFlag } }
    var connectedHost: String? { locked { connectedFlag ? lastHost : nil } }
    var deviceBanner: String { locked { banner } }

    /// App 内日志回调（连接每一步都报，方便用户截图定位卡在哪）。
    func setLogHandler(_ handler: @escaping (String) -> Void) {
        locked { logHandler = handler }
    }

    /// 连接状态变化回调，UI 以 ADBClient 实际状态为准，不再各记一份。
    func setStateHandler(_ handler: @escaping (Bool) -> Void) {
        locked { stateHandler = handler }
    }

    private func notifyState(_ connected: Bool) {
        let handler = locked { stateHandler }
        handler?(connected)
    }

    /// 命令前确保连着：被电视掐断（sync 失败/shell 后 TCL 常关连接）时
    /// 自动重连最近目标一次，UI 显示已连接但命令报未连接就是这个场景。
    private func ensureConnected() async throws {
        if isConnected { return }
        guard let host = locked({ lastHost }) else { throw ADBError.notConnected }
        let port = locked { lastPort }
        log("连接已断开，自动重连 \(host):\(port)…")
        try await establish(host: host, port: port)
    }

    private func isRetryable(_ error: Error) -> Bool {
        guard let e = error as? ADBError else { return false }
        switch e {
        case .notConnected, .connectionFailed, .timeout: return true
        default: return false
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func log(_ text: String) {
        let handler = locked { logHandler }
        handler?("[ADB] \(text)")
    }

    // MARK: - 连接与认证

    func connect(host: String, port: UInt16 = 5555) async throws {
        await opMutex.acquire()
        defer { opMutex.release() }
        try await establish(host: host, port: port)
    }

    private func establish(host: String, port: UInt16) async throws {
        disconnect(clearTarget: false)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ADBError.connectionFailed("端口不合法: \(port)")
        }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ADBError.connectionFailed("IP 为空") }

        // 密钥准备提前到 TCP 之前：错 IP/对 IP 都先走这步，
        // 若密钥环节有问题会在日志里明确停在这一步，而不是连上电视才崩
        log("准备 RSA 密钥…")
        let key = try ADBKey()
        log("RSA 密钥就绪")

        let conn = NWConnection(to: .hostPort(host: NWEndpoint.Host(trimmed), port: nwPort), using: .tcp)
        let gen: Int = locked {
            generation += 1
            connection = conn
            buffer = Data()
            connectedFlag = false
            banner = ""
            return generation
        }
        log("开始连接 \(trimmed):\(port)（第\(gen)次）")

        do {
            try await waitReady(conn: conn, host: trimmed, port: port)
            log("TCP 已建立，等电视 ADB 响应…")
            startReceiveLoop(conn: conn, generation: gen)

            log("发送 CNXN 握手")
            var hello = Data("host::".utf8)
            hello.append(0)
            try await sendMessage(command: ADBCommand.cnxn, arg0: 0x0100_0000, arg1: 256 * 1024, payload: hello)

            var sentSignature = false
            var sentPublicKey = false
            for round in 1...12 {
                // 发过公钥后电视弹授权框，给足时间用遥控器点允许
                let wait: TimeInterval = sentPublicKey ? 60 : 10
                let msg = try await readMessage(timeout: wait, step: "握手第\(round)轮等电视响应")
                log("握手收到 \(ADBCommand.name(msg.command)) arg0=\(msg.arg0) 载荷\(msg.payload.count)字节")
                switch msg.command {
                case ADBCommand.cnxn:
                    let text = String(decoding: msg.payload, as: UTF8.self)
                    let accepted = locked { () -> Bool in
                        guard generation == gen, connection === conn else { return false }
                        banner = text
                        installChunk = DeliveryPolicy.frameLimit(msg.arg1)
                        connectedFlag = true
                        lastHost = trimmed
                        lastPort = port
                        return true
                    }
                    guard accepted else { throw ADBError.notConnected }
                    notifyState(true)
                    log("连接成功，电视标识: \(text.isEmpty ? "(空)" : text)")
                    return
                case ADBCommand.auth where msg.arg0 == 1: // TOKEN
                    if !sentSignature && msg.payload.count == 20 {
                        let signature = try key.sign(token: msg.payload)
                        try await sendMessage(command: ADBCommand.auth, arg0: 2, arg1: 0, payload: signature)
                        sentSignature = true
                        log("已发送签名，等电视确认")
                    } else {
                        if msg.payload.count != 20 {
                            log("电视 AUTH token 长度异常（\(msg.payload.count)字节，应为20），改发公钥走授权弹窗")
                        }
                        let pub = try key.androidPublicKeyPayload()
                        try await sendMessage(command: ADBCommand.auth, arg0: 3, arg1: 0, payload: pub)
                        sentPublicKey = true
                        log("已发送公钥，电视应弹“允许 USB 调试”授权框，请用遥控器点允许并勾选一律允许（等60秒）")
                    }
                case ADBCommand.auth:
                    throw ADBError.protocolError("电视发来未知 AUTH 类型 arg0=\(msg.arg0)（TCL 固件可能未开 ADB 或走多屏互动通道）")
                case ADBCommand.clse:
                    throw ADBError.connectionFailed("电视主动关闭了连接。TCL 请确认：已开 ADB 调试、授权弹窗已点允许、不是只开了多屏互动")
                default:
                    throw ADBError.protocolError("握手阶段收到意外命令 \(ADBCommand.name(msg.command))")
                }
            }
            throw ADBError.protocolError("认证未通过：请在电视上点“允许 USB 调试”并勾选一律允许，然后重连")
        } catch {
            log("连接失败: \(error.localizedDescription)")
            disconnect(clearTarget: false)
            throw error
        }
    }

    private func waitReady(conn: NWConnection, host: String, port: UInt16) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceGuard()
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume() }
                case .failed(let error):
                    if once.claim() {
                        cont.resume(throwing: ADBError.connectionFailed("\(host):\(port) \(error.localizedDescription)"))
                    }
                case .cancelled:
                    if once.claim() { cont.resume(throwing: ADBError.connectionFailed("连接已取消")) }
                case .waiting(let error):
                    self?.log("TCP 等待中（电视可能拒绝或未开5555）: \(error.localizedDescription)")
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                if once.claim() {
                    conn.cancel()
                    self?.log("TCP 8秒未建立，判定连不上 \(host):\(port)")
                    cont.resume(throwing: ADBError.timeout("TCP 连接 \(host):\(port)，确认电视开网络调试且同一 Wi-Fi"))
                }
            }
        }
    }

    func disconnect(clearTarget: Bool = true) {
        endConnection(clearTarget: clearTarget, error: ADBError.notConnected)
    }

    // Invalidate exactly one transport. A late send/receive must not kill its successor.
    private func endConnection(_ expected: NWConnection? = nil, clearTarget: Bool = false, error: Error) {
        let (conn, pending, wasOnline): (NWConnection?, Waiter?, Bool) = locked {
            if let expected, connection !== expected { return (nil, nil, false) }
            let online = connectedFlag
            generation += 1
            let c = connection
            connection = nil
            connectedFlag = false
            keyLocalID = 0
            keyRemoteID = 0
            if clearTarget { lastHost = nil }
            buffer = Data()
            let w = waiter
            waiter = nil
            return (c, w, online)
        }
        conn?.cancel()
        if wasOnline { notifyState(false) }
        pending?.continuation.resume(throwing: error)
    }

    private func allocateLocalID() -> UInt32 {
        locked {
            let id = nextLocalID
            nextLocalID = nextLocalID == UInt32.max ? 1 : nextLocalID + 1
            return id
        }
    }

    // MARK: - Shell

    /// 执行 shell 命令，返回合并输出文本。断线时自动重连一次再执行。
    func shell(_ command: String) async throws -> String {
        await opMutex.acquire()
        defer { opMutex.release() }
        return try await shellWithReconnect(command)
    }
    /// A lost reply must never replay a foreground action or installation.
    func shellOnce(_ command: String, timeout: TimeInterval = 30) async throws -> String {
        await opMutex.acquire()
        defer { opMutex.release() }
        try await ensureConnected()
        return try await shellRaw(command, timeout: timeout)
    }

    private func shellWithReconnect(_ command: String) async throws -> String {
        do {
            try await ensureConnected()
            return try await shellRaw(command)
        } catch {
            guard isRetryable(error), locked({ lastHost }) != nil else { throw error }
            log("shell 执行时连接丢失（\(error.localizedDescription)），重连后重试一次")
            try await ensureConnected()
            return try await shellRaw(command)
        }
    }

    private func shellRaw(_ command: String, timeout: TimeInterval = 30) async throws -> String {
        guard isConnected else { throw ADBError.notConnected }
        let localID = allocateLocalID()
        var payload = Data("shell:\(command)".utf8)
        payload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: payload)

        var remoteID: UInt32 = 0
        var output = Data()
        while true {
            let msg = try await readMessage(timeout: timeout, step: "shell 等输出: \(command.prefix(40))")
            // 只认本流的消息：上一条流的残留输出会让字段串位
            // （实机存储栏显示成构建指纹就是这么来的）
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.okay:
                remoteID = msg.arg0
            case ADBCommand.wrte:
                output.append(msg.payload)
                if output.count > 8 * 1_048_576 {
                    throw ADBError.protocolError("shell 输出过大，已截断保护")
                }
                try await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
            case ADBCommand.clse:
                if remoteID == 0 && output.isEmpty {
                    throw ADBError.syncFailed("电视拒绝 shell 服务: \(command.prefix(40))")
                }
                try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
                return String(decoding: output, as: UTF8.self)
            default:
                throw ADBError.protocolError("shell 阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
    }

    // MARK: - Sync 推送文件

    /// 推送文件到电视：先走 sync 通道；TCL 等固件拒绝 sync 时自动兜底
    /// exec 流式写文件，exec 再被拒则 base64 分片经 shell 解码。
    /// 所有 APK 推送入口（云端桌面/应用/游戏、本地文件）共用这条兜底。
    func pushFile(localURL: URL, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        let reporter = TransferProgressReporter(progress)
        await opMutex.acquire()
        defer { opMutex.release() }
        try await pushFileWithReconnect(localURL: localURL, remotePath: remotePath,
                                        progress: { reporter.report($0, $1) })
    }
    private func pushFileWithReconnect(localURL: URL, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        do {
            try await ensureConnected()
            try await pushFileOnce(localURL: localURL, remotePath: remotePath, progress: progress)
        } catch {
            guard isRetryable(error), locked({ lastHost }) != nil else { throw error }
            log("推送时连接丢失（\(error.localizedDescription)），重连后整包重试一次")
            try await ensureConnected()
            try await pushFileOnce(localURL: localURL, remotePath: remotePath, progress: progress)
        }
    }

    private func pushFileOnce(localURL: URL, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        guard isConnected else { throw ADBError.notConnected }
        let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
        guard data.count <= 512 * 1_048_576 else {
            throw ADBError.syncFailed("文件过大（\(data.count / 1_048_576)MB），暂不支持推送")
        }
        progress(0, Int64(data.count))
        log("推送 \(data.count / 1024)KB 到 \(remotePath)，先试 sync 通道")
        do {
            try await pushViaSync(data: data, remotePath: remotePath, progress: progress)
            log("sync 通道推送完成")
            return
        } catch let error as ADBError {
            guard case .syncFailed(let reason) = error else { throw error }
            log("sync 通道失败（\(reason)），自动改走 exec 通道推送")
            progress(0, Int64(data.count))
        }
        do {
            try await pushViaExec(data: data, remotePath: remotePath, progress: progress)
            log("exec 通道推送完成")
            return
        } catch {
            log("exec 通道失败（\(error.localizedDescription)），自动改走 base64 分片通道")
            progress(0, Int64(data.count))
        }
        try await pushViaBase64(data: data, remotePath: remotePath, progress: progress)
        log("base64 通道推送完成")
    }

    private func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 打开一条 ADB 流服务（sync:/exec:...），等电视 OKAY；CLSE 即被拒。
    private func openStream(service: String, step: String) async throws -> (localID: UInt32, remoteID: UInt32) {
        let localID = allocateLocalID()
        var payload = Data(service.utf8)
        payload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: payload)
        while true {
            let msg = try await readMessage(timeout: 15, step: step)
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            if msg.command == ADBCommand.okay { return (localID, msg.arg0) }
            if msg.command == ADBCommand.clse {
                throw ADBError.syncFailed("电视拒绝 \(service.prefix(while: { $0 != ":" })) 服务")
            }
            log("\(step)：忽略意外命令 \(ADBCommand.name(msg.command))，继续等")
        }
    }

    /// 兜底一：exec:cat > 文件，原始字节流式写入（无 PTY，不会改字节）。
    private func pushViaExec(data: Data, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        let (localID, remoteID) = try await openStream(
            service: "exec:cat > \(shellQuoted(remotePath))", step: "exec 推送等电视接受")
        log("exec 通道已打开，流式写入中…")
        var output = Data()
        let chunkSize = locked { installChunk }
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID,
                                  payload: data.subdata(in: offset..<end))
            // 等电视 OKAY 做流控；期间的 WRTE 是命令输出（报错文本），收下并确认
            var acked = false
            while !acked {
                let msg = try await readMessage(timeout: 60, step: "exec 推送等电视确认（已发\(offset / 1024)KB）")
                if msg.arg1 != localID {
                    if msg.command == ADBCommand.wrte {
                        try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                    }
                    continue
                }
                switch msg.command {
                case ADBCommand.okay:
                    acked = true
                    progress(Int64(end), Int64(data.count))
                case ADBCommand.wrte:
                    output.append(msg.payload)
                    try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                case ADBCommand.clse:
                    let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw ADBError.syncFailed("exec 推送中途被电视关闭（已发\(offset / 1024)/\(data.count / 1024)KB）\(text.isEmpty ? "" : "：\(text)")")
                default:
                    throw ADBError.protocolError("exec 推送阶段收到意外命令 \(ADBCommand.name(msg.command))")
                }
            }
            offset = end
        }
        // 关流表示 EOF，cat 写完文件后电视回 CLSE
        try await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
        var closed = false
        while !closed {
            let msg = try await readMessage(timeout: 30, step: "exec 推送等电视收尾")
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.clse:
                closed = true
            case ADBCommand.wrte:
                output.append(msg.payload)
                try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
            case ADBCommand.okay:
                continue
            default:
                throw ADBError.protocolError("exec 收尾阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
        let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { log("exec 推送电视输出: \(text)") }
        // A known short exec write can still fall back to base64.
        if let size = Self.byteCount(try await shellRaw("wc -c < \(shellQuoted(remotePath))")), size != data.count {
            throw ADBError.syncFailed("exec 写入长度不一致")
        }
    }

    /// 兜底二：base64 分片经 shell 追加写入，再在电视上解码。最慢但最稳。
    private func pushViaBase64(data: Data, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        let b64Path = remotePath + ".b64"
        log("base64 通道：分片经 shell 写入（文件较大时会慢一些）…")
        _ = try await shellRaw("rm -f \(shellQuoted(b64Path)) \(shellQuoted(remotePath))")
        let encoded = data.base64EncodedString()
        let overhead = "shell:printf %s '' >> \(shellQuoted(b64Path))".utf8.count + 1
        let chunkChars = ((locked { installChunk } - overhead) / 4) * 4
        guard chunkChars > 0 else { throw ADBError.syncFailed("电视协商的传输长度不足") }
        var index = encoded.startIndex
        var sent = 0
        while index < encoded.endIndex {
            let end = encoded.index(index, offsetBy: chunkChars, limitedBy: encoded.endIndex) ?? encoded.endIndex
            let chunk = String(encoded[index..<end])
            let out = try await shellRaw("printf %s '\(chunk)' >> \(shellQuoted(b64Path))")
            if out.lowercased().contains("no space") || out.lowercased().contains("permission denied") {
                throw ADBError.syncFailed("base64 分片写入失败: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            sent += chunk.count
            progress(Int64(min(data.count, (sent / 4) * 3)), Int64(data.count))
            index = end
        }
        log("base64 分片写完，在电视上解码…")
        let out = try await shellRaw("base64 -d \(shellQuoted(b64Path)) > \(shellQuoted(remotePath)) && rm -f \(shellQuoted(b64Path)) && echo DECODE_OK")
        guard out.contains("DECODE_OK") else {
            throw ADBError.syncFailed("电视上 base64 解码失败: \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        progress(Int64(data.count), Int64(data.count))
    }

    enum FileCheck: Equatable {
        case verified
        case differentLength(Int64)
        case differentContent
        case unavailable
    }

    // Android sync STAT v1 has a fixed 16-byte little-endian reply, even
    // when a device also advertises stat_v2. WRTE boundaries are arbitrary.
    private func syncSize(_ path: String) async throws -> Int64? {
        let (localID, remoteID) = try await openStream(service: "sync:", step: "读取电视文件信息")
        var request = Data("STAT".utf8)
        var count = UInt32(path.utf8.count).littleEndian
        withUnsafeBytes(of: &count) { request.append(contentsOf: $0) }
        request.append(contentsOf: path.utf8)
        try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID, payload: request)
        var reply = Data()
        while reply.count < 16 {
            let msg = try await readMessage(timeout: 8, step: "等待电视 STAT")
            if msg.command == ADBCommand.wrte {
                try await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
            }
            guard msg.arg1 == localID else { continue }
            if msg.command == ADBCommand.okay { continue }
            guard msg.command == ADBCommand.wrte, !msg.payload.isEmpty else { break }
            reply.append(msg.payload)
            if reply.count >= 4 && !reply.starts(with: "STAT".utf8) { break }
        }
        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
        guard reply.count == 16, reply.starts(with: "STAT".utf8) else { return nil }
        func word(_ offset: Int) -> UInt32 {
            reply.dropFirst(offset).prefix(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        guard word(4) & 0xf000 == 0x8000 else { return nil }
        return Int64(word(8))
    }

    static func byteCount(_ text: String) -> Int64? {
        let plain = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty, plain.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(plain)
    }

    // Only read-only operations may be retried here. Neither a successful
    // SEND nor an empty shell response is proof that an APK is ready.
    func checkAPK(_ path: String, expected: Int64, digest: String?) async -> FileCheck {
        await opMutex.acquire()
        defer { opMutex.release() }
        guard expected > 0, expected <= 512 * 1_048_576 else { return .unavailable }
        let quoted = shellQuoted(path)
        for attempt in 0...1 {
            if Task.isCancelled { return .unavailable }
            if attempt == 1 { try? await Task.sleep(nanoseconds: 350_000_000) }
            var actual: Int64?
            do {
                try await ensureConnected()
                actual = try await syncSize(path)
                log("STAT \(path) · \(actual.map { String($0) } ?? "无有效长度") / \(expected)")
            } catch { log("STAT 读取失败 \(error.localizedDescription.prefix(120))") }
            if actual == nil {
                for cmd in ["stat -c %s \(quoted)", "wc -c < \(quoted)"] {
                    do {
                        let out = try await shellWithReconnect(cmd)
                        actual = Self.byteCount(out)
                        log("\(cmd.prefix(4)) 核对 \(String(reflecting: String(out.prefix(96))))")
                        if actual != nil { break }
                    } catch { log("长度查询失败 \(error.localizedDescription.prefix(120))") }
                }
            }
            if let actual {
                if actual == expected { return .verified }
                if attempt == 1 { return .differentLength(actual) }
            }
        }
        guard !Task.isCancelled, expected <= 32 * 1_048_576, let digest, digest.count == 64 else {
            return .unavailable
        }
        log("电视未返回可用长度，回读 APK 核对 SHA-256")
        do {
            let bytes = try await pullFileWithReconnect(remotePath: path)
            // exec:cat may return an error message or a partial stream.
            guard bytes.count == expected else {
                log("只回读到 \(bytes.count)/\(expected) 字节，未能验证")
                return .unavailable
            }
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return digest == hash ? .verified : .differentContent
        } catch {
            log("回读失败 \(error.localizedDescription.prefix(120))")
            return .unavailable
        }
    }

    /// 用 ADB sync 协议把本地文件推到电视指定路径（流式分片，不整包拼内存）。
    private func pushViaSync(data: Data, remotePath: String, progress: @escaping (Int64, Int64) -> Void) async throws {
        let localID = allocateLocalID()
        var openPayload = Data("sync:".utf8)
        openPayload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: openPayload)
        let remoteID = try await waitSyncOpen(localID: localID, step: "推送等电视接受 sync")

        func syncPacket(_ id: String, _ body: Data) -> Data {
            var packet = Data(id.utf8)
            var len = UInt32(body.count).littleEndian
            withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
            packet.append(body)
            return packet
        }
        // The 64 KiB SYNC payload is a byte stream. ADB WRTE has a separate,
        // negotiated length limit, including the eight bytes of SYNC framing.
        let frameSize = locked { installChunk }
        let chunkSize = 64 * 1024
        let chunks = (data.count + chunkSize - 1) / chunkSize
        var fileBytesSent: Int64 = 0
        for index in 0...(chunks + 1) {
            let packet: Data
            if index == 0 {
                packet = syncPacket("SEND", Data("\(remotePath),33188".utf8))
            } else if index <= chunks {
                let start = (index - 1) * chunkSize
                packet = syncPacket("DATA", data.subdata(in: start..<min(start + chunkSize, data.count)))
            } else {
                var done = Data("DONE".utf8)
                var mtime = UInt32(Date().timeIntervalSince1970).littleEndian
                withUnsafeBytes(of: &mtime) { done.append(contentsOf: $0) }
                packet = done
            }
            let isDataPacket = packet.count >= 8 && String(decoding: packet.prefix(4), as: UTF8.self) == "DATA"
            var sent = 0
            while sent < packet.count {
                let start = sent
                let end = min(sent + frameSize, packet.count)
                try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID,
                                      payload: packet.subdata(in: start..<end))
                sent = end
                var acked = false
                while !acked {
                    let ack = try await readMessage(timeout: 60, step: "推送等电视确认")
                    if ack.arg1 != localID {
                        if ack.command == ADBCommand.wrte {
                            try? await sendMessage(command: ADBCommand.okay, arg0: ack.arg1, arg1: ack.arg0, payload: Data())
                        }
                        continue
                    }
                    if ack.command == ADBCommand.clse {
                        throw ADBError.syncFailed("推送中途连接被电视关闭")
                    }
                    if ack.command == ADBCommand.wrte {
                        try await handleSyncResponse(ack, localID: localID)
                        return
                    }
                    acked = true
                }
                if isDataPacket {
                    let payloadStart = 8
                    let payloadBytes = max(0, min(end, packet.count) - max(start, payloadStart))
                    fileBytesSent = min(Int64(data.count), fileBytesSent + Int64(payloadBytes))
                    progress(fileBytesSent, Int64(data.count))
                }
            }
        }
        while true {
            let msg = try await readMessage(timeout: 60, step: "推送等最终结果")
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.wrte:
                try await handleSyncResponse(msg, localID: localID)
                return
            case ADBCommand.clse:
                throw ADBError.syncFailed("电视未返回推送结果就关闭了连接")
            case ADBCommand.okay:
                continue
            default:
                throw ADBError.protocolError("sync 阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
    }

    /// 用 ADB sync RECV 把电视文件拉回为 Data（截图等）。
    func pullFile(remotePath: String) async throws -> Data {
        await opMutex.acquire()
        defer { opMutex.release() }
        return try await pullFileWithReconnect(remotePath: remotePath)
    }
    private func pullFileWithReconnect(remotePath: String) async throws -> Data {
        do {
            try await ensureConnected()
            return try await pullFileOnce(remotePath: remotePath)
        } catch {
            guard isRetryable(error), locked({ lastHost }) != nil else { throw error }
            log("拉取时连接丢失（\(error.localizedDescription)），重连后重试一次")
            try await ensureConnected()
            return try await pullFileOnce(remotePath: remotePath)
        }
    }

    private func pullFileOnce(remotePath: String) async throws -> Data {
        do {
            return try await pullFileRaw(remotePath: remotePath)
        } catch let error as ADBError {
            guard case .syncFailed(let reason) = error else { throw error }
            log("sync 拉取失败（\(reason)），改走 exec 流式拉取")
            return try await pullViaExec(remotePath: remotePath)
        }
    }

    /// exec:cat 文件，原始字节流式拉回（截图等，TCL 拒 sync 时用）。
    private func pullViaExec(remotePath: String) async throws -> Data {
        let result = try await execCollect(service: "exec:cat \(shellQuoted(remotePath))", step: "exec 拉取")
        if result.isEmpty {
            throw ADBError.syncFailed("exec 拉取为空：电视上可能没有这个文件（截图是否生成）")
        }
        log("exec 拉取完成 \(result.count / 1024)KB")
        return result
    }

    /// 执行 exec 命令并流式收集原始字节输出（screencap -p 直流截图等）。
    /// 注意 exec 通道 stdout/stderr 混在一起，调用方需校验内容（如 PNG 头）。
    func execBinary(_ command: String) async throws -> Data {
        await opMutex.acquire()
        defer { opMutex.release() }
        try await ensureConnected()
        return try await execCollect(service: "exec:\(command)", step: "exec \(command.prefix(30))")
    }

    private func execCollect(service: String, step: String) async throws -> Data {
        let (localID, remoteID) = try await openStream(service: service, step: "\(step)等电视接受")
        var result = Data()
        while true {
            let msg = try await readMessage(timeout: 60, step: "\(step)等电视数据")
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.okay:
                continue
            case ADBCommand.wrte:
                result.append(msg.payload)
                if result.count > 64 * 1_048_576 {
                    throw ADBError.syncFailed("exec 拉取文件过大，已中断保护")
                }
                try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
            case ADBCommand.clse:
                try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
                return result
            default:
                throw ADBError.protocolError("exec 拉取阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
    }

    // MARK: - 遥控长连接按键

    /// 批量发遥控按键：复用一条交互 shell 流，写一行 input keyevent 多键码。
    /// Only use a fallback before any key was sent. Lost ACKs must not replay a power toggle.
    func sendKeys(_ codes: [Int]) async throws {
        guard !codes.isEmpty else { return }
        await opMutex.acquire()
        defer { opMutex.release() }
        try await ensureConnected()
        if locked({ keyLocalID }) == 0 {
            do {
                let stream = try await openStream(service: "shell:", step: "遥控长连接等电视接受")
                locked { keyLocalID = stream.localID; keyRemoteID = stream.remoteID }
            } catch {
                let cmd = "input keyevent " + codes.map(String.init).joined(separator: " ")
                _ = try await shellRaw(cmd)
                return
            }
        }
        do { try await sendKeysViaStream(codes) }
        catch {
            locked { keyLocalID = 0; keyRemoteID = 0 }
            log("按键结果未知，未重复发送")
            throw error
        }
    }

    private func sendKeysViaStream(_ codes: [Int]) async throws {
        let (localID, remoteID) = locked { (keyLocalID, keyRemoteID) }
        let line = "input keyevent " + codes.map(String.init).joined(separator: " ") + "\n"
        try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID,
                              payload: Data(line.utf8))
        // 等电视 OKAY 流控确认（3 秒）；期间的 WRTE 是 shell 提示符/输出，确认后忽略
        while true {
            let msg = try await readMessage(timeout: 3, step: "遥控等电视确认")
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.okay:
                return
            case ADBCommand.wrte:
                try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                continue
            case ADBCommand.clse:
                throw ADBError.connectionFailed("电视关闭了遥控长连接")
            default:
                throw ADBError.protocolError("遥控阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
    }

    // MARK: - 流式安装（不落文件）

    // One PackageInstaller transaction. Never retry a commit after losing the reply.
    func sessionInstall(localURL: URL, progress: @escaping (Int64, Int64) -> Void,
                        willCommit: @MainActor () throws -> Void) async throws -> String {
        await opMutex.acquire()
        defer { opMutex.release() }
        try await ensureConnected()
        let bytes = try Data(contentsOf: localURL, options: .mappedIfSafe)
        guard !bytes.isEmpty, bytes.count <= 512 * 1_048_576 else { throw DeliveryError("APK 大小异常") }
        try Task.checkCancellation()
        let start = try await shellRaw("pm install-create -r -S \(bytes.count)")
        log("创建安装会话 \(start.prefix(140))")
        guard let id = DeliveryPolicy.sessionID(start) else {
            return "Failure [无法创建安装会话] " + String(start.prefix(240))
        }
        var submitted = false
        do {
            let reporter = TransferProgressReporter(progress)
            let reply = try await streamWriteCollect(
                service: "exec:pm install-write -S \(bytes.count) \(id) base.apk -",
                data: bytes, progress: { reporter.report($0, $1) })
            log("写入安装会话 \(reply.prefix(180))")
            guard DeliveryPolicy.writeSucceeded(reply, expected: bytes.count) else {
                _ = try? await shellRaw("pm install-abandon \(id)")
                return "Failure [系统未确认写入] " + String(reply.prefix(240))
            }
            try Task.checkCancellation()
            try await willCommit()
            log("会话已写入 \(bytes.count) 字节，提交一次，等待系统确认")
            submitted = true
            let result = try await shellRaw("pm install-commit \(id)", timeout: 120)
            if !DeliveryPolicy.succeeded(result) && result.contains("Failure") {
                _ = try? await shellRaw("pm install-abandon \(id)")
            }
            return result
        } catch {
            if !submitted { _ = try? await shellRaw("pm install-abandon \(id)") }
            throw error
        }
    }

    /// Only one install request. An ambiguous response is never replayed.
    func streamInstall(localURL: URL, progress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let reporter = TransferProgressReporter(progress)
        await opMutex.acquire()
        defer { opMutex.release() }
        try await ensureConnected()
        let data = try Data(contentsOf: localURL, options: .mappedIfSafe)
        reporter.report(0, Int64(data.count))
        log("已请求系统包管理器流式安装，\(data.count) 字节")
        return try await streamWriteCollect(service: "exec:cmd package install -r -S \(data.count)",
                                            data: data, progress: { reporter.report($0, $1) })
    }

    private func streamWriteCollect(service: String, data: Data,
                                    progress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let (localID, remoteID) = try await openStream(service: service, step: "流式安装等电视接受")
        var output = Data()
        let chunkSize = locked { installChunk }
        var offset = 0
        var earlyClose = false
        while offset < data.count && !earlyClose {
            let end = min(offset + chunkSize, data.count)
            try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID,
                                  payload: data.subdata(in: offset..<end))
            var acked = false
            while !acked && !earlyClose {
                let msg = try await readMessage(timeout: 60, step: "流式安装等电视确认（已发\(offset / 1024)KB）")
                if msg.arg1 != localID {
                    if msg.command == ADBCommand.wrte {
                        try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                    }
                    continue
                }
                switch msg.command {
                case ADBCommand.okay:
                    acked = true
                    progress(Int64(end), Int64(data.count))
                case ADBCommand.wrte:
                    output.append(msg.payload)
                    try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                case ADBCommand.clse: earlyClose = true
                default:
                    throw ADBError.protocolError("流式安装阶段收到意外命令 \(ADBCommand.name(msg.command))")
                }
            }
            if acked { offset = end }
        }
        log("流式喂入完成: 已发 \(offset)/\(data.count) 字节\(earlyClose ? "（电视提前关流）" : "")")
        if !earlyClose {
            // 关键：喂满 -S 声明的字节数后绝不能发 CLSE。ADB 流没有半关闭，
            // CLSE 是整流拆除，adbd 会杀安装器进程，Success 输出被吞。
            // pm 数满字节自行结束并关流，客户端只等对端 CLSE 收结果。
            var closed = false
            while !closed {
                // 安装器落盘校验可能要一会儿，给足 120 秒
                let msg = try await readMessage(timeout: 120, step: "流式安装等结果")
                if msg.arg1 != localID {
                    if msg.command == ADBCommand.wrte {
                        try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                    }
                    continue
                }
                switch msg.command {
                case ADBCommand.clse: closed = true
                case ADBCommand.wrte:
                    output.append(msg.payload)
                    try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                case ADBCommand.okay: continue
                default:
                    throw ADBError.protocolError("流式安装收尾收到意外命令 \(ADBCommand.name(msg.command))")
                }
            }
        }
        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
        let result = String(decoding: output, as: UTF8.self)
        if offset != data.count && !DeliveryPolicy.denied(result) {
            throw DeliveryError("电视提前结束安装，已发送 \(offset)/\(data.count) 字节。\(result.prefix(160))")
        }
        return result
    }

    private func pullFileRaw(remotePath: String) async throws -> Data {
        guard isConnected else { throw ADBError.notConnected }
        let localID = allocateLocalID()
        var openPayload = Data("sync:".utf8)
        openPayload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: openPayload)
        let remoteID = try await waitSyncOpen(localID: localID, step: "拉取等电视接受 sync")

        var packet = Data("RECV".utf8)
        var len = UInt32(remotePath.utf8.count).littleEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(Data(remotePath.utf8))
        try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID, payload: packet)

        var stream = Data()
        var result = Data()
        while true {
            let msg = try await readMessage(timeout: 60, step: "拉取等电视数据")
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            switch msg.command {
            case ADBCommand.okay:
                continue
            case ADBCommand.wrte:
                try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                stream.append(msg.payload)
                if stream.count > Self.maxBuffer {
                    throw ADBError.syncFailed("拉取数据异常过大，已中断保护")
                }
                while stream.count >= 8 {
                    let id = String(decoding: stream.prefix(4), as: UTF8.self)
                    var n: UInt32 = 0
                    for (i, b) in stream.dropFirst(4).prefix(4).enumerated() { n |= UInt32(b) << UInt32(i * 8) }
                    if id == "DONE" {
                        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
                        return result
                    }
                    if id == "FAIL" {
                        let end = min(8 + Int(min(n, 4096)), stream.count)
                        let reason = end > 8 ? String(decoding: stream.dropFirst(8).prefix(end - 8), as: UTF8.self) : "FAIL"
                        throw ADBError.syncFailed(reason)
                    }
                    guard n <= 16 * 1_048_576 else {
                        throw ADBError.syncFailed("电视返回的 sync 帧长度异常（\(n)），已中断")
                    }
                    guard stream.count >= 8 + Int(n) else { break }
                    if id == "DATA" {
                        result.append(Data(stream.dropFirst(8).prefix(Int(n))))
                        if result.count > 64 * 1_048_576 {
                            throw ADBError.syncFailed("拉取文件过大，已中断保护")
                        }
                    }
                    stream = Data(stream.dropFirst(8 + Int(n)))
                }
            case ADBCommand.clse:
                if !result.isEmpty { return result }
                throw ADBError.syncFailed("拉取中途连接被关闭")
            default:
                throw ADBError.protocolError("sync RECV 阶段收到意外命令 \(ADBCommand.name(msg.command))")
            }
        }
    }

    private func waitSyncOpen(localID: UInt32, step: String) async throws -> UInt32 {
        while true {
            let msg = try await readMessage(timeout: 15, step: step)
            if msg.arg1 != localID {
                if msg.command == ADBCommand.wrte {
                    try? await sendMessage(command: ADBCommand.okay, arg0: msg.arg1, arg1: msg.arg0, payload: Data())
                }
                continue
            }
            if msg.command == ADBCommand.okay { return msg.arg0 }
            if msg.command == ADBCommand.clse { throw ADBError.syncFailed("电视拒绝 sync 服务") }
            log("\(step)：忽略意外命令 \(ADBCommand.name(msg.command))，继续等")
        }
    }

    private func handleSyncResponse(_ msg: ADBMessage, localID: UInt32) async throws {
        try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: msg.arg0, payload: Data())
        let payload = msg.payload
        guard payload.count >= 4 else { throw ADBError.syncFailed("响应为空") }
        let status = String(decoding: payload.prefix(4), as: UTF8.self)
        if status == "OKAY" { return }
        var reason = status
        if payload.count >= 8 {
            var len: UInt32 = 0
            for (i, byte) in payload.dropFirst(4).prefix(4).enumerated() {
                len |= UInt32(byte) << UInt32(i * 8)
            }
            let end = min(8 + Int(min(len, 4096)), payload.count)
            if end > 8 {
                reason = String(decoding: payload.dropFirst(8).prefix(end - 8), as: UTF8.self)
            }
        }
        throw ADBError.syncFailed(reason)
    }

    // MARK: - 底层收发

    private func sendMessage(command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data) async throws {
        guard payload.count <= Self.maxPayload else {
            throw ADBError.protocolError("待发载荷过大（\(payload.count)字节）")
        }
        guard let conn = locked({ connection }) else { throw ADBError.notConnected }
        var packet = Data()
        packet.reserveCapacity(24 + payload.count)
        func appendLE(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { packet.append(contentsOf: $0) }
        }
        let crc = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        appendLE(command)
        appendLE(arg0)
        appendLE(arg1)
        appendLE(UInt32(payload.count))
        appendLE(crc)
        appendLE(command ^ 0xffff_ffff)
        packet.append(payload)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceGuard()
            conn.send(content: packet, completion: .contentProcessed { error in
                guard once.claim() else { return }
                if let error {
                    let failure = ADBError.connectionFailed(error.localizedDescription)
                    self.endConnection(conn, error: failure)
                    cont.resume(throwing: failure)
                } else {
                    cont.resume()
                }
            })
            queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                if once.claim() {
                    self?.log("发送 \(ADBCommand.name(command)) 15秒无确认，判定连接已死")
                    let failure = ADBError.timeout("发送 \(ADBCommand.name(command))")
                    self?.endConnection(conn, error: failure)
                    cont.resume(throwing: failure)
                }
            }
        }
    }

    private func readMessage(timeout: TimeInterval, step: String) async throws -> ADBMessage {
        do { return try await readMessageInner(timeout: timeout, step: step) }
        catch {
            // 超时/协议错误后缓冲区可能残留半条消息，继续用会毒化后续所有操作。
            // 拆连接（保留重连目标），下个命令自动重连。
            if let e = error as? ADBError, case .timeout = e { disconnect(clearTarget: false) }
            if let e = error as? ADBError, case .protocolError = e { disconnect(clearTarget: false) }
            throw error
        }
    }
    private func readMessageInner(timeout: TimeInterval, step: String) async throws -> ADBMessage {
        let header = try await readExact(24, timeout: timeout, step: step)
        let headerBytes = [UInt8](header)
        func le32(_ range: Range<Int>) -> UInt32 {
            var value: UInt32 = 0
            for (i, byte) in headerBytes[range].enumerated() {
                value |= UInt32(byte) << UInt32(i * 8)
            }
            return value
        }
        let command = le32(0..<4)
        let arg0 = le32(4..<8)
        let arg1 = le32(8..<12)
        let length = le32(12..<16)
        let magic = le32(20..<24)
        guard magic == (command ^ 0xffff_ffff) else {
            let hex = header.map { String(format: "%02x", $0) }.joined(separator: " ")
            log("消息头校验失败，原始24字节: \(hex)")
            throw ADBError.protocolError("电视返回的不是标准 ADB 数据（头校验失败）。TCL 请确认开的是 ADB 调试而非多屏互动")
        }
        guard ADBCommand.known.contains(command) else {
            throw ADBError.protocolError("电视返回未知命令 \(ADBCommand.name(command))")
        }
        guard length <= UInt32(Self.maxPayload) else {
            throw ADBError.protocolError("电视返回载荷长度异常（\(length)字节），已中断防崩溃")
        }
        let payload = length > 0
            ? try await readExact(Int(length), timeout: timeout, step: "\(step)（读\(length)字节载荷）")
            : Data()
        return ADBMessage(command: command, arg0: arg0, arg1: arg1, payload: payload)
    }

    /// 精确读 count 字节。同一时间只允许一个等待者；超时、断开、收满三者
    /// 谁先到都只 resume 一次（等待者从槽位取走后才 resume）。
    private func readExact(_ count: Int, timeout: TimeInterval, step: String) async throws -> Data {
        guard count >= 0, count <= Self.maxPayload + 24 else {
            throw ADBError.protocolError("读取长度不合法: \(count)")
        }
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { cont in
            let id = UUID()
            enum Outcome {
                case ready(Data)
                case offline
                case busy
                case waiting
            }
            let outcome: Outcome = locked {
                if buffer.count >= count {
                    let data = Data(buffer.prefix(count))
                    buffer = Data(buffer.dropFirst(count))
                    return .ready(data)
                }
                guard connection != nil else { return .offline }
                if waiter != nil { return .busy }
                waiter = Waiter(id: id, count: count, step: step, continuation: cont)
                return .waiting
            }
            switch outcome {
            case .ready(let data):
                cont.resume(returning: data)
            case .offline:
                cont.resume(throwing: ADBError.notConnected)
            case .busy:
                cont.resume(throwing: ADBError.protocolError("并发读取冲突（上一条操作还没结束）"))
            case .waiting:
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    let expired: Waiter? = self.locked {
                        guard self.waiter?.id == id else { return nil }
                        let w = self.waiter
                        self.waiter = nil
                        return w
                    }
                    if let expired {
                        self.log("等待超时：\(expired.step)（已等\(Int(timeout))秒，缓冲区\(self.locked { self.buffer.count })字节）")
                        expired.continuation.resume(throwing: ADBError.timeout(expired.step))
                    }
                }
            }
        }
    }

    private func startReceiveLoop(conn: NWConnection, generation gen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            // 过期连接的回调直接丢弃，不碰新连接状态
            let isCurrent: Bool = self.locked { self.generation == gen && self.connection === conn }
            guard isCurrent else { return }

            if let data, !data.isEmpty {
                let firstChunk: Bool = self.locked {
                    let wasEmpty = self.buffer.isEmpty && !self.connectedFlag
                    return wasEmpty
                }
                if firstChunk {
                    let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                    CrashLog.write("ADB: 收到电视第一包数据 \(data.count)字节，前24字节: \(hex)")
                }
                let overflow: Bool = self.locked {
                    guard self.generation == gen, self.connection === conn else { return false }
                    self.buffer.append(data)
                    return self.buffer.count > Self.maxBuffer
                }
                if overflow {
                    self.log("接收缓冲区异常膨胀，已断开保护")
                    self.endConnection(conn, error: ADBError.protocolError("电视发送数据异常过多，已断开"))
                    return
                }
                self.drainWaiter()
            }
            if isComplete || error != nil {
                let reason = error?.localizedDescription ?? "电视关闭了连接"
                self.log("连接结束: \(reason)（下次点功能会自动重连）")
                self.endConnection(conn, error: ADBError.connectionFailed(reason))
                return
            }
            self.startReceiveLoop(conn: conn, generation: gen)
        }
    }

    private func drainWaiter() {
        let ready: (Waiter, Data)? = locked {
            guard let w = waiter, buffer.count >= w.count else { return nil }
            let data = Data(buffer.prefix(w.count))
            buffer = Data(buffer.dropFirst(w.count))
            waiter = nil
            return (w, data)
        }
        if let (w, data) = ready {
            w.continuation.resume(returning: data)
        }
    }

}
