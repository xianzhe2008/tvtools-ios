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
            send(conn, WRTE, 7, local, b"TCL\n")
            send(conn, CLSE, 7, local)
        elif cmd in (OKAY, CLSE):
            pass
        else:
            print("unknown cmd, ignoring", flush=True)

if __name__ == "__main__":
    main()
