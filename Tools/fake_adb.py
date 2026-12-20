#!/usr/bin/env python3
"""假 ADB 电视服务器：CI 模拟器自测用。
流程：CNXN -> AUTH token -> (签名) AUTH token -> (公钥) CNXN 成功；
OPEN shell -> OKAY + WRTE + CLSE。"""
import socket, struct, sys

CNXN, AUTH, OPEN, OKAY, WRTE, CLSE = 0x4e584e43, 0x48545541, 0x4e45504f, 0x59414b4f, 0x45545257, 0x45534c43

def send(conn, cmd, arg0, arg1, payload=b""):
    crc = sum(payload) & 0xFFFFFFFF
    conn.sendall(struct.pack("<6I", cmd, arg0, arg1, len(payload), crc, cmd ^ 0xFFFFFFFF) + payload)
    print(f"-> cmd={cmd:08x} arg0={arg0} arg1={arg1} len={len(payload)}", flush=True)

def recv_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("closed")
        buf += chunk
    return buf

def shell_response(payload):
    """Deterministic synthetic Android TV, not a claim of real-device coverage."""
    command = payload.rstrip(b"\x00").decode("utf-8", errors="replace")
    if command == "shell:getprop":
        return (b"[ro.product.brand]: [TCL]\n[ro.product.model]: [FakeTV]\n"
                b"[ro.build.version.release]: [9]\n[ro.build.version.sdk]: [28]\n")
    if "query-activities" in command and "category.HOME" in command:
        return (b"2 activities found:\nActivity #0:\n  com.vendor.launcher/.Main\n"
                b"Activity #1:\n  com.gathin.tvhome/.MainActivity\n")
    if "resolve-activity" in command and "category.HOME" in command:
        return b"priority=0 preferredOrder=0\ncom.vendor.launcher/.Main\n"
    if "pm list packages -s" in command:
        return b"package:com.vendor.launcher\n"
    if "pm list packages -d" in command:
        return b"package:com.example.disabled\n"
    if "pm list packages" in command:
        return b"package:com.vendor.launcher\npackage:com.gathin.tvhome\n"
    if "df -h /data" in command:
        return b"/dev/block/data 4G 1G 3G 25% /data\n"
    if "dumpsys activity activities" in command:
        return b"mResumedActivity: ActivityRecord{abc u0 com.vendor.launcher/.Main t5}\n"
    if "input keyevent" in command:
        return b""
    return b"TCL\n"

def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5555
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(1)
    print(f"fake adb listening {port}", flush=True)
    conn, addr = srv.accept()
    print(f"accepted {addr}", flush=True)
    auth_round = 0
    while True:
        header = recv_exact(conn, 24)
        cmd, arg0, arg1, length, crc, magic = struct.unpack("<6I", header)
        payload = recv_exact(conn, length) if length else b""
        print(f"<- cmd={cmd:08x} arg0={arg0} arg1={arg1} len={length} {payload[:60]!r}", flush=True)
        if cmd == CNXN:
            auth_round += 1
            send(conn, AUTH, 1, 0, bytes(range(20)))
        elif cmd == AUTH and arg0 == 2:  # 签名 -> 再发 token，逼客户端走公钥
            auth_round += 1
            send(conn, AUTH, 1, 0, bytes(range(20, 40)))
        elif cmd == AUTH and arg0 == 3:  # 公钥 -> 连接成功
            send(conn, CNXN, 0x01000000, 256 * 1024, b"device::ro.product.name=fakeTCL;ro.product.model=FakeTV;\x00")
        elif cmd == OPEN:
            local = arg0
            send(conn, OKAY, 7, local)
            send(conn, WRTE, 7, local, shell_response(payload))
            send(conn, CLSE, 7, local)
        elif cmd in (OKAY, CLSE):
            pass
        else:
            print("unknown cmd, ignoring", flush=True)

if __name__ == "__main__":
    main()
