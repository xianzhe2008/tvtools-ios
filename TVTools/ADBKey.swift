import Foundation
import Security

enum ADBKeyError: Error, LocalizedError {
    case generateFailed(String)
    case signFailed(String)
    case parseFailed
    var errorDescription: String? {
        switch self {
        case .generateFailed(let m): return "生成 RSA 密钥失败: \(m)"
        case .signFailed(let m): return "签名失败: \(m)"
        case .parseFailed: return "解析 RSA 公钥失败"
        }
    }
}

/// ADB RSA 密钥：2048 位，私钥存 Documents 文件（不用 Keychain：
/// 全能签等企业证书重签后 Keychain 权限组与原包不一致，访问可能出问题；
/// 文件存储在任何签名下都稳定）。公钥按 Android RSAPublicKey 结构编码。
final class ADBKey {
    private let privateKey: SecKey

    private static var keyFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("adb-rsa-private-key.bin")
    }

    init() throws {
        CrashLog.write("ADBKey: 开始准备密钥")
        if let existing = ADBKey.loadFromFile() {
            CrashLog.write("ADBKey: 已从文件加载已有密钥")
            privateKey = existing
        } else {
            CrashLog.write("ADBKey: 无已有密钥，生成新 RSA 2048…")
            let attrs: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeySizeInBits as String: 2048,
                kSecPrivateKeyAttrs as String: [
                    kSecAttrIsPermanent as String: false
                ]
            ]
            var error: Unmanaged<CFError>?
            guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
                throw ADBKeyError.generateFailed(error?.takeRetainedValue().localizedDescription ?? "unknown")
            }
            privateKey = key
            CrashLog.write("ADBKey: 新密钥生成完成，保存到文件")
            ADBKey.saveToFile(key: key)
            CrashLog.write("ADBKey: 密钥已保存")
        }
    }

    /// 对 AUTH token（20 字节 SHA1 摘要）做 PKCS#1 v1.5 SHA1 签名。
    func sign(token: Data) throws -> Data {
        CrashLog.write("ADBKey: 开始签名 AUTH token（\(token.count)字节）")
        guard token.count == 20 else {
            throw ADBKeyError.signFailed("token 长度异常（\(token.count)字节，应为20）")
        }
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureDigestPKCS1v15SHA1,
            token as CFData,
            &error
        ) else {
            throw ADBKeyError.signFailed(error?.takeRetainedValue().localizedDescription ?? "unknown")
        }
        return sig as Data
    }

    /// Android ADB 公钥格式：base64(RSAPublicKey 结构) + " 名称\0"
    func androidPublicKeyPayload(name: String = "tvtools@iphone") throws -> Data {
        CrashLog.write("ADBKey: 开始编码 Android 公钥")
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let derCF = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            throw ADBKeyError.parseFailed
        }
        let (modulus, exponent) = try ADBKey.parseRSAPublicKeyDER(derCF as Data)
        let structData = try ADBKey.encodeAndroidRSAPublicKey(modulus: modulus, exponent: exponent)
        var payload = Data(structData.base64EncodedString().utf8)
        payload.append(Data(" \(name)".utf8))
        payload.append(0)
        return payload
    }

    // MARK: - DER 解析（PKCS#1 RSAPublicKey: SEQUENCE { INTEGER n, INTEGER e }）

    static func parseRSAPublicKeyDER(_ der: Data) throws -> (modulus: Data, exponent: UInt32) {
        var offset = 0
        func readByte() throws -> UInt8 {
            guard offset < der.count else { throw ADBKeyError.parseFailed }
            defer { offset += 1 }
            return der[offset]
        }
        func readLength() throws -> Int {
            let first = try readByte()
            if first & 0x80 == 0 { return Int(first) }
            let count = Int(first & 0x7f)
            guard count > 0, count <= 4 else { throw ADBKeyError.parseFailed }
            var length = 0
            for _ in 0..<count {
                length = (length << 8) | Int(try readByte())
            }
            return length
        }
        func readInteger() throws -> Data {
            guard try readByte() == 0x02 else { throw ADBKeyError.parseFailed }
            let length = try readLength()
            guard length >= 0, length <= der.count, offset <= der.count - length else { throw ADBKeyError.parseFailed }
            let value = Data(der.subdata(in: offset..<(offset + length)))
            offset += length
            return value
        }
        guard try readByte() == 0x30 else { throw ADBKeyError.parseFailed }
        _ = try readLength()
        let rawModulus = try readInteger()
        // 去掉符号位前导 0x00。注意：Data.removeFirst() 只推进 startIndex
        // 不重排下标，之后 modulus[0] 会越界崩溃（实机闪退根因），必须重基。
        let modulus = Data(rawModulus.drop(while: { $0 == 0 }))
        let exponentData = try readInteger()
        guard !exponentData.isEmpty, exponentData.count <= 4 else { throw ADBKeyError.parseFailed }
        var exponent: UInt32 = 0
        for byte in exponentData {
            exponent = (exponent << 8) | UInt32(byte)
        }
        guard modulus.count == 256 else { throw ADBKeyError.parseFailed }
        return (modulus, exponent)
    }

    // MARK: - Android RSAPublicKey 结构编码
    // struct { uint32 len; uint32 n0inv; uint32 n[64]; uint32 rr[64]; int32 exponent; } 小端

    static func encodeAndroidRSAPublicKey(modulus input: Data, exponent: UInt32) throws -> Data {
        // 入参可能是 Data 切片（startIndex 非 0），先重基为零基字节数组再下标访问
        let modulus = [UInt8](input)
        guard modulus.count == 256 else { throw ADBKeyError.parseFailed }
        let wordCount = 64
        // 大端 modulus -> 小端 UInt32 数组（n[0] 为最低位）
        var n = [UInt32](repeating: 0, count: wordCount)
        for i in 0..<wordCount {
            var word: UInt32 = 0
            for j in 0..<4 {
                let byteIndex = modulus.count - 1 - (i * 4 + j)
                if byteIndex >= 0 {
                    word |= UInt32(modulus[byteIndex]) << UInt32(j * 8)
                }
            }
            n[i] = word
        }
        // n0inv = -n[0]^{-1} mod 2^32（牛顿迭代）
        var inv: UInt32 = 1
        for _ in 0..<5 {
            inv = inv &* (2 &- n[0] &* inv)
        }
        let n0inv = 0 &- inv
        // rr = (2^(32*64))^2 mod n，即 2^4096 mod n，逐位倍增取模
        let rr = modPowerOfTwo(exponent: 4096, modulus: n)

        var out = Data()
        func appendLE(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        appendLE(UInt32(wordCount))
        appendLE(n0inv)
        for word in n { appendLE(word) }
        for word in rr { appendLE(word) }
        appendLE(exponent)
        return out
    }

    /// 计算 2^exponent mod modulus（modulus 为小端 UInt32 数组，最高位非零）
    static func modPowerOfTwo(exponent: Int, modulus: [UInt32]) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: modulus.count)
        result[0] = 1
        for _ in 0..<exponent {
            // result *= 2
            var carry: UInt32 = 0
            for i in 0..<result.count {
                let newCarry = result[i] >> 31
                result[i] = (result[i] << 1) | carry
                carry = newCarry
            }
            // 若 result >= modulus 或溢出，减 modulus
            if carry != 0 || !isLess(result, modulus) {
                result = subtract(result, modulus)
            }
        }
        return result
    }

    static func isLess(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] < b[i] }
        }
        return false
    }

    static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: a.count)
        var borrow: Int64 = 0
        for i in 0..<a.count {
            let diff = Int64(a[i]) - Int64(b[i]) - borrow
            if diff < 0 {
                result[i] = UInt32(diff + (1 << 32))
                borrow = 1
            } else {
                result[i] = UInt32(diff)
                borrow = 0
            }
        }
        return result
    }

    // MARK: - 文件存取私钥（外部表示形式）

    private static func saveToFile(key: SecKey) {
        guard let dataCF = SecKeyCopyExternalRepresentation(key, nil) else {
            CrashLog.write("ADBKey: 导出私钥失败，本次用临时密钥（下次连接电视会再弹授权）")
            return
        }
        let data = dataCF as Data
        do {
            try data.write(to: keyFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            CrashLog.write("ADBKey: 保存密钥文件失败 \(error.localizedDescription)，本次用临时密钥")
        }
    }

    private static func loadFromFile() -> SecKey? {
        guard let data = try? Data(contentsOf: keyFileURL), !data.isEmpty else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var error: Unmanaged<CFError>?
        let key = SecKeyCreateWithData(data as CFData, attrs as CFDictionary, &error)
        if key == nil {
            CrashLog.write("ADBKey: 密钥文件解析失败，将重新生成")
        }
        return key
    }
}
