"""Check actual macOS window pixels against clip-local logical curves."""
# SPDX-License-Identifier: GPL-3.0-or-later
import json
import math
from pathlib import Path
import subprocess
import sys

from PIL import Image, ImageChops


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def stroke_mask(image):
    """Cyan stroke on the fixture's neutral background/foreground."""
    r, g, b = image.convert("RGB").split()
    gt = ImageChops.subtract(g, r).point(lambda n: 255 if n >= 40 else 0)
    bt = ImageChops.subtract(b, r).point(lambda n: 255 if n >= 40 else 0)
    return ImageChops.multiply(gt, bt)


def count(mask):
    return mask.histogram()[255]


def bezier(curve, t):
    u = 1 - t
    return tuple(u**3 * curve[i] + 3*u*u*t * curve[i+2]
                 + 3*u*t*t * curve[i+4] + t**3 * curve[i+6]
                 for i in (0, 1))


def box(clip, sx, sy, ox=0, oy=0):
    x, y, w, h = clip
    return (math.floor((x+ox)*sx), math.floor((y+oy)*sy),
            math.ceil((x+ox+w)*sx), math.ceil((y+oy+h)*sy))


def check_pixels(image, record, bounds):
    outer = record["outer"]
    native = record["native"]
    width, height = bounds["Width"], bounds["Height"]
    require(abs(outer[2]-outer[0]-width) <= 3
            and abs(outer[3]-outer[1]-height) <= 3,
            f"WindowServer bounds {bounds} differ from frame {outer}")
    sx, sy = image.width/width, image.height/height
    require(abs(sx-sy) <= .03, f"Unexpected screenshot scale: {sx}, {sy}")
    ox, oy = native[0]-outer[0], native[1]-outer[1]
    area = box([0, 0, native[2]-native[0], native[3]-native[1]], sx, sy, ox, oy)
    require(area[0] >= 0 and area[1] >= 0
            and area[2] <= image.width+1 and area[3] <= image.height+1,
            f"Native view outside captured window: {area}, {image.size}")
    mask = stroke_mask(image)
    outside = mask.crop(area)
    # Every expected stroke must be present, in the right clip, and follow
    # the actual route, rather than merely having a colored pixel somewhere.
    for drawing in record["drawings"]:
        scale = drawing["scale"]
        require(abs(sx-scale) <= .05 and abs(sy-scale) <= .05,
                f"Screenshot scale {sx, sy} differs from native backing scale {scale}")
        clip = drawing["clip"]
        x, y, w, h = clip
        rect = box(clip, sx, sy, ox, oy)
        require(count(mask.crop(rect)) >= max(30, int(20*sx*sx)),
                f"Missing painted stroke in {clip}")
        for curve in drawing["curves"]:
            hit = 0
            # Sample away from endpoints where clipping and arrowheads may
            # affect rasterization. Tolerance is in logical points.
            for n in range(1, 20):
                px, py = bezier(curve, n/20)
                cx, cy = (ox+x+px)*sx, (oy+y+py)*sy
                r = math.ceil(4*max(sx, sy))
                region = (math.floor(cx)-r, math.floor(cy)-r,
                          math.ceil(cx)+r+1, math.ceil(cy)+r+1)
                if count(mask.crop(region)):
                    hit += 1
            require(hit >= 17, f"Only {hit}/19 painted curve samples: {curve}")
        # Account for fractional-pixel rounding only, not an arbitrary
        # buffer around the intended native clip.
        left, top, right, bottom = rect
        outside.paste(0, (max(0, left-area[0]-1), max(0, top-area[1]-1),
                          min(outside.width, right-area[0]+1),
                          min(outside.height, bottom-area[1]+1)))
    require(count(outside) <= 4,
            f"Unexpected cyan pixels outside drawing clips: {count(outside)}")
    return mask, area, sx, sy


def capture(out, helper, label, record):
    out = Path(out)
    prefix = out / label
    prefix.with_suffix(".json").write_text(json.dumps(record, indent=2))
    window = json.loads(subprocess.check_output(
        [helper, str(record["pid"]), record["title"]], timeout=15))
    prefix.with_suffix(".window.json").write_text(json.dumps(window, indent=2))
    png = prefix.with_suffix(".png")
    subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l",
                    str(window["id"]), str(png)], check=True, timeout=15)
    with Image.open(png) as image:
        # Save the detected stroke pixels before asserting, including
        # when the visual test fails.
        stroke_mask(image).save(prefix.with_suffix(".mask.png"))
        _, _, sx, sy = check_pixels(image, record, window["bounds"])
    print(f"{label}: captured {sx:.2f}x/{sy:.2f}x, "
          f"{len(record['drawings'])} drawings verified", flush=True)


def compare(out):
    out = Path(out)

    def read(label):
        with Image.open(out / (label + ".mask.png")) as im:
            return im.copy()

    def same(a, b, region=None):
        first, second = read(a), read(b)
        require(first.size == second.size, f"{a}/{b}: window resized")
        if region:
            first, second = first.crop(region), second.crop(region)
        delta = count(ImageChops.difference(first, second))
        require(delta <= max(4, int(count(first)*.01)),
                f"{a}/{b}: {delta} differing stroke pixels")

    # Clearing one drawing must leave the exact surviving split's mask.
    both = json.loads((out / "split-both.json").read_text())
    window = json.loads((out / "split-both.window.json").read_text())["bounds"]
    im = read("split-both")
    outer, native = both["outer"], both["native"]
    right = box(both["drawings"][1]["clip"], im.width/window["Width"],
                im.height/window["Height"], native[0]-outer[0], native[1]-outer[1])
    same("split-both", "split-left-cleared", right)
    for side in ("right", "below"):
        same(f"span-{side}-expanded", f"span-{side}-restored")
        # Every stage is independently checked against its native clip.
        for stage in ("before", "local", "hidden", "cleared"):
            require((out / f"span-{side}-{stage}.mask.png").is_file(),
                    f"Missing {side} {stage} capture")
    for label in ("split-before", "split-cleared", "same-document-a",
                  "same-document-b", "different-documents-a",
                  "different-documents-b", "surviving-frame-a"):
        require((out / (label + ".mask.png")).is_file(), f"Missing {label} capture")
    print("NS split isolation, spanning restoration, clipping and frame evidence passed")


if __name__ == "__main__":
    if sys.argv[1] == "--compare":
        compare(sys.argv[2])
    else:
        _, out, helper, label, data = sys.argv
        capture(out, helper, label, json.loads(data))
