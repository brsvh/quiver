"""Validate the two actual installed X11 renderer instances."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time

from PIL import Image

out = Path(sys.argv[1])
geometries = json.loads((out / "multi-geometry.json").read_text())
assert len(geometries) == 2
assert geometries[0]["parent"] == geometries[1]["parent"]
assert geometries[0]["window"] != geometries[1]["window"]
assert geometries[0]["mode"] == geometries[1]["mode"]
assert geometries[0]["placement"] == geometries[1]["placement"]


def bounds(g):
    x, y, w, h = map(int, g["clip"])
    x += g["root_x"]
    y += g["root_y"]
    return x, y, x+w, y+h


a, b = map(bounds, geometries)
assert a[3] <= b[1], f"Split clip overlap: {a}, {b}"

if len(sys.argv) > 2 and sys.argv[2] == "--stack":
    from Xlib import X, display

    dpy = display.Display()
    try:
        root = dpy.screen().root
        parent = dpy.create_resource_object("window", geometries[0]["parent"])
        ids = {g["window"] for g in geometries}
        for g in geometries:
            window = dpy.create_resource_object("window", g["window"])
            attrs = window.get_attributes()
            assert attrs.map_state == X.IsViewable
            p = root.translate_coords(window, 0, 0)
            size = window.get_geometry()
            assert (p.x, p.y, p.x+size.width, p.y+size.height) == bounds(g)
            expected_parent = root.id if g["placement"] == "sibling" else parent.id
            assert window.query_tree().parent.id == expected_parent
        if geometries[0]["placement"] == "sibling":
            top = parent
            while top.query_tree().parent.id != root.id:
                top = top.query_tree().parent

            def group():
                stack = [w.id for w in root.query_tree().children]
                start = stack.index(top.id) + 1
                return stack[start:start+2]

            deadline = time.monotonic() + 4
            while set(group()) != ids and time.monotonic() < deadline:
                time.sleep(.05)
            order = group()
            assert set(order) == ids, f"Noncontiguous overlay group: {order}"
            for _ in range(15):
                time.sleep(.05)
                assert group() == order, "Compositor siblings repeatedly restacked"
        print("X11 split native bounds, parentage and stable stacking passed")
    finally:
        dpy.close()
    sys.exit(0)


def validate(g, index, mode, drawn, cleared, label):
    folder = out / label
    folder.mkdir(exist_ok=True)
    (folder / "geometry.json").write_text(json.dumps(g))
    for name, src in [("before", "before"), ("overlay", drawn), ("after", cleared)]:
        shutil.copyfile(out / f"{src}.png", folder / f"{name}.png")
    script = "quiver-x11-alpha-pixels.py" if mode == "alpha" else "quiver-x11-pixels.py"
    subprocess.run([sys.executable, str(Path(__file__).with_name(script)), str(folder)],
                   check=True)


def changed(first, second, rect):
    with Image.open(out / f"{first}.png") as x, Image.open(out / f"{second}.png") as y:
        return sum(p != q for p, q in zip(x.convert("RGB").crop(rect).getdata(),
                                           y.convert("RGB").crop(rect).getdata()))


for i, g in enumerate(geometries):
    validate(g, i, g["mode"], "overlay", "after-first" if i == 0 else "after",
             f"split-{i}")
def unchanged(first, second, rect, message):
    count = changed(first, second, rect)
    assert count <= 80, f"{message}: {count} changed pixels"


# Check against the original valid cyan strokes, not just successive
# screenshots (which could both contain the same compositor corruption).
unchanged("overlay", "before-change", a, "First stroke changed on split selection")
unchanged("overlay", "before-change", b, "Sibling stroke changed on split selection")
assert changed("before-change", "narrow", a) > 30, "First stroke did not change"
unchanged("overlay", "narrow", b, "Sibling stroke was disturbed")
unchanged("overlay", "restored", a, "First stroke did not restore")
unchanged("overlay", "restored", b, "Sibling changed during restore")
unchanged("overlay", "after-first", b, "Sibling changed on targeted clear")
if geometries[0]["mode"] == "alpha":
    validate(geometries[0], 0, "binary", "fallback", "after-first", "fallback-first")
    unchanged("overlay", "fallback", b, "Sibling changed on worker loss")
print("X11 split pixel accuracy, independent redraw, fallback and cleanup passed")
