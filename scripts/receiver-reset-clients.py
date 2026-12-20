#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
# SPDX-License-Identifier: FSL-1.1-ALv2
"""Send requests to the receiver and reset each connection before reading the reply.

Usage: receiver-reset-clients.py PORT COUNT. A receiver that dies of SIGPIPE when a
client goes away mid-response (#251) refuses the later connections, so this fails.
"""
import socket
import struct
import sys

port, count = int(sys.argv[1]), int(sys.argv[2])
for _ in range(count):
    client = socket.create_connection(("127.0.0.1", port), timeout=5)
    # Linger zero: close sends a reset rather than a normal close.
    client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    client.sendall(b"GET /health HTTP/1.1\r\nHost: receiver\r\n\r\n")
    client.close()
print(f"reset {count} connections")
