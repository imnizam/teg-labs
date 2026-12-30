#!/usr/bin/env python3
"""Minimal WebSocket client (standard library only) for scenario 13.

usage: ws_client.py HOST CONNECT_ADDR CA_FILE MESSAGE...
Opens wss://HOST/ over TLS to CONNECT_ADDR:443 (SNI and Host = HOST), prints the
handshake status, the server's greeting, and the echo of every MESSAGE sent
over the same connection, then closes cleanly.
"""
import base64, os, socket, ssl, struct, sys

host, addr, ca, messages = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]

def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise EOFError("connection closed")
        buf += chunk
    return buf

def recv_frame(s):
    b1, b2 = recv_exact(s, 2)
    n = b2 & 0x7F
    if n == 126:
        n = struct.unpack("!H", recv_exact(s, 2))[0]
    elif n == 127:
        n = struct.unpack("!Q", recv_exact(s, 8))[0]
    return b1 & 0x0F, recv_exact(s, n)

def send_frame(s, payload, opcode=0x1):
    mask = os.urandom(4)  # clients must mask frames
    data = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    n = len(payload)
    hdr = bytes([0x80 | opcode]) + (bytes([0x80 | n]) if n < 126 else bytes([0xFE]) + struct.pack("!H", n))
    s.sendall(hdr + mask + data)

ctx = ssl.create_default_context(cafile=ca)
# Python 3.13+ adds VERIFY_X509_STRICT, which rejects the demo certificates
# (no Authority Key Identifier). Chain and hostname are still verified.
ctx.verify_flags &= ~getattr(ssl, "VERIFY_X509_STRICT", 0)
ctx.set_alpn_protocols(["http/1.1"])  # classic Upgrade handshake (HTTP/1.1)
s = ctx.wrap_socket(socket.create_connection((addr, 443), timeout=10), server_hostname=host)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f"GET / HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
head = b""
while b"\r\n\r\n" not in head:
    head += s.recv(1)
lines = head.decode().split("\r\n")
print("handshake:", lines[0])
for l in lines[1:]:
    if l.lower().startswith(("upgrade:", "connection:", "sec-websocket-accept:")):
        print("  " + l)
_, greeting = recv_frame(s)
print("server says:", greeting.decode())
for m in messages:
    send_frame(s, m.encode())
    op, data = recv_frame(s)
    print(f"sent {m!r} -> received {data.decode()!r}")
send_frame(s, struct.pack("!H", 1000), opcode=0x8)  # close
op, data = recv_frame(s)
print("close:", "acknowledged" if op == 0x8 else f"opcode {op}")
