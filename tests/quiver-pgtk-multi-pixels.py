"""Verify two independent native GTK draw-after bindings at real output scales."""
# SPDX-License-Identifier: GPL-3.0-or-later
import json
from pathlib import Path
import subprocess
import sys

from PIL import Image, ImageChops, ImageFilter

out = Path(sys.argv[1])
geometries = json.loads((out / "multi-geometry.json").read_text())
assert len(geometries) == 2
scale = geometries[0]["output_scale"]
assert all(g["output_scale"] == scale for g in geometries)
assert scale in (1, 1.5, 2)


def bounds(g):
    x, y, w, h = g["clip"]
    x += g["root_x"]
    y += g["root_y"]
    return tuple(round(v * scale) for v in (x, y, x+w, y+h))


a, b = map(bounds, geometries)
assert a[2] <= b[0], f"Split clips overlap: {a}, {b}"


def image(name):
    with Image.open(out / f"multi-{name}.png") as im:
        return im.convert("RGB")


def delta(first, second, rect):
    return sum(p != q for p, q in zip(first.crop(rect).getdata(),
                                      second.crop(rect).getdata()))


before, both = image("before"), image("overlay")
selected, narrow, restored = (image(x) for x in ("selected", "narrow", "restored"))
scrolled, returned = (image(x) for x in ("scrolled", "scroll-restored"))
recovered = image("recovered")
after_first, after = (image(x) for x in ("after-first", "after"))
for im in (both, selected, narrow, restored, scrolled, returned, recovered, after_first, after):
    assert im.size == before.size

# Verify each complete curve independently with the same strict Cairo
# reference used by the existing single-window integration. Compose a
# reference capture that contains only that split's real painted pixels.
# This allows the fractional validator to retain its full-output checks.
for i, (g, rect) in enumerate(zip(geometries, (a, b))):
    folder = out / f"multi-split-{i}"
    folder.mkdir(exist_ok=True)
    (folder / "geometry.json").write_text(json.dumps(g))
    only = before.copy()
    only.paste(both.crop(rect), rect[:2])
    cleared = before.copy()
    cleared.paste(after.crop(rect), rect[:2])
    before.save(folder / "before.png")
    only.save(folder / "overlay.png")
    cleared.save(folder / "after.png")
    script = ("quiver-pgtk-fractional-pixels.py" if scale == 1.5
              else "quiver-x11-alpha-pixels.py")
    subprocess.run([sys.executable, str(Path(__file__).with_name(script)), str(folder)],
                   check=True)


def unchanged(first, second, rect, message):
    count = delta(first, second, rect)
    assert count <= 80, f"{message}: {count} changed pixels"


unchanged(both, selected, a, "First stroke changed on split selection")
unchanged(both, selected, b, "Second stroke changed on split selection")
assert delta(selected, narrow, a) > 30, "First stroke did not change"
unchanged(both, narrow, b, "Sibling changed on style update")
unchanged(both, restored, a, "First stroke did not restore")
unchanged(both, restored, b, "Sibling changed on style restore")
unchanged(both, scrolled, a, "Sibling changed when second split scrolled")
unchanged(both, returned, a, "First stroke changed on scroll restoration")
unchanged(both, returned, b, "Second stroke did not restore after scroll")
unchanged(both, recovered, a, "First stroke did not recover after native binding loss")
unchanged(both, recovered, b, "Sibling changed during native recovery")
unchanged(before, after_first, a, "First stroke remained after targeted detach")
unchanged(both, after_first, b, "Sibling changed on targeted detach")
unchanged(before, after, a, "First clip retained residual pixels")
unchanged(before, after, b, "Second clip retained residual pixels")

# Ensure neither renderer painted outside the union of its actual window
# clips. Preserve the original pixel tolerance for unrelated redisplay.
difference = ImageChops.difference(before, both)
for rect in (a, b):
    difference.paste((0, 0, 0), rect)
assert sum(p != (0, 0, 0) for p in difference.getdata()) <= 80, "Pixels leaked outside split clips"
print(f"PGTK simultaneous split pixel accuracy, independent redraw, scroll and cleanup passed at {scale}x")
