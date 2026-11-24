"""Turn a rendered icon (tile on a dark background) into a clean 1024 px master icon with transparent rounded corners."""
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

HERE = Path(__file__).parent
SRC = HERE / "renders" / (sys.argv[1] if len(sys.argv) > 1 else "10-aurora-field-v1.png")
OUT = HERE / "icon"
SIZE = 1024
RADIUS = 0.225   # corner radius as a fraction of the size (Windows 11 / macOS-like squircle feel)
INSET = 0.035    # trim the render's own tile outline and background

img = Image.open(SRC).convert("RGB")
a = np.asarray(img).astype(np.float32)
lum = 0.2126 * a[..., 0] + 0.7152 * a[..., 1] + 0.0722 * a[..., 2]
ys, xs = np.where(lum > 38)
x0, x1, y0, y1 = xs.min(), xs.max(), ys.min(), ys.max()
w, h = x1 - x0, y1 - y0
side = min(w, h)
cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
half = side / 2 * (1 - INSET)
box = (int(cx - half), int(cy - half), int(cx + half), int(cy + half))
tile = img.crop(box).resize((SIZE, SIZE), Image.LANCZOS)

# anti-aliased rounded mask (draw 4x, downsample)
big = SIZE * 4
mask = Image.new("L", (big, big), 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, big - 1, big - 1), radius=int(big * RADIUS), fill=255)
mask = mask.resize((SIZE, SIZE), Image.LANCZOS)

icon = tile.convert("RGBA")
icon.putalpha(mask)

# faint inner edge highlight, like Windows 11 glass tiles
edge = Image.new("RGBA", (big, big), (0, 0, 0, 0))
ImageDraw.Draw(edge).rounded_rectangle((6, 6, big - 7, big - 7), radius=int(big * RADIUS) - 6,
                                       outline=(255, 255, 255, 46), width=10)
icon = Image.alpha_composite(icon, edge.resize((SIZE, SIZE), Image.LANCZOS))

OUT.mkdir(exist_ok=True)
icon.save(OUT / "icon-1024.png")
print(f"source tile box {box} -> {OUT / 'icon-1024.png'}")

# size check sheet on dark and light backgrounds
sizes = [256, 128, 64, 48, 32, 24, 16]
pad = 24
width = sum(sizes) + pad * (len(sizes) + 1)
sheet = Image.new("RGB", (width, (256 + pad * 2) * 2), (21, 16, 31))
ImageDraw.Draw(sheet).rectangle((0, 256 + pad * 2, width, sheet.height), fill=(232, 232, 238))
for row, top in enumerate((pad, 256 + pad * 3)):
    x = pad
    for s in sizes:
        small = icon.resize((s, s), Image.LANCZOS)
        sheet.paste(small, (x, top + (256 - s) // 2), small)
        x += s + pad
sheet.save(OUT / "size-check.png")
print(OUT / "size-check.png")
