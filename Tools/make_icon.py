"""Clicky's app icon, drawn from signed distance fields (exact anti-aliasing at any size).

  python -I Tools/make_icon.py [--concept shutter|lens|focus] [--preview SHEET.png] [--no-install]
                               [--compare lens,focus --compare-out SHEET.png]

Writes App/Assets.xcassets/AppIcon.appiconset: AppIcon.png (default appearance), AppIcon-Dark.png and
AppIcon-Tinted.png (1024 px, the dark and tinted home-screen styles) and Contents.json. --preview also draws a sheet
with all three concepts at home-screen sizes, for choosing.

Palette from the look ("Cool Natural Cine"): teal shadows, warm-white highlights, an amber accent (the app's selected
lens / flash colour). The default icon carries the look's glow (halation) and a faint film grain.
"""
import argparse
import json
import os

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFont

N = 1024
Y, X = np.mgrid[0:N, 0:N].astype(np.float32) + 0.5
HERE = os.path.dirname(os.path.abspath(__file__))
ICONSET = os.path.join(HERE, '..', 'App', 'Assets.xcassets', 'AppIcon.appiconset')


def lin(hexstr):
    c = np.array([int(hexstr[i:i + 2], 16) for i in (1, 3, 5)], np.float32) / 255
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4).astype(np.float32)


def srgb(x):
    x = np.clip(x, 0, 1)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055)


def cover(d):
    """Coverage of a shape from its signed distance in pixels (1 px anti-aliasing)."""
    return np.clip(0.5 - d, 0, 1).astype(np.float32)


def circle(cx, cy, r):
    return np.hypot(X - cx, Y - cy) - r


def ring(cx, cy, r, w):
    return np.abs(np.hypot(X - cx, Y - cy) - r) - w / 2


def capsule(a, b, r):
    pa = np.stack([X - a[0], Y - a[1]], -1)
    ba = np.array([b[0] - a[0], b[1] - a[1]], np.float32)
    h = np.clip((pa @ ba) / (ba @ ba), 0, 1)
    return np.linalg.norm(pa - h[..., None] * ba, axis=-1) - r


def blur(a, s):
    return cv2.GaussianBlur(a, (0, 0), s)


class Layer:
    """Premultiplied linear-light RGBA."""

    def __init__(self):
        self.rgb = np.zeros((N, N, 3), np.float32)
        self.a = np.zeros((N, N), np.float32)

    def paint(self, color, alpha):
        color = np.broadcast_to(np.asarray(color, np.float32), (N, N, 3))
        self.rgb = color * alpha[..., None] + self.rgb * (1 - alpha[..., None])
        self.a = alpha + self.a * (1 - alpha)


AMBER, WARM_WHITE, WARM_SHADE = lin('#FFB52E'), lin('#F8F4EC'), lin('#E2D9C9')


def background():
    t = np.clip((X + Y) / (2 * N), 0, 1)[..., None]           # diagonal: light top-left -> deep bottom-right
    bg = lin('#2C6170') * (1 - t) + lin('#07161C') * t
    r = np.hypot(X - N / 2, Y - N / 2) / (N * 0.72)
    return bg * (1 - 0.45 * r ** 2)[..., None]                 # vignette


def warm_white(top, bottom):
    s = np.clip((Y - top) / (bottom - top), 0, 1)[..., None]
    return WARM_WHITE * (1 - s) + WARM_SHADE * s


def shutter(mode='default'):
    """The app's shutter button, with three amber click marks."""
    cx, cy = 480, 548
    fg = Layer()
    marks = np.zeros((N, N), np.float32)
    for ang, r0, r1 in ((-70, 356, 420), (-45, 346, 446), (-20, 356, 420)):
        u = np.array([np.cos(np.radians(ang)), np.sin(np.radians(ang))], np.float32)
        m = cover(capsule((cx + u[0] * r0, cy + u[1] * r0), (cx + u[0] * r1, cy + u[1] * r1), 24))
        fg.paint(AMBER, m)
        marks = np.maximum(marks, m)
    white = warm_white(cy - 300, cy + 300)
    fg.paint(white, cover(ring(cx, cy, 292, 44)))
    fg.paint(white, cover(circle(cx, cy, 238)))
    return fg, np.maximum(cover(circle(cx, cy, 314)), marks)     # silhouette: the button as one solid shape


def lens(mode='default'):
    """A lens front: metal barrel, dark glass, a teal reflection and a yellow point with halation (the look's glow).
    mode 'dark': a lighter barrel, so the lens stands out on iOS's black; 'tinted': light rims and reflections."""
    cx = cy = 512
    fg = Layer()
    t = np.clip((X - cx + Y - cy) / 700 + 0.5, 0, 1)[..., None]        # light from the top left
    if mode == 'tinted':
        barrel, rim, inner = lin('#3A3A3A'), lin('#E6E6E6'), lin('#141414')
        g0, g1, teal, amber, spec = lin('#2E2E2E'), lin('#080808'), lin('#FFFFFF'), lin('#BDBDBD'), lin('#FFFFFF')
        halation, dot_core = lin('#8A8A8A'), lin('#E0E0E0')
    else:
        barrel = (lin('#3A4650') * (1 - t) + lin('#12171C') * t) * (1.6 if mode == 'dark' else 1.0)
        rim, inner = lin('#7D8A94'), lin('#0A0E12')
        g0, g1, teal, amber, spec = lin('#1E4560'), lin('#04080B'), lin('#62C7D2'), AMBER, lin('#FFFFFF')
        halation, dot_core = lin('#FF5E1A'), lin('#FFD95E')
    fg.paint(barrel, cover(circle(cx, cy, 344)))
    fg.paint(rim, cover(ring(cx, cy, 341, 5)))                          # the outer edge catches the light
    fg.paint(rim * 0.55, cover(ring(cx, cy, 318, 6)))                   # front ring
    fg.paint(inner, cover(circle(cx, cy, 290)))
    r = np.clip(np.hypot(X - cx + 40, Y - cy + 50) / 250, 0, 1)[..., None]
    fg.paint(g0 * (1 - r) + g1 * r, cover(circle(cx, cy, 240)))         # glass
    ang = np.degrees(np.arctan2(Y - cy, X - cx))
    fg.paint(teal, cover(ring(cx, cy, 172, 24)) * np.clip(1 - np.abs(ang + 135) / 30, 0, 1))
    # the yellow point, with halation: film's red-orange halo around a bright light, kept inside the glass
    dx, dy = cx + 100, cy + 100
    dot = cover(circle(dx, dy, 30))
    halo = (1.0 * blur(dot, 10) + 0.8 * blur(dot, 28) + 0.35 * blur(dot, 64)) * cover(circle(cx, cy, 240))
    fg.rgb = fg.rgb + halation * halo[..., None]
    k = np.clip(np.hypot(X - dx, Y - dy) / 30, 0, 1)[..., None]         # brighter yellow at the centre
    fg.paint(dot_core * (1 - k) + amber * k, dot)
    fg.paint(spec, cover(circle(cx - 96, cy - 112, 15)) * 0.9)
    return fg, fg.a


def focus(mode='default'):
    """The viewfinder's focus brackets around an amber point."""
    cx = cy = 512
    fg = Layer()
    white = warm_white(cy - 260, cy + 260)
    s, arm, r = 240, 128, 23
    for sx in (-1, 1):
        for sy in (-1, 1):
            c = (cx + sx * s, cy + sy * s)
            fg.paint(white, cover(capsule(c, (c[0] - sx * arm, c[1]), r)))
            fg.paint(white, cover(capsule(c, (c[0], c[1] - sy * arm), r)))
    fg.paint(AMBER, cover(circle(cx, cy, 74)))
    return fg, fg.a


CONCEPTS = {'shutter': shutter, 'lens': lens, 'focus': focus}


def default_icon(fg, sil):
    """sil: the foreground as one solid shape; its shadow and glow fall only outside it (gaps stay clean)."""
    img = background()
    outside = (1 - sil)[..., None]
    shadow = np.roll(blur(sil, 18), 14, axis=0)
    img = img * (1 - 0.45 * shadow[..., None] * outside)
    img = img + lin('#FF8A3D') * (0.20 * blur(sil, 46))[..., None] * outside   # the look's warm glow
    img = fg.rgb + img * (1 - fg.a[..., None])
    out = srgb(img)
    g = blur(np.random.default_rng(1).standard_normal((N, N)).astype(np.float32), 0.7)
    out = out + 0.014 * (g / g.std())[..., None]                          # film grain
    return Image.fromarray(np.round(np.clip(out, 0, 1) * 255).astype(np.uint8), 'RGB')


def dark_icon(fg):
    """Foreground on transparency: iOS draws its dark background behind it."""
    a = np.maximum(fg.a, 1e-6)[..., None]
    rgb = srgb(fg.rgb / a)
    return Image.fromarray(np.dstack([np.round(rgb * 255), np.round(fg.a * 255)]).astype(np.uint8), 'RGBA')


def tinted_icon(fg):
    """Grayscale foreground on transparency: iOS colours it with the tint."""
    a = np.maximum(fg.a, 1e-6)
    luma = srgb((fg.rgb / a[..., None]) @ np.float32([0.2126, 0.7152, 0.0722]))
    v = np.round(np.clip(luma / max(luma[fg.a > 0.5].max(), 1e-6), 0, 1) * 255)
    return Image.fromarray(np.dstack([v, v, v, np.round(fg.a * 255)]).astype(np.uint8), 'RGBA')


def masked(img, size):
    """The icon as the home screen shows it: scaled, with iOS's rounded corners."""
    k = 4
    m = Image.new('L', (size * k, size * k), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, size * k - 1, size * k - 1], radius=0.2237 * size * k, fill=255)
    out = img.convert('RGBA').resize((size, size), Image.LANCZOS)
    out.putalpha(m.resize((size, size), Image.LANCZOS))
    return out


def preview(path, chosen):
    names = list(CONCEPTS)
    icons = {n: default_icon(*CONCEPTS[n]('default')) for n in names}
    big, small = 300, (120, 80, 58, 40)
    col = big + 80
    W, H = col * len(names) + 40, 760
    sheet = Image.new('RGB', (W, H), (233, 233, 238))
    ImageDraw.Draw(sheet).rectangle([0, 520, W, H], fill=(28, 28, 30))
    try:
        font = ImageFont.truetype('/System/Library/Fonts/Helvetica.ttc', 26)
    except OSError:
        font = ImageFont.load_default()
    d = ImageDraw.Draw(sheet)
    for i, n in enumerate(names):
        x0 = 40 + i * col
        d.text((x0, 18), f"{'ABC'[i]}  {n}" + ('  (installed)' if n == chosen else ''), fill=(40, 40, 45), font=font)
        sheet.paste(masked(icons[n], big), (x0, 60), masked(icons[n], big))
        for band_y in (400, 580):
            x = x0
            for s in small:
                ic = masked(icons[n], s)
                sheet.paste(ic, (x, band_y + (120 - s) // 2), ic)
                x += s + 16
    sheet.save(path)


def appearances(concept):
    """The three home-screen styles: default (opaque), dark and tinted (on transparency, iOS adds the background)."""
    make = CONCEPTS[concept]
    return default_icon(*make('default')), dark_icon(make('dark')[0]), tinted_icon(make('tinted')[0])


def on_system(icon, size, style):
    """A dark or tinted icon over the background iOS gives it (tinted shown with an amber tint)."""
    t = np.linspace(0, 1, size, dtype=np.float32)[:, None, None]
    top, bottom = ((48, 48, 52), (12, 12, 14)) if style == 'dark' else ((40, 34, 24), (10, 9, 6))
    bg = np.array(top, np.float32) * (1 - t) + np.array(bottom, np.float32) * t * np.ones((size, size, 3), np.float32)
    a = np.asarray(icon.resize((size, size), Image.LANCZOS), np.float32) / 255
    rgb = a[..., :3] * 255 if style == 'dark' else a[..., :1] * np.float32([255, 196, 92])
    return Image.fromarray(np.uint8(np.round(rgb * a[..., 3:] + bg * (1 - a[..., 3:])))).convert('RGB')


def compare(path, names):
    big = 230
    rowh = big + 110
    W, H = 40 + 3 * (big + 30) + 330, 30 + rowh * len(names)
    sheet = Image.new('RGB', (W, H), (245, 245, 247))
    try:
        font = ImageFont.truetype('/System/Library/Fonts/Helvetica.ttc', 24)
        small_font = ImageFont.truetype('/System/Library/Fonts/Helvetica.ttc', 18)
    except OSError:
        font = small_font = ImageFont.load_default()
    d = ImageDraw.Draw(sheet)
    for k, n in enumerate(names):
        y0 = 30 + k * rowh
        letter = 'ABC'[list(CONCEPTS).index(n)]
        d.text((40, y0), f'{letter}  {n}', fill=(30, 30, 35), font=font)
        default, dark, tinted = appearances(n)
        for i, (img, label) in enumerate(((default.resize((big, big), Image.LANCZOS), 'default'),
                                          (on_system(dark, big, 'dark'), 'dark'),
                                          (on_system(tinted, big, 'tinted'), 'tinted'))):
            x = 40 + i * (big + 30)
            sheet.paste(masked(img, big), (x, y0 + 40), masked(img, big))
            d.text((x, y0 + 46 + big), label, fill=(110, 110, 118), font=small_font)
        x0 = 40 + 3 * (big + 30)
        for b, (wall, yy) in enumerate((((228, 228, 233), y0 + 40), ((28, 28, 30), y0 + 40 + big // 2 + 8))):
            d.rounded_rectangle([x0, yy, x0 + 300, yy + big // 2 - 8], radius=16, fill=wall)
            x = x0 + 14
            for sz in (80, 58, 40):
                ic = masked(default, sz)
                sheet.paste(ic, (x, yy + (big // 2 - 8 - sz) // 2), ic)
                x += sz + 22
    sheet.save(path)


def install(concept):
    os.makedirs(ICONSET, exist_ok=True)
    default, dark, tinted = appearances(concept)
    default.save(os.path.join(ICONSET, 'AppIcon.png'))
    dark.save(os.path.join(ICONSET, 'AppIcon-Dark.png'))
    tinted.save(os.path.join(ICONSET, 'AppIcon-Tinted.png'))
    entry = lambda f, **kw: {'filename': f, 'idiom': 'universal', 'platform': 'ios', 'size': '1024x1024', **kw}
    contents = {'images': [entry('AppIcon.png'),
                           entry('AppIcon-Dark.png', appearances=[{'appearance': 'luminosity', 'value': 'dark'}]),
                           entry('AppIcon-Tinted.png', appearances=[{'appearance': 'luminosity', 'value': 'tinted'}])],
                'info': {'author': 'xcode', 'version': 1}}
    json.dump(contents, open(os.path.join(ICONSET, 'Contents.json'), 'w'), indent=2)
    catalog = os.path.dirname(ICONSET)
    json.dump({'info': {'author': 'xcode', 'version': 1}}, open(os.path.join(catalog, 'Contents.json'), 'w'), indent=2)
    print('wrote', os.path.normpath(ICONSET), f'({concept})')


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--concept', default='shutter', choices=list(CONCEPTS))
    ap.add_argument('--preview')
    ap.add_argument('--no-install', action='store_true')
    ap.add_argument('--compare', help='concepts to compare in all styles, e.g. lens,focus')
    ap.add_argument('--compare-out')
    a = ap.parse_args()
    if not a.no_install:
        install(a.concept)
    if a.preview:
        preview(a.preview, None if a.no_install else a.concept)
        print('preview', a.preview)
    if a.compare:
        compare(a.compare_out, a.compare.split(','))
        print('compare', a.compare_out)
