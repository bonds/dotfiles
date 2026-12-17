#!/usr/bin/env python3
"""Apply a resource-fork icon blob (from mk-rf.py) to a file as a custom icon.

Usage: set-icon-xattr.py <rf-blob> <target-file>
"""
import ctypes
import os
import sys

if len(sys.argv) != 3:
    sys.exit("usage: set-icon-xattr.py <rf-blob> <target-file>")

rf = open(sys.argv[1], "rb").read()
# FinderInfo flags: kHasCustomIcon (0x0400) at bytes 8-9.
finder_info = bytes.fromhex(
    "0000000000000000040000000000000000000000000000000000000000000000"
)

libc = ctypes.CDLL("libc.dylib", use_errno=True)
libc.setxattr.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_size_t,
    ctypes.c_uint32,
    ctypes.c_int,
]
libc.setxattr.restype = ctypes.c_int

target = sys.argv[2].encode()
for name, value in [
    ("com.apple.FinderInfo", finder_info),
    ("com.apple.ResourceFork", rf),
]:
    if libc.setxattr(target, name.encode(), value, len(value), 0, 0) != 0:
        err = ctypes.get_errno()
        sys.exit(f"setxattr {name} on {sys.argv[2]}: {os.strerror(err)}")
