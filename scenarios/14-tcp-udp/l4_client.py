#!/usr/bin/env python3
"""TCP/UDP client for scenario 14 (standard library only).

usage: l4_client.py tcp ADDR PORT N   - N new TCP connections, one line each; plus
                                        3 lines on one connection
       l4_client.py udp ADDR PORT N   - N UDP datagrams, each from a new source port
Prints every reply from the echo server ("<pod> <proto> <peer>: <message>").
"""
import socket, sys

proto, addr, port, n = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
if proto == "tcp":
    for i in range(n):
        with socket.create_connection((addr, port), timeout=10) as s:
            s.sendall(f"connection {i + 1}\n".encode())
            print(s.makefile().readline().rstrip())
    with socket.create_connection((addr, port), timeout=10) as s:   # one long-lived connection
        f = s.makefile("rw")
        for i in range(3):
            f.write(f"same connection, line {i + 1}\n"); f.flush()
            print(f.readline().rstrip())
else:
    for i in range(n):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:   # new socket = new source port
            s.settimeout(5)
            for attempt in range(3):   # UDP is lossy: retry
                s.sendto(f"datagram {i + 1}".encode(), (addr, port))
                try:
                    print(s.recvfrom(2048)[0].decode().rstrip()); break
                except socket.timeout:
                    if attempt == 2: print(f"datagram {i + 1}: no reply")
