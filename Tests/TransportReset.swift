import Foundation
import CryptoKit

// Test-only transport dependencies. The loopback fixture does not request AUTH.
struct ADBKey {
    init() throws {}
    func sign(token: Data) throws -> Data { fatalError("Unexpected AUTH") }
    func androidPublicKeyPayload() throws -> Data { fatalError("Unexpected AUTH") }
}
enum CrashLog { static func write(_ line: String) {} }
struct DeliveryError: Error { init(_ message: String) {} }

@main
struct TransportReset {
    static func main() async throws {
        let client = ADBClient()
        client.setLogHandler { print($0) }
        let host = "127.0.0.1"
        let port = UInt16(CommandLine.arguments[1])!
        try await client.connect(host: host, port: port)
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        try await client.pushFile(localURL: file, remotePath: "/data/local/tmp/fixture.apk") { _, _ in }
        let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        precondition(ADBClient.byteCount(" 3273085\r\n") == 3273085)
        for invalid in ["", "SDK 28", "3273085 bytes", "-1", "3273085\n0", "0 3273085", "9223372036854775808"] {
            precondition(ADBClient.byteCount(invalid) == nil)
        }
        let cases: [(String, ADBClient.FileCheck)] = [
            ("fixture", .verified), ("short", .differentLength(70000)), ("settle", .verified),
            ("wc", .verified), ("readback", .verified), ("corrupt", .differentContent),
            ("partial", .unavailable), ("statonly", .verified)
        ]
        for (name, expected) in cases {
            let check = await client.checkAPK("/data/local/tmp/\(name).apk", expected: 70001, digest: digest)
            precondition(check == expected, "\(name) unexpected result \(check)")
        }
        let tcl = await client.checkAPK("/data/local/tmp/app.orchard.tv-ABCDEF.apk", expected: 3273085, digest: nil)
        precondition(tcl == .verified)
        print("PASS: fragmented STAT, SDK 28 size, bad shell, fallback wc, SHA readback, corrupt and partial files")
        do {
            _ = try await client.shellOnce("pm install -r /data/local/tmp/fixture.apk", timeout: 4)
            fatalError("Unexpected success after dropped reply")
        } catch {
            precondition(!client.isConnected)
        }
        try await client.connect(host: host, port: port)
        let answer = try await client.shell("pm path com.example.test")
        precondition(answer == "package:/data/app/com.example.test/base.apk\n")
        client.disconnect()
        print("PASS: reset and read-only reconciliation")
    }
}
