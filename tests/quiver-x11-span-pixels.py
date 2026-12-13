"""Verify native spanning clips, actual painted-pixel input and cleanup."""
import json
from pathlib import Path
import subprocess
import sys

from PIL import Image

out = Path(sys.argv[1])


def record(stage):
    return json.loads((out / stage / "geometry.json").read_text())


def bounds(g, key="clip"):
    x, y, w, h = map(int, g[key])
    x += g["root_x"]
    y += g["root_y"]
    return x, y, x + w, y + h


def image(path):
    return Image.open(out / (path + ".png")).convert("RGB")


def changed(first, second, rect, exclude=None):
    a, b = (image(p).crop(rect) for p in (first, second))
    count = 0
    extent = None
    for i, (p, q) in enumerate(zip(a.getdata(), b.getdata())):
        if p == q:
            continue
        x, y = rect[0] + i % a.width, rect[1] + i // a.width
        if exclude and exclude[0] <= x < exclude[2] and exclude[1] <= y < exclude[3]:
            continue
        count += 1
        if extent is None:
            extent = (x, y, x + 1, y + 1)
        else:
            extent = (min(extent[0], x), min(extent[1], y),
                      max(extent[2], x + 1), max(extent[3], y + 1))
    if count > 80:
        print(f"{first} -> {second}: {count} changed pixels, bounds {extent}", flush=True)
    return count


def native_bounds(g):
    from Xlib import X, display

    dpy = display.Display()
    try:
        root = dpy.screen().root
        window = dpy.create_resource_object("window", g["window"])
        assert window.get_attributes().map_state == X.IsViewable
        pos = root.translate_coords(window, 0, 0)
        size = window.get_geometry()
        actual = (pos.x, pos.y, pos.x + size.width, pos.y + size.height)
        assert actual == bounds(g), (actual, bounds(g))
        expected_parent = root.id if g["placement"] == "sibling" else g["parent"]
        assert window.query_tree().parent.id == expected_parent
        # Native child geometry helps diagnose exposed GTK scrollbars,
        # separately from the overlay and screenshot comparisons.
        children = []
        parent = dpy.create_resource_object("window", g["parent"])

        def visit(node, depth=0):
            if depth > 8 or len(children) >= 256:
                return
            for child in node.query_tree().children:
                attrs = child.get_attributes()
                pos = root.translate_coords(child, 0, 0)
                size = child.get_geometry()
                children.append(dict(window=child.id, depth=depth,
                                     map_state=attrs.map_state,
                                     window_class=attrs.win_class,
                                     bounds=[pos.x, pos.y, pos.x + size.width,
                                             pos.y + size.height]))
                visit(child, depth + 1)
                if len(children) >= 256:
                    break

        visit(parent)
        (out / sys.argv[3] / "native-children.json").write_text(
            json.dumps(children, indent=2) + "\n")
    finally:
        dpy.close()


if len(sys.argv) > 2:
    g = record(sys.argv[3])
    if sys.argv[2] == "--bounds":
        native_bounds(g)
    elif sys.argv[2] == "--hit":
        # Find a real changed cyan stroke pixel in the destination text
        # area, near the arrowhead, rather than clicking transparent space.
        a, b = image("expanded/before"), image("expanded/overlay")
        left, top, right, bottom = bounds(g, "remote_clip")
        clip = bounds(g)
        tx, ty = clip[0] + g["curve"][6], clip[1] + g["curve"][7]
        pixels = []
        for y in range(top + 2, bottom - 2):
            for x in range(left + 2, right - 2):
                old, new = a.getpixel((x, y)), b.getpixel((x, y))
                if (max(abs(u-v) for u, v in zip(old, new)) >= 20
                        and new[1] - new[0] > 30 and new[2] - new[0] > 30):
                    pixels.append((x, y))
        assert pixels, "No actual spanning stroke in destination text area"
        x, y = min(pixels, key=lambda p: (p[0]-tx)**2 + (p[1]-ty)**2)
        assert (x-tx)**2 + (y-ty)**2 <= 16**2, "No painted pixel near target"
        print(x, y)
    else:
        raise ValueError(sys.argv[2])
    sys.exit(0)


for stage in ("sibling", "expanded", "local"):
    mode = record(stage)["mode"]
    script = "quiver-x11-alpha-pixels.py" if mode == "alpha" else "quiver-x11-pixels.py"
    subprocess.run([sys.executable, str(Path(__file__).with_name(script)), str(out / stage)],
                   check=True)

expanded = bounds(record("expanded"))
local = bounds(record("local"))
sibling = bounds(record("sibling"))
assert (expanded != local and expanded[0] <= local[0] < local[2] <= expanded[2]
        and expanded[1] <= local[1] < local[3] <= expanded[3]), (expanded, local)
assert (expanded[2] <= sibling[0] or sibling[2] <= expanded[0]
        or expanded[3] <= sibling[1] or sibling[3] <= expanded[1]), (
            "Spanning fixture is not disjoint from independent drawing", expanded, sibling)
assert changed("local/before", "local/overlay", expanded, exclude=local) <= 80, (
    "Shrinking the native clip left residual or corrupted pixels outside it")
assert changed("hidden/before", "hidden/overlay", expanded) <= 80, (
    "Hiding the spanning connection left residual pixels")
assert changed("expanded/overlay", "expanded/restored", expanded) <= 80, (
    "Restored spanning pixels differ from the original")
for path in ("expanded/before", "expanded/overlay", "local/overlay", "hidden/overlay",
             "expanded/restored", "expanded/after", "local/after"):
    assert changed("sibling/overlay", path, sibling) <= 80, (
        "Spanning update disturbed independent sibling", path)
print(f"X11 {out.name}: spanning pixels, clip shrink/hide/restore, real input, "
      "independent drawing and cleanup passed")
