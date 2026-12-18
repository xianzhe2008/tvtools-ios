import Foundation
import Network

enum ADBError: Error, LocalizedError {
    case notConnected
    case connectionFailed(String)
    case protocolError(String)
    case timeout
    case syncFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接电视"
        case .connectionFailed(let m): return "连接失败: \(m)"
        case .protocolError(let m): return "ADB 协议错误: \(m)"
        case .timeout: return "操作超时"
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
}

/// ADB 无线连接客户端（TCP 5555 明文 ADB）。
/// 顺序执行：同一时间只跑一条流（shell 或 sync），避免流控交错。
final class ADBClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "adb.client")
    private var buffer = Data()
    private var waiters: [(count: Int, continuation: CheckedContinuation<Data, Error>)] = []
    private var receiveStarted = false
    private var nextLocalID: UInt32 = 1
    private(set) var isConnected = false
    private(set) var deviceBanner = ""

    // MARK: - 连接与认证

    func connect(host: String, port: UInt16 = 5555) async throws {
        disconnect()
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!
        )
        let conn = NWConnection(to: endpoint, using: .tcp)
        connection = conn
        buffer = Data()
        receiveStarted = false

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            conn.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume()
                case .failed(let error):
                    resumed = true
                    cont.resume(throwing: ADBError.connectionFailed(error.localizedDescription))
                case .cancelled:
                    resumed = true
                    cont.resume(throwing: ADBError.connectionFailed("连接已取消"))
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
        startReceiveLoop()

        let key = try ADBKey()
        // CNXN: version 1.0, maxdata 256KB
        var banner = Data("host::".utf8)
        banner.append(0)
        try await sendMessage(command: ADBCommand.cnxn, arg0: 0x0100_0000, arg1: 256 * 1024, payload: banner)

        var sentPublicKey = false
        for _ in 0..<6 {
            let msg = try await readMessage()
            switch msg.command {
            case ADBCommand.cnxn:
                deviceBanner = String(data: msg.payload, encoding: .utf8) ?? ""
                isConnected = true
                return
            case ADBCommand.auth where msg.arg0 == 1: // TOKEN
                if !sentPublicKey {
                    let signature = try key.sign(token: msg.payload)
                    try await sendMessage(command: ADBCommand.auth, arg0: 2, arg1: 0, payload: signature)
                    sentPublicKey = true // 下一轮若再来 TOKEN，改发公钥
                } else {
                    // 签名不被接受（电视上没授权过这把钥匙）：发公钥，电视会弹授权框
                    let pub = try key.androidPublicKeyPayload()
                    try await sendMessage(command: ADBCommand.auth, arg0: 3, arg1: 0, payload: pub)
                }
            default:
                throw ADBError.protocolError("握手阶段收到意外命令 \(String(format: "%08x", msg.command))")
            }
        }
        throw ADBError.protocolError("认证未通过：请在电视上点“允许 USB 调试”并勾选一律允许，然后重连")
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        isConnected = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: ADBError.notConnected)
        }
    }

    // MARK: - Shell

    /// 执行 shell 命令，返回合并输出文本。
    func shell(_ command: String) async throws -> String {
        guard isConnected else { throw ADBError.notConnected }
        let localID = nextLocalID
        nextLocalID += 1
        var payload = Data("shell:\(command)".utf8)
        payload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: payload)

        var remoteID: UInt32 = 0
        var output = Data()
        while true {
            let msg = try await readMessage()
            switch msg.command {
            case ADBCommand.okay:
                remoteID = msg.arg0
            case ADBCommand.wrte:
                output.append(msg.payload)
                try await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
            case ADBCommand.clse:
                try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
                return String(data: output, encoding: .utf8) ?? String(decoding: output, as: UTF8.self)
            default:
                throw ADBError.protocolError("shell 阶段收到意外命令 \(String(format: "%08x", msg.command))")
            }
        }
    }

    // MARK: - Sync 推送文件

    /// 用 ADB sync 协议把本地文件推到电视指定路径。
    func pushFile(localURL: URL, remotePath: String, progress: @escaping (Double) -> Void) async throws {
        guard isConnected else { throw ADBError.notConnected }
        let data = try Data(contentsOf: localURL)
        let localID = nextLocalID
        nextLocalID += 1
        var openPayload = Data("sync:".utf8)
        openPayload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: openPayload)

        var remoteID: UInt32 = 0
        // 等 OPEN 的 OKAY
        while true {
            let msg = try await readMessage()
            if msg.command == ADBCommand.okay {
                remoteID = msg.arg0
                break
            } else if msg.command == ADBCommand.clse {
                throw ADBError.syncFailed("电视拒绝 sync 服务")
            }
        }

        // 组装 sync 载荷：SEND + DATA... + DONE
        func syncPacket(_ id: String, _ body: Data) -> Data {
            var packet = Data(id.utf8)
            var len = UInt32(body.count).littleEndian
            withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
            packet.append(body)
            return packet
        }
        var stream = Data()
        stream.append(syncPacket("SEND", Data("\(remotePath),33206".utf8))) // 0100666 权限
        let chunkSize = 64 * 1024
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            stream.append(syncPacket("DATA", data.subdata(in: offset..<end)))
            offset = end
        }
        var donePacket = Data("DONE".utf8)
        var mtime = UInt32(Date().timeIntervalSince1970).littleEndian
        withUnsafeBytes(of: &mtime) { donePacket.append(contentsOf: $0) }
        stream.append(donePacket)

        // 按 ADB 流控分片发送，每片等 OKAY
        let frameSize = 16 * 1024
        var sent = 0
        while sent < stream.count {
            let end = min(sent + frameSize, stream.count)
            try await sendMessage(
                command: ADBCommand.wrte,
                arg0: localID,
                arg1: remoteID,
                payload: stream.subdata(in: sent..<end)
            )
            sent = end
            progress(Double(sent) / Double(max(stream.count, 1)))
            // 等对端 OKAY（可能先收到 WRTE 响应，留到后面处理的情况极少，这里直接判读）
            let ack = try await readMessage()
            if ack.command == ADBCommand.clse {
                throw ADBError.syncFailed("推送中途连接被电视关闭")
            }
            if ack.command == ADBCommand.wrte {
                // 提前收到 sync 响应
                try await handleSyncResponse(ack, localID: localID)
                return
            }
        }

        // 等 sync 结果：WRTE 里带 OKAY / FAIL
        while true {
            let msg = try await readMessage()
            switch msg.command {
            case ADBCommand.wrte:
                try await handleSyncResponse(msg, localID: localID)
                return
            case ADBCommand.clse:
                throw ADBError.syncFailed("电视未返回推送结果就关闭了连接")
            case ADBCommand.okay:
                continue
            default:
                throw ADBError.protocolError("sync 阶段收到意外命令")
            }
        }
    }

    /// 用 ADB sync RECV 把电视文件拉回为 Data（截图等）。
    func pullFile(remotePath: String) async throws -> Data {
        guard isConnected else { throw ADBError.notConnected }
        let localID = nextLocalID
        nextLocalID += 1
        var openPayload = Data("sync:".utf8)
        openPayload.append(0)
        try await sendMessage(command: ADBCommand.open, arg0: localID, arg1: 0, payload: openPayload)
        var remoteID: UInt32 = 0
        while true {
            let msg = try await readMessage()
            if msg.command == ADBCommand.okay { remoteID = msg.arg0; break }
            if msg.command == ADBCommand.clse { throw ADBError.syncFailed("电视拒绝 sync 服务") }
        }
        var packet = Data("RECV".utf8)
        var len = UInt32(remotePath.utf8.count).littleEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(Data(remotePath.utf8))
        try await sendMessage(command: ADBCommand.wrte, arg0: localID, arg1: remoteID, payload: packet)
        var stream = Data()
        var result = Data()
        while true {
            let msg = try await readMessage()
            switch msg.command {
            case ADBCommand.okay:
                continue
            case ADBCommand.wrte:
                try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
                stream.append(msg.payload)
                // 解析 sync 帧
                while stream.count >= 8 {
                    let id = String(data: stream.subdata(in: 0..<4), encoding: .utf8) ?? ""
                    var n: UInt32 = 0
                    for (i, b) in stream.subdata(in: 4..<8).enumerated() { n |= UInt32(b) << UInt32(i * 8) }
                    if id == "DONE" {
                        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: remoteID, payload: Data())
                        return result
                    }
                    if id == "FAIL" {
                        let end = min(8 + Int(n), stream.count)
                        let reason = end > 8 ? (String(data: stream.subdata(in: 8..<end), encoding: .utf8) ?? "FAIL") : "FAIL"
                        throw ADBError.syncFailed(reason)
                    }
                    guard stream.count >= 8 + Int(n) else { break }
                    if id == "DATA" { result.append(stream.subdata(in: 8..<(8 + Int(n)))) }
                    stream.removeSubrange(0..<(8 + Int(n)))
                }
            case ADBCommand.clse:
                if !result.isEmpty { return result }
                throw ADBError.syncFailed("拉取中途连接被关闭")
            default:
                throw ADBError.protocolError("sync RECV 阶段收到意外命令")
            }
        }
    }

    private func handleSyncResponse(_ msg: ADBMessage, localID: UInt32) async throws {
        try? await sendMessage(command: ADBCommand.okay, arg0: localID, arg1: msg.arg0, payload: Data())
        try? await sendMessage(command: ADBCommand.clse, arg0: localID, arg1: msg.arg0, payload: Data())
        let payload = msg.payload
        guard payload.count >= 4 else { throw ADBError.syncFailed("响应为空") }
        let status = String(data: payload.subdata(in: 0..<4), encoding: .utf8) ?? ""
        if status == "OKAY" {
            return
        }
        var reason = status
        if payload.count >= 8 {
            var len: UInt32 = 0
            for (i, byte) in payload.subdata(in: 4..<8).enumerated() {
                len |= UInt32(byte) << UInt32(i * 8)
            }
            let end = min(8 + Int(len), payload.count)
            if end > 8 {
                reason = String(data: payload.subdata(in: 8..<end), encoding: .utf8) ?? status
            }
        }
        throw ADBError.syncFailed(reason)
    }

    // MARK: - 底层收发

    private func sendMessage(command: UInt32, arg0: UInt32, arg1: UInt32, payload: Data) async throws {
        guard let connection else { throw ADBError.notConnected }
        var packet = Data()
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
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: ADBError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func readMessage() async throws -> ADBMessage {
        let header = try await readExact(24)
        func le32(_ range: Range<Int>) -> UInt32 {
            var value: UInt32 = 0
            for (i, byte) in header.subdata(in: range).enumerated() {
                value |= UInt32(byte) << UInt32(i * 8)
            }
            return value
        }
        let command = le32(0..<4)
        let arg0 = le32(4..<8)
        let arg1 = le32(8..<12)
        let length = Int(le32(12..<16))
        let magic = le32(20..<24)
        guard magic == (command ^ 0xffff_ffff) else {
            throw ADBError.protocolError("消息头校验失败")
        }
        let payload = length > 0 ? try await readExact(length) : Data()
        return ADBMessage(command: command, arg0: arg0, arg1: arg1, payload: payload)
    }

    private func readExact(_ count: Int) async throws -> Data {
        if buffer.count >= count {
            let data = buffer.subdata(in: 0..<count)
            buffer.removeSubrange(0..<count)
            return data
        }
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                if self.buffer.count >= count {
                    let data = self.buffer.subdata(in: 0..<count)
                    self.buffer.removeSubrange(0..<count)
                    cont.resume(returning: data)
                } else {
                    self.waiters.append((count: count, continuation: cont))
                }
            }
        }
    }

    private func startReceiveLoop() {
        guard !receiveStarted, let connection else { return }
        receiveStarted = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.drainWaiters()
            }
            if isComplete || error != nil {
                let pending = self.waiters
                self.waiters.removeAll()
                for waiter in pending {
                    waiter.continuation.resume(throwing: ADBError.connectionFailed(error?.localizedDescription ?? "连接已关闭"))
                }
                self.isConnected = false
                return
            }
            self.receiveStarted = false
            self.startReceiveLoop()
        }
    }

    private func drainWaiters() {
        while let first = waiters.first, buffer.count >= first.count {
            waiters.removeFirst()
            let data = buffer.subdata(in: 0..<first.count)
            buffer.removeSubrange(0..<first.count)
            first.continuation.resume(returning: data)
        }
    }
}
