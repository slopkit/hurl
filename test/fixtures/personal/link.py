# HTTP over the link-local address that IPv6 gives to everybody: link.py <address>
# <port>. Ends with 0 when it was answered.
import socket
import sys

c = socket.create_connection((sys.argv[1] + "%eth0", int(sys.argv[2])), 4)
c.sendall(b"GET /hostname HTTP/1.0\r\n\r\n")
sys.exit(0 if c.recv(100) else 1)
