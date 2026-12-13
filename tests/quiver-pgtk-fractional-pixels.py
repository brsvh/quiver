"""Check native PGTK on a real 150% output.

GTK3 renders an integer-scale buffer; the compositor resamples it.
Compare a separately rasterized physical-scale path, allowing a narrow
sampling envelope at its edges but requiring correct interior blending
and unchanged pixels outside that envelope. The integer-scale verifier
is deliberately not modified.
"""
# SPDX-License-Identifier: GPL-3.0-or-later
import json
import math
from pathlib import Path
import sys

import cairo
from PIL import Image, ImageChops, ImageFilter


def count(mask):
    return mask.histogram()[255]


def changed(a, b):
    r, g, blue = ImageChops.difference(a, b).split()
    return ImageChops.lighter(ImageChops.lighter(r, g), blue).point(
        lambda p: 255 if p else 0
    )


def reference(geometry, size):
    width, height = size
    scale = geometry["output_scale"]
    image = cairo.ImageSurface(cairo.FORMAT_A8, width, height)
    image.set_device_scale(scale, scale)
    cr = cairo.Context(image)
    x, y, w, h = geometry["clip"]
    x += geometry["root_x"]
    y += geometry["root_y"]
    cr.rectangle(x, y, w, h)
    cr.clip()
    cr.translate(x, y)
    style = geometry["style"]
    cr.set_source_rgba(*style[:4])
    cr.set_line_width(style[4])
    cr.set_line_cap(cairo.LINE_CAP_ROUND)
    cr.set_line_join(cairo.LINE_JOIN_ROUND)
    a = geometry["curve"]
    cr.move_to(*a[:2])
    cr.curve_to(*a[2:])
    dx, dy = a[6] - a[4], a[7] - a[5]
    length = math.hypot(dx, dy)
    chord = math.hypot(a[6] - a[0], a[7] - a[1])
    back = min(max(5., min(12., 4.5 * style[4])), .8 * length, .55 * chord)
    if back >= 2:
        dx, dy = dx / length, dy / length
        spread = .45 * back
        cr.move_to(a[6] - back*dx - spread*dy, a[7] - back*dy + spread*dx)
        cr.line_to(a[6], a[7])
        cr.line_to(a[6] - back*dx + spread*dy, a[7] - back*dy - spread*dx)
    cr.stroke()
    image.flush()
    return Image.frombytes("L", size, bytes(image.get_data()), "raw", "L",
                           image.get_stride(), 1)


def main(directory):
    geometry = json.loads((directory / "geometry.json").read_text())
    assert geometry["output_scale"] == 1.5, geometry
    assert geometry["scale"] == 2, "Expected GTK3 integer backing scale 2"
    before, overlay, after = (
        Image.open(directory / f"{name}.png").convert("RGB")
        for name in ("before", "overlay", "after")
    )
    assert before.size == overlay.size == after.size == (2160, 1500)
    assert sum(min(p) > 160 for p in before.getdata()) > 100, "No parent text"
    alpha = reference(geometry, before.size)
    support = alpha.point(lambda p: 255 if p else 0)
    # A two-physical-pixel envelope allows the different sampling kernel
    # and rounding at fractional output edges, not displaced arrows.
    envelope = support.filter(ImageFilter.MaxFilter(5))
    actual = changed(before, overlay)
    outside = count(ImageChops.subtract(actual, envelope))
    assert outside <= 80, f"{outside} changed pixels outside expected arrow"
    total = count(actual)
    expected = count(support)
    assert .60 * expected <= total <= 1.60 * expected + 80, (
        f"Unexpected fractional stroke coverage {total} vs {expected}"
    )
    core = alpha.filter(ImageFilter.MinFilter(3)).point(
        lambda p: 255 if p >= 140 else 0
    )
    ncore = count(core)
    assert ncore > 30, f"Insufficient interior reference pixels: {ncore}"
    missing = count(ImageChops.subtract(core, actual))
    assert missing <= .05 * ncore, f"Missing {missing} core stroke pixels"
    rgba = geometry["style"][:4]
    assert abs(rgba[3] - .65) < .001
    old, new, mask = before.load(), overlay.load(), core.load()
    wrong = 0
    x0, y0, x1, y1 = core.getbbox()
    for y in range(y0, y1):
        for x in range(x0, x1):
            if not mask[x, y]:
                continue
            want = tuple(round(c*255*rgba[3] + b*(1-rgba[3]))
                         for c, b in zip(rgba[:3], old[x, y]))
            wrong += max(abs(a-b) for a, b in zip(want, new[x, y])) > 15
    assert wrong <= .10 * ncore, f"Incorrect interior alpha blend: {wrong}/{ncore}"
    remaining = count(changed(before, after))
    assert remaining <= 80, f"Clear left {remaining} changed pixels"
    print(f"Fractional PGTK: output=1.5, GTK=2; {total} stroke pixels, "
          f"{ncore} core pixels, {missing} missing, {wrong} blend differences, "
          f"{outside} outside expected footprint, {remaining} after clear")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
