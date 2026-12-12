"""Compare real X11 screen captures with the shared cubic geometry."""
from pathlib import Path
import json
import sys

from PIL import Image

directory = Path(sys.argv[1])
geometry = json.loads((directory / "geometry.json").read_text())
before, overlay, after = (
    Image.open(directory / f"{name}.png").convert("RGB")
    for name in ("before", "overlay", "after")
)
x, y, width, height = map(int, geometry["clip"])
x += geometry["root_x"]
y += geometry["root_y"]
bounds = (x, y, x + width, y + height)
assert 0 <= x < x + width <= before.width
assert 0 <= y < y + height <= before.height
assert before.size == overlay.size == after.size
baseline = before.crop(bounds)
drawn = overlay.crop(bounds)
cleared = after.crop(bounds)


def cyan(pixel):
    r, g, b = pixel
    return r < 35 and g > 220 and b > 220


baseline_pixels = list(baseline.getdata())
drawn_pixels = list(drawn.getdata())
cleared_pixels = list(cleared.getdata())
assert sum(min(p) > 160 for p in baseline_pixels) > 100, "No visible parent text"
new_stroke = {
    (i % width, i // width)
    for i, (a, b) in enumerate(zip(baseline_pixels, drawn_pixels))
    if a != b and cyan(b)
}
assert len(new_stroke) >= 30, f"No cyan arrow: {len(new_stroke)} pixels"
unexpected = sum(a != b and not cyan(b) for a, b in zip(baseline_pixels, drawn_pixels))
assert unexpected <= 80, f"Overlay corrupted {unexpected} non-stroke pixels"
curve = geometry["curve"]
for t in (0.15, 0.3, 0.5, 0.7, 0.85):
    u = 1 - t
    weights = (u**3, 3*u*u*t, 3*u*t*t, t**3)
    cx = sum(w * v for w, v in zip(weights, curve[::2]))
    cy = sum(w * v for w, v in zip(weights, curve[1::2]))
    assert any(abs(px-cx) <= 4 and abs(py-cy) <= 4 for px, py in new_stroke), (
        f"No stroke near expected curve position {(cx, cy)}"
    )
remaining = sum(a != b for a, b in zip(baseline_pixels, cleared_pixels))
assert remaining <= 80, f"Clear left {remaining} changed pixels"
print(f"Pixel checks passed: {len(new_stroke)} stroke pixels; "
      f"{unexpected} other changes; {remaining} changes after clear")
