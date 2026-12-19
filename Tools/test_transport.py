"""Run the Swift ADB client against a loopback fixture that resets connections and emulates a TCL package installer."""
import socket
import struct
import subprocess
import sys
import tempfile
import pathlib
from fake_adb import send, recv_exact, CNXN, OPEN, OKAY, WRTE, CLSE

data = bytes(i % 251 for i in range(70001))
requests = []
checks = []
def serve(sock, step):
    stream = bytearray()
    received = bytearray()
    writing = None
    contents = bytearray()
    prefix = b'Get install_switch_flag: 1\r\ninstall apk has be enabled from pm by user!\r\n'
    with sock.accept()[0] as conn:
        conn.settimeout(8)
        while True:
            op, local, _, n, crc, magic = struct.unpack('<6I', recv_exact(conn, 24))
            assert magic == op ^ 0xffffffff
            assert n <= 2048
            payload = recv_exact(conn, n)
            assert crc == sum(payload)
            if op == CNXN:
                send(conn, CNXN, 0x01000000, 2048, b'device::ro.product.model=MiTV;features=cmd\0')
            elif op == OPEN:
                send(conn, OKAY, 7, local)
                if payload == b'sync:\0':
                    assert step in [0,1]
                    continue
                requests.append(payload)
                if payload.startswith(b'shell:stat '):
                    assert received == data
                    reply = b'70001\r\n' if b'statonly.apk' in payload else b'stat: unsupported %s (SDK 28)\r\n'
                elif payload.startswith(b'shell:wc '):
                    reply = b' 70001\r\n' if b'wc.apk' in payload else b'\r\n'
                elif payload == b'shell:pm install-create -r -S 70001\0':
                    seq = requests.count(payload)
                    assert seq <= 4
                    if seq == 3:
                        reply = b'Get install_switch_flag: 0\ninstall apk has be disabled from pm by system default!\n'
                    else:
                        reply = prefix + f'Success: created install session [{seq}]\n'.encode()
                elif payload.startswith(b'exec:pm install-write '):
                    assert payload == f'exec:pm install-write -S 70001 {seq} base.apk -\0'.encode()
                    assert seq in (1, 2, 4) and writing is None
                    writing = local
                    contents.clear()
                    continue
                elif payload == b'shell:pm install-abandon 2\0':
                    assert seq == 2
                    reply = b'Success\n'
                elif payload == b'shell:pm install-commit 1\0':
                    assert seq == 1 and contents == data
                    reply = prefix + b'Success\n'
                elif payload == b'shell:pm install-commit 4\0':
                    assert step == 2 and seq == 4 and contents == data
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                    return
                elif payload.startswith(b'shell:pm install '):
                    assert step == 1
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                    return
                else:
                    assert step in (2, 3) and payload == b'shell:pm path com.example.test\0'
                    reply = b'package:/data/app/com.example.test/base.apk\n'
                send(conn, WRTE, 7, local, reply)
                send(conn, CLSE, 7, local)
            elif op == WRTE:
                if writing is not None:
                    assert local == writing
                    contents += payload
                    assert len(contents) <= len(data)
                    send(conn, OKAY, 7, local)
                    if len(contents) == len(data):
                        assert contents == data
                        reported = 70000 if seq == 2 else 70001
                        send(conn, WRTE, 7, local, prefix + f'Success: streamed {reported} bytes\n'.encode())
                        send(conn, CLSE, 7, local)
                        writing = None
                    continue
                stream += payload
                if step == 0 and len(stream) > 3000:
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                    return
                send(conn, OKAY, 7, local)
                while len(stream) >= 8:
                    kind, length = struct.unpack('<4sI', stream[:8])
                    if kind == b'DONE':
                        assert received == data
                        send(conn, WRTE, 7, local, b'OKAY\0\0\0\0')
                        stream.clear()
                        break
                    if len(stream) < 8+length:
                        break
                    path = bytes(stream[8:8+length])
                    if kind == b'STAT':
                        assert received == data
                        checks.append(path)
                        size = {
                            b'/data/local/tmp/app.orchard.tv-ABCDEF.apk': 3273085,
                            b'/data/local/tmp/fixture.apk': len(data),
                            b'/data/local/tmp/short.apk': len(data)-1,
                            b'/data/local/tmp/settle.apk': 0 if checks.count(path)==1 else len(data)
                        }.get(path)
                        frame = struct.pack('<4sIII', b'STAT', 0o100644 if size is not None else 0, size or 0, 0)
                        if b'wc.apk' in path:
                            frame = b'FAIL\x03\0\0\0bad'
                        send(conn, WRTE, 7, local, frame[:3])
                        send(conn, WRTE, 7, local, frame[3:])
                    elif kind == b'RECV':
                        assert path.rsplit(b'/',1)[1] in [b'readback.apk', b'corrupt.apk', b'partial.apk']
                        body = data
                        if b'corrupt' in path:
                            body = b'\x11'+body[1:]
                        if b'partial' in path:
                            body = body[:-1]
                        for offset in range(0, len(body), 2040):
                            fragment = body[offset:offset+2040]
                            send(conn, WRTE, 7, local, struct.pack('<4sI',b'DATA',len(fragment))+fragment)
                        send(conn, WRTE, 7, local, b'DONE'+bytes(4))
                    elif kind == b'DATA':
                        received += stream[8:8+length]
                    else:
                        assert kind == b'SEND'
                    del stream[:8+length]
            elif op == CLSE and step == 3:
                return
            else:
                assert op in (CLSE, OKAY)

if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp, socket.socket() as listener:
        path = pathlib.Path(tmp)/'fixture.bin'
        path.write_bytes(data)
        listener.bind(('127.0.0.1', 0))
        listener.listen()
        listener.settimeout(12)
        child = subprocess.Popen([sys.argv[1],str(listener.getsockname()[1]),str(path)])
        try:
            for step in range(4):
                serve(listener,step)
            assert child.wait(timeout=10) == 0
            assert checks.count(b"/data/local/tmp/short.apk") == 2
            assert not any(b"fixture.apk" in q and b"pm install" not in q for q in requests)
            assert sum(r.startswith(b'shell:pm install ') for r in requests) == 1
            assert [r for r in requests if b'install-commit' in r] == [b'shell:pm install-commit 1\0', b'shell:pm install-commit 4\0']
            assert requests.count(b'shell:pm install-abandon 2\0') == 1
            assert requests[-1] == b'shell:pm path com.example.test\0'
            print('PASS: negotiated frames, transfer retry, install exactly once, read-only verification')
        finally:
            if child.poll() is None:
                child.kill()
