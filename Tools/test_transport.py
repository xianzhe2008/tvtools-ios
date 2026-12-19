"""Run the Swift ADB client against a loopback fixture that resets two connections."""
import socket
import struct
import subprocess
import sys
import tempfile
import pathlib
from fake_adb import send, recv_exact, CNXN, OPEN, OKAY, WRTE, CLSE

data = bytes(i % 251 for i in range(70001))
requests = []
def serve(sock, step):
    stream = bytearray()
    received = bytearray()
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
                    reply = b'70001\n'
                elif payload.startswith(b'shell:pm install '):
                    assert step == 1
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                    return
                else:
                    assert step == 2 and payload == b'shell:pm path com.example.test\0'
                    reply = b'package:/data/app/com.example.test/base.apk\n'
                send(conn, WRTE, 7, local, reply)
                send(conn, CLSE, 7, local)
            elif op == WRTE:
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
                    if kind == b'DATA':
                        received += stream[8:8+length]
                    else:
                        assert kind == b'SEND'
                    del stream[:8+length]
            elif op == CLSE and step == 2:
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
            for step in range(3):
                serve(listener,step)
            assert child.wait(timeout=10) == 0
            assert len(requests)==3 and sum(r.startswith(b'shell:pm install ') for r in requests) == 1
            print('PASS: negotiated frames, transfer retry, install exactly once, read-only verification')
        finally:
            if child.poll() is None:
                child.kill()
