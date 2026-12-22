#!/usr/bin/env python3
# advisor-512.png から Mac OS X 10.4 Tiger で表示できる Advisor.icns を作る。
#
# 今の macOS の iconutil が作る .icns は PNG 形式の要素 (ic07 など) だけで、
# Tiger はそれを読めない。そこで Tiger 時代の形式 (RLE圧縮のRGB + 8bitマスク)
# の要素 it32/ih32/il32/is32 と t8mk/h8mk/l8mk/s8mk を自前で書き出す。
#
# 使い方: python3 make_icns.py  (Pillow が必要。実行はこのフォルダで)
#         advisor.svg を直したら、先に advisor-512.png を作り直すこと。
import os
import struct
import sys

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "advisor-512.png")
OUT = os.path.join(HERE, "..", "Advisor.icns")

# (サイズ, RGB要素の型, マスク要素の型)
SIZES = [
    (128, b"it32", b"t8mk"),
    (48, b"ih32", b"h8mk"),
    (32, b"il32", b"l8mk"),
    (16, b"is32", b"s8mk"),
]


def packbits(data):
    """icns 用のRLE。0x00-0x7F: 続く n+1 バイトをそのまま、
    0x80-0xFF: 次の1バイトを n-125 回(3〜130回)繰り返す。"""
    out = bytearray()
    i, n = 0, len(data)
    while i < n:
        j = i
        while j < n and j - i < 130 and data[j] == data[i]:
            j += 1
        if j - i >= 3:
            out.append(0x80 + (j - i) - 3)
            out.append(data[i])
            i = j
            continue
        lit = bytearray()
        while i < n and len(lit) < 128:
            if i + 2 < n and data[i] == data[i + 1] == data[i + 2]:
                break
            lit.append(data[i])
            i += 1
        out.append(len(lit) - 1)
        out += lit
    return bytes(out)


def element(kind, payload):
    return kind + struct.pack(">I", len(payload) + 8) + payload


def main():
    src = Image.open(SRC).convert("RGBA")
    parts = []
    for size, rgb_kind, mask_kind in SIZES:
        im = src.resize((size, size), Image.LANCZOS)
        r, g, b, a = im.split()
        rgb = b"".join(packbits(ch.tobytes()) for ch in (r, g, b))
        if rgb_kind == b"it32":
            rgb = b"\x00\x00\x00\x00" + rgb  # it32 だけ先頭に4バイトのゼロが要る
        parts.append(element(rgb_kind, rgb))
        parts.append(element(mask_kind, a.tobytes()))
    body = b"".join(parts)
    with open(OUT, "wb") as f:
        f.write(b"icns" + struct.pack(">I", len(body) + 8) + body)
    print("wrote", os.path.normpath(OUT))


if __name__ == "__main__":
    sys.exit(main())
