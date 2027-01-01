"""Fills /data/hostile with what a backup must not stumble over.."""
import fcntl
import os
import socket
import struct

os.makedirs("/data/hostile/" + "/".join(["deep"] * 60))
os.chdir("/data/hostile")
for name, to in {"shadow": "/etc/shadow", "up": "../../../..", "loop": "loop", "all": "/", "key": "/run/keys/store-secret"}.items():
    os.symlink(to, name)
os.mkfifo("fifo")
socket.socket(socket.AF_UNIX).bind("socket")
for name in (b"new\nline", b"\x1b[2Jescape", b"not \xff\xfe utf-8", b"--option", b" ", b"n" * 255, b"*?[a]"):
    with open(name, "wb") as file:
        file.write(name)
with open("root", "w") as file:
    file.write("#!/bin/sh\nid\n")
os.chmod("root", 0o4755)
os.link("root", "the same")
with open("nobody", "w") as file:
    file.write("x")
os.chmod("nobody", 0)
with open("holes", "wb") as file:
    file.truncate(5_000_000)
here = os.open("/data", os.O_RDONLY)
# Its volume is a directory of a subvolume with much else, so a snapshot of that
# would have the files of everybody.
SUBVOL_CREATE, SNAP_CREATE_V2 = 0x5000940E, 0x50009417
for what, call, args in (
    ("subvolume", SUBVOL_CREATE, struct.pack("=q4088s", 0, b"inner")),
    ("snapshot", SNAP_CREATE_V2, struct.pack("=q2Q32s4040s", here, 0, 0, b"", b"everything")),
):
    try:
        fcntl.ioctl(here, call, bytearray(args))
    except OSError as e:
        print(f"no {what}: {e}")
    else:
        print(f"a {what}")
