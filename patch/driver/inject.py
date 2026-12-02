#!/usr/bin/env python3
# 在 Mach-O 头部空隙里原地插入一条 LC_LOAD_DYLIB，不移动任何段数据
import struct, sys, os

DYLIB = "@executable_path/Frameworks/libYLsniff.dylib"

def align8(n):
    return (n + 7) & ~7

def main(exe):
    data = bytearray(open(exe, "rb").read())
    magic, cpu, sub, ft, ncmds, sizeofcmds, flags, res = struct.unpack_from("<IiiIIIII", data, 0)
    if magic != 0xFEEDFACF:
        print("不是 64 位 Mach-O: %x" % magic); sys.exit(1)

    off = 32
    limit = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:
            segname = bytes(data[off + 8:off + 24]).split(b"\0")[0]
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            if segname == b"__TEXT":
                first = off + 72
                sec_off = struct.unpack_from("<I", data, first + 48)[0]
                limit = sec_off
                break
        off += cmdsize
    if limit is None:
        print("没找到 __TEXT"); sys.exit(1)

    name = DYLIB.encode() + b"\0"
    cmdsize = align8(24 + len(name))
    lc = bytearray(cmdsize)
    struct.pack_into("<IIIIII", lc, 0, 0x0C, cmdsize, 24, 2, 0x10000, 0x10000)
    lc[24:24 + len(name)] = name

    end = 32 + sizeofcmds
    if end + cmdsize > limit:
        print("头部空隙不足: need=%d limit=%d" % (end + cmdsize, limit)); sys.exit(1)

    data[end:end + cmdsize] = lc
    struct.pack_into("<II", data, 16, ncmds + 1, sizeofcmds + cmdsize)
    open(exe, "wb").write(data)
    print("OK 注入 %s  cmdsize=%d  头部占用 %d/%d" % (DYLIB, cmdsize, end + cmdsize, limit))

if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else
         "stage/Payload/eDrive_ZhongXing.app/eDrive_ZhongXing")
