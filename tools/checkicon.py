#!/usr/bin/env python3
"""校验设置包图标：必须是合法 PNG、尺寸必须是 29/58/87 三档。

用法：python3 tools/checkicon.py Prefs/Resources

为什么单独做这一步：
  0.3.55 及之前的 icon.png 是 58×58 —— 而 PSLinkCell 给图标的槽位只有 29×29。
  PNG 不带 DPI 元数据时 iOS 把 1px 当 1pt，于是图标被撑到 58pt，
  设置页里看起来就是「这个插件图标特别大」。这条断言把尺寸钉死。
  另外用 contents API 写二进制会退化成 base64 文本，这里连 PNG 头一起查。
"""
import struct
import sys
import os

EXPECT = [('icon.png', 29), ('icon@2x.png', 58), ('icon@3x.png', 87)]
SIG = b'\x89PNG\r\n\x1a\n'


def main():
    d = sys.argv[1] if len(sys.argv) > 1 else 'Prefs/Resources'
    bad = 0
    for name, want in EXPECT:
        p = os.path.join(d, name)
        if not os.path.exists(p):
            print(f'✗ {name} 不存在于 {d}')
            bad += 1
            continue
        b = open(p, 'rb').read()
        if b[:8] != SIG:
            print(f'✗ {name} 不是 PNG（头={b[:12]!r}）'
                  f'——很可能是被当成文本写进去的 base64')
            bad += 1
            continue
        # IHDR 的宽高在固定偏移：8 字节签名 + 4 长度 + 4 类型 "IHDR"
        w, h = struct.unpack('>II', b[16:24])
        if (w, h) != (want, want):
            print(f'✗ {name} 是 {w}x{h}，应为 {want}x{want}')
            bad += 1
            continue
        print(f'✓ {name} {w}x{h} ({len(b)} B)')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
