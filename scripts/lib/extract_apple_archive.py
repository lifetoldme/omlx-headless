#!/usr/bin/env python3
"""Extract Apple's AEA-decrypted MobileAsset archive (AA01 + pbzx + inner AA01).

Used by setup-metal-toolchain.sh. An Apple MobileAsset .aar decrypts to an
AA01 stream of metadata entries around a pbzx stream that holds the real
archive (file entries with DAT blobs). Walk it in place and write the files.
"""

import lzma
import os
import sys


class Reader:
    def __init__(self, f, limit=None):
        self.f = f
        self.left = limit

    def read_exact(self, n):
        if self.left is not None and n > self.left:
            raise EOFError("past limit")
        b = self.f.read(n)
        if len(b) != n:
            raise EOFError("short read %d/%d" % (len(b), n))
        if self.left is not None:
            self.left -= n
        return b

    def read(self, n):
        if self.left is not None:
            n = min(n, self.left)
        return self.f.read(n)

    def skip(self, n):
        while n > 0:
            b = self.read(min(n, 1 << 20))
            if not b:
                raise EOFError("skip short")
            n -= len(b)


def le(b):
    return int.from_bytes(b, "little")


def read_entry(r):
    try:
        hd = r.read_exact(6)
    except EOFError:
        return None
    if hd[:4] != b"AA01":
        raise ValueError("bad magic %r" % hd[:4])
    h = r.read_exact(le(hd[4:6]) - 6)
    typ = 0
    path = ""
    blobs = []
    o = 0
    while o + 4 <= len(h):
        key = h[o:o + 3].decode("latin1")
        t = chr(h[o + 3])
        o += 4
        if t in "1248":
            n = int(t)
            v = le(h[o:o + n])
            o += n
            if key == "TYP":
                typ = v
        elif t == "*":
            pass
        elif t == "P":
            n = le(h[o:o + 2])
            o += 2
            if key == "PAT":
                path = h[o:o + n].decode("utf-8", "replace")
            o += n
        elif t in "TS":
            o += 12
        elif t in "ABC":
            n = {"A": 2, "B": 4, "C": 8}[t]
            v = le(h[o:o + n])
            o += n
            blobs.append((key, v))
        elif t == "F":
            o += 4
        elif t == "G":
            o += 20
        elif t == "H":
            o += 32
        elif t == "I":
            o += 48
        elif t == "J":
            o += 64
        else:
            raise ValueError("unknown field %s%s" % (key, t))
    return {"typ": typ, "path": path, "blobs": blobs}


def pbzx_chunks(f, limit):
    b = Reader(f, limit)
    if b.read_exact(4) != b"pbzx":
        raise ValueError("not pbzx")
    b.read_exact(8)  # flags
    while True:
        try:
            hd = b.read_exact(16)
        except EOFError:
            break
        size = int.from_bytes(hd[:8], "big")
        stored = int.from_bytes(hd[8:], "big")
        if stored == 0 and size == 0:
            break
        chunk = b.read_exact(stored)
        if chunk.startswith(b"\xfd7zXZ\x00"):
            yield lzma.decompress(chunk)
        else:
            yield chunk


class Pbzx(Reader):
    def __init__(self, f, limit):
        self.gen = pbzx_chunks(f, limit)
        self.buf = b""
        self.pos = 0
        self.left = None
        self.f = None

    def read_exact(self, n):
        b = self.read(n)
        if len(b) != n:
            raise EOFError("short pbzx read")
        return b

    def read(self, n):
        out = bytearray()
        while len(out) < n:
            if self.pos >= len(self.buf):
                try:
                    self.buf = next(self.gen)
                    self.pos = 0
                except StopIteration:
                    break
                if not self.buf:
                    continue
            k = min(n - len(out), len(self.buf) - self.pos)
            out += self.buf[self.pos:self.pos + k]
            self.pos += k
        return bytes(out)


def walk(r, out):
    while True:
        e = read_entry(r)
        if e is None:
            return
        typ = chr(e["typ"]) if e["typ"] else "?"
        for key, size in e["blobs"]:
            if typ == "M" and key == "DAT" and size > (1 << 20):
                p = Pbzx(r, size)
                walk(p, out)
                if p.left:
                    p.skip(p.left)
            elif out is not None and typ == "F" and key == "DAT":
                dst = os.path.join(out, e["path"])
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as w:
                    left = size
                    while left > 0:
                        b = r.read(min(left, 1 << 20))
                        if not b:
                            raise EOFError("blob short")
                        w.write(b)
                        left -= len(b)
                print("wrote %s (%d bytes)" % (dst, size), flush=True)
            else:
                if size:
                    r.skip(size)
        if out is not None and typ == "D" and e["path"]:
            os.makedirs(os.path.join(out, e["path"]), exist_ok=True)


def main():
    if len(sys.argv) != 3:
        print("usage: extract_apple_archive.py <archive> <outdir>", file=sys.stderr)
        return 2
    os.makedirs(sys.argv[2], exist_ok=True)
    with open(sys.argv[1], "rb") as f:
        walk(Reader(f), sys.argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main())
