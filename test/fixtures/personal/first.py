# The first thing a pod does: first.py <address> <port>. Says how long it took to
# get a connection, if there was one in 15 seconds.
import socket
import sys
import time

start = time.time()
while time.time() - start < 15:
    try:
        socket.create_connection((sys.argv[1], int(sys.argv[2])), 0.05)
    except OSError:
        continue
    print("connected after", time.time() - start, flush=True)
    sys.exit()
print("never connected", flush=True)
