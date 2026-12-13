"""Compare real spanning PGTK draws with the established Cairo references."""
# SPDX-License-Identifier: GPL-3.0-or-later
import json
from pathlib import Path
import subprocess
import sys

from PIL import Image, ImageChops

out = Path(sys.argv[1])


def record(stage):
    return json.loads((out / stage / "geometry.json").read_text())


def bounds(g, key="clip"):
    x, y, w, h = g[key]
    x += g["root_x"]
    y += g["root_y"]
    scale = g["output_scale"]
    return tuple(round(v * scale) for v in (x, y, x + w, y + h))


def image(path):
    with Image.open(out / (path + ".png")) as im:
        return im.convert("RGB")


def changed(first, second, rect=None, exclude=None):
    a, b = image(first), image(second)
    assert a.size == b.size
    delta = ImageChops.difference(a, b)
    if exclude is not None:
        delta.paste((0, 0, 0), exclude)
    if rect is not None:
        delta = delta.crop(rect)
    r, g, blue = delta.split()
    mask = ImageChops.lighter(ImageChops.lighter(r, g), blue)
    count = mask.width * mask.height - mask.histogram()[0]
    if count > 80:
        print(f"{first} -> {second}: {count} changed pixels, bounds {mask.getbbox()}",
              flush=True)
    return count


def hit():
    g = record("expanded")
    a, b = image("expanded/before"), image("expanded/overlay")
    left, top, right, bottom = bounds(g, "remote_clip")
    clip = bounds(g)
    scale = g["output_scale"]
    tx = (g["clip"][0] + g["root_x"] + g["curve"][6]) * scale
    ty = (g["clip"][1] + g["root_y"] + g["curve"][7]) * scale
    radius = round(16 * scale)
    pixels = []
    for y in range(max(top + 2, round(ty) - radius),
                   min(bottom - 2, round(ty) + radius + 1)):
        for x in range(max(left + 2, round(tx) - radius),
                       min(right - 2, round(tx) + radius + 1)):
            old, new = a.getpixel((x, y)), b.getpixel((x, y))
            if (max(abs(u-v) for u, v in zip(old, new)) >= 20
                    and new[1]-new[0] > 30 and new[2]-new[0] > 30):
                pixels.append((x, y))
    assert pixels, ("No painted target pixel", clip, (tx, ty))
    x, y = min(pixels, key=lambda p: (p[0]-tx)**2 + (p[1]-ty)**2)
    assert (x-tx)**2 + (y-ty)**2 <= radius**2, "No painted pixel near target"
    print(x, y)


def verify():
    scale = record("expanded")["output_scale"]
    assert scale in (1, 1.5, 2)
    for stage in ("sibling", "expanded", "local"):
        g = record(stage)
        assert g["output_scale"] == scale
        script = ("quiver-pgtk-fractional-pixels.py" if scale == 1.5
                  else "quiver-x11-alpha-pixels.py")
        # All three stages have real, layout-matched baseline/overlay/clear
        # captures. The fractional verifier retains its full-output envelope.
        subprocess.run([sys.executable, str(Path(__file__).with_name(script)),
                        str(out / stage)], check=True)
        if scale != 1.5:
            assert changed(f"{stage}/before", f"{stage}/overlay",
                           exclude=bounds(g)) <= 80, "Paint outside native clip"
            assert changed(f"{stage}/before", f"{stage}/after") <= 80, (
                "Clear left pixels anywhere on the output")

    expanded, local, sibling = (bounds(record(stage))
                                for stage in ("expanded", "local", "sibling"))
    remote = bounds(record("expanded"), "remote_clip")
    assert expanded != local
    for rect in (local, remote):
        assert (expanded[0] <= rect[0] < rect[2] <= expanded[2]
                and expanded[1] <= rect[1] < rect[3] <= expanded[3])
    assert (expanded[2] <= sibling[0] or sibling[2] <= expanded[0]
            or expanded[3] <= sibling[1] or sibling[3] <= expanded[1]), (
                "Spanning fixture intersects independent drawing")
    # The fractional raster verifier already allows a narrow resampling
    # envelope at the stroke edge. Permit the same two physical pixels
    # at the clip boundary, not a blanket relaxation of the pixel budget.
    margin = 2 if scale == 1.5 else 0
    outside = (local[0]-margin, local[1]-margin,
               local[2]+margin, local[3]+margin)
    assert changed("local/before", "local/overlay", expanded, exclude=outside) <= 80, (
        "Clip shrink left residual or corrupted pixels")
    assert changed("hidden/before", "hidden/overlay") <= 80, "Hide left pixels"
    assert changed("expanded/overlay", "expanded/restored") <= 80, "Restore differs"
    for stage in ("expanded/before", "expanded/overlay", "local/overlay",
                  "hidden/overlay", "expanded/restored", "expanded/after", "local/after"):
        assert changed("sibling/overlay", stage, sibling) <= 80, (
            "Spanning transition disturbed independent binding", stage)
    print(f"PGTK {out.name} at {scale}x: spanning pixels, real input, clip shrink, "
          "hide, restore, sibling isolation and cleanup passed")


if __name__ == "__main__":
    if len(sys.argv) > 2:
        assert sys.argv[2:] == ["--hit", "expanded"]
        hit()
    else:
        verify()
