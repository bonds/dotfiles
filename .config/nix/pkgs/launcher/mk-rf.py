#!/usr/bin/env python3
"""Turn an .icns file into a macOS resource-fork blob for a custom file icon.

Usage: mk-rf.py <icon.icns> <out-rf>

This is what NSWorkspace setIcon writes to com.apple.ResourceFork for a file:
a 256-byte header, the resource data ('icns' resource), and a 50-byte map.
Setting it plus the kHasCustomIcon flag in com.apple.FinderInfo (done by
set-icon-xattr.py) makes NSWorkspace/Login Items show the icon for a bare
executable.
"""
import struct
import sys

if len(sys.argv) != 3:
    sys.exit("usage: mk-rf.py <icon.icns> <out-rf>")

icns = open(sys.argv[1], "rb").read()
data = struct.pack(">I", len(icns)) + icns
data_off = 0x100
map_off = data_off + len(data)
map_len = 50
header = struct.pack(">IIII", data_off, map_off, len(data), map_len)
# Fixed map body (type list: one 'icns' resource, id -16455, offset 0).
map_body = bytes.fromhex(
    "0800000013000000001c0032000069636e730000000abfb9ffff0000000004000000"
)
blob = header + b"\x00" * (data_off - len(header)) + data + header + map_body
open(sys.argv[2], "wb").write(blob)
