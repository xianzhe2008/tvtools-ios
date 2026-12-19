import Foundation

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
        let size = try await client.shell("stat -c %s /data/local/tmp/fixture.apk")
        precondition(size == "70001\n")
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
