#!/usr/bin/env python3
# 季伯键盘设置页图标重绘：按 iOS PSLinkCell 的标准 29pt 槽位出三档
#   原来 icon.png=58 / @2x=87 / @3x=174 全部是 2 倍大
#   → 设置页里图标被撑到 58pt，比旁边系统插件大一圈。
#   正确：29 / 58 / 87（1x / 2x / 3x）
#
# ★ 为什么图标改成构建时生成，而不是仓库里放二进制：
#   GitHub 的 contents API 把 PNG 当文本写进去会双重编码，
#   仓库里那份 icon.png 读出来是一串 base64 文字、根本不是图片。
#   这个脚本只依赖 Pillow，二进制永远是干净的。
#
# 几何全部取自原 174px 图的实测值（ANCHOR=174 基准），
# 是「照原样重采样」不是重设计：
#   底板圆角 R≈33（由 y=0 处首个不透明像素 x=29 反推）
#   渐变 顶 #7360F6 → 底 #B66C9D（垂直）
#   白键 2 行 × 4 列，列 x=19/55/90/126 宽 28；行 y=52 高 23、y=82 高 24，圆角 R≈6
#   橙键 x 50..123，y 113..135，圆角 R≈11，色 #FFB03A
from PIL import Image, ImageDraw
import sys

ANCHOR = 174.0   # 原图基准尺寸
SS = 4           # 超采样倍数（先画大再缩，29px 那一档也不糊）


def px(v, size):
    return v / ANCHOR * size


def render(size):
    S = int(size) * SS
    im = Image.new('RGBA', (S, S), (0, 0, 0, 0))

    # ---- 底板：垂直渐变 ----
    grad = Image.new('RGBA', (1, S))
    gd = ImageDraw.Draw(grad)
    top = (115, 93, 246)
    bot = (182, 108, 157)
    for y in range(S):
        t = y / max(1, S - 1)
        c = tuple(int(round(top[i] + (bot[i] - top[i]) * t)) for i in range(3))
        gd.point((0, y), fill=c + (255,))
    grad = grad.resize((S, S))

    R = int(round(px(33, size))) * SS
    mask = Image.new('L', (S, S), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, S - 1, S - 1], radius=R, fill=255)
    im.paste(grad, (0, 0), mask)

    d = ImageDraw.Draw(im)

    # ---- 2 行 × 4 列 白键 ----
    cols = [19, 55, 90, 126]
    rows = [(52, 23), (82, 24)]
    kr = max(2, int(round(px(6, size)))) * SS
    for ry, rh in rows:
        for cx in cols:
            x0 = int(round(px(cx, size))) * SS
            y0 = int(round(px(ry, size))) * SS
            x1 = int(round(px(cx + 28, size))) * SS
            y1 = int(round(px(ry + rh, size))) * SS
            d.rounded_rectangle([x0, y0, x1 - 1, y1 - 1], radius=kr,
                                fill=(255, 255, 255, 255))

    # ---- 橙键 ----
    orr = max(3, int(round(px(11, size)))) * SS
    d.rounded_rectangle(
        [int(round(px(50, size))) * SS, int(round(px(113, size))) * SS,
         int(round(px(123, size))) * SS - 1, int(round(px(135, size))) * SS - 1],
        radius=orr, fill=(255, 176, 58, 255))

    return im.resize((int(size), int(size)), Image.LANCZOS)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else 'Prefs/Resources'
    for name, size in [('icon.png', 29), ('icon@2x.png', 58), ('icon@3x.png', 87)]:
        img = render(size)
        assert img.size == (size, size)
        img.save(f'{out}/{name}', 'PNG', optimize=True)
        print(f'{name} -> {size}x{size}')


if __name__ == '__main__':
    main()
