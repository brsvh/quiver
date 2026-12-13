"""Validate actual Emacs arrows against premultiplied Cairo coverage."""
from pathlib import Path
import json
import math
import sys

import cairo
from PIL import Image

directory = Path(sys.argv[1])
geometry = json.loads((directory / "geometry.json").read_text())
x, y, width, height = map(int, geometry["clip"])
x += geometry["root_x"]
y += geometry["root_y"]
# Native PGTK reports logical geometry, while scrot captures physical
# pixels. X11 fixtures without a scale field retain the original behavior.
scale = geometry.get("scale", 1)
assert scale in (1, 2), f"Unexpected output scale: {scale}"
x, y, width, height = (value * scale for value in (x, y, width, height))
bounds = (x, y, x + width, y + height)
before, overlay, after = (
    Image.open(directory / f"{name}.png").convert("RGB").crop(bounds)
    for name in ("before", "overlay", "after")
)
assert sum(min(p) > 160 for p in before.getdata()) > 100, "No visible parent text"
assert before.size == (width, height)
style = geometry["style"]
assert abs(style[3] - .65) < .001
image = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
image.set_device_scale(scale, scale)
cr = cairo.Context(image)
cr.set_operator(cairo.OPERATOR_SOURCE)
cr.set_source_rgba(*style[:4])
cr.set_line_width(style[4])
cr.set_line_cap(cairo.LINE_CAP_ROUND)
cr.set_line_join(cairo.LINE_JOIN_ROUND)
a = geometry["curve"]
cr.move_to(*a[:2])
cr.curve_to(*a[2:])
dx, dy = a[6]-a[4], a[7]-a[5]
length = math.hypot(dx, dy)
chord = math.hypot(a[6]-a[0], a[7]-a[1])
back = min(max(5., min(12., 4.5*style[4])), .8*length, .55*chord)
if back >= 2:
    dx /= length
    dy /= length
    spread = .45*back
    cr.move_to(a[6]-back*dx-spread*dy, a[7]-back*dy+spread*dx)
    cr.line_to(a[6], a[7])
    cr.line_to(a[6]-back*dx+spread*dy, a[7]-back*dy-spread*dx)
cr.stroke()
image.flush()
data = bytes(image.get_data())
stride = image.get_stride()
orig, got = before.load(), overlay.load()
stroke = partial = background_errors = large_errors = worst = 0
for iy in range(height):
    for ix in range(width):
        i = iy*stride + ix*4
        pixel = int.from_bytes(data[i:i+4], sys.byteorder)
        a = pixel >> 24
        source = ((pixel >> 16) & 255, (pixel >> 8) & 255, pixel & 255)
        bg = orig[ix, iy]
        rgb = got[ix, iy]
        expected = tuple(round(c + b*(255-a)/255) for c, b in zip(source, bg))
        err = max(abs(u-v) for u, v in zip(expected, rgb))
        worst = max(worst, err)
        if a:
            stroke += 1
            partial += a < 150
            large_errors += err > 3
        else:
            background_errors += err != 0
assert stroke > 100 and partial > 30, (stroke, partial)
assert large_errors <= 8, f"Incorrect source-over at {large_errors} stroke pixels"
assert background_errors <= 80, f"Corrupted {background_errors} background pixels"
remaining = sum(a != b for a, b in zip(before.getdata(), after.getdata()))
assert remaining <= 80, f"Clear left {remaining} changed pixels"
print(f"Real Emacs ARGB (scale {scale}): {stroke} pixels ({partial} antialiased edges), "
      f"{large_errors} blend differences, {background_errors} background changes, "
      f"{remaining} after clear, max error {worst}")
