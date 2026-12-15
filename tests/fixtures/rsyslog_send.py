#!/usr/bin/env python3
"""Send one syslog packet over UDP from a chosen source address (tests/test_rsyslog.sh).

  rsyslog_send.py PORT SRC_IP HOSTNAME TAG [MESSAGE]

The packet is RFC 3164: <13>Dec 15 12:30:00 HOSTNAME TAG: MESSAGE. The source address
(127.0.0.x) is what the receiver sees as the sender, whatever HOSTNAME claims.
"""
import socket
import sys

port, src, host, tag = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
msg = sys.argv[5] if len(sys.argv) > 5 else "test message"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind((src, 0))
s.sendto(f"<13>Dec 15 12:30:00 {host} {tag}: {msg}".encode(), ("127.0.0.1", port))
s.close()
