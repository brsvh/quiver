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


def restore_evidence(index, surface_id):
    """Record independent backing/root pixels only on a failed presentation."""
    g = dict(record("expanded"), window=surface_id)
    restored = f"expanded/restored-{index}"
    if changed("expanded/overlay", restored, bounds(g)) <= 80:
        return
    from Xlib import X, display, error

    folder = out / "expanded" / f"evidence-{index}"
    folder.mkdir(exist_ok=True)
    dpy = display.Display()
    root = dpy.screen().root

    def dump(drawable, name, region=None):
        geom = drawable.get_geometry()
        x, y, w, h = region or (0, 0, geom.width, geom.height)
        raw = drawable.get_image(x, y, w, h, X.ZPixmap, 0xffffffff)
        if raw is None:
            raise RuntimeError("No XGetImage reply")
        # The dedicated Debian Xvfb uses little-endian 32bpp storage for
        # both 24-bit root and 32-bit ARGB visuals. Retain the alpha byte.
        if raw.depth not in (24, 32) or len(raw.data) != w*h*4:
            raise RuntimeError(f"Unexpected X image depth/stride: {raw.depth}")
        (folder / (name + ".bgra")).write_bytes(raw.data)
        Image.frombytes("RGB", (w, h), raw.data, "raw", "BGRX").save(
            folder / (name + ".png"))
        return dict(name=name, depth=raw.depth, size=[w, h])

    reports = []
    try:
        left, top, right, bottom = bounds(g)
        reports.append(dump(root, "root-direct", (left, top, right-left, bottom-top)))
        for label, xid in (("parent", g["parent"]), ("overlay", g["window"])):
            window = dpy.create_resource_object("window", xid)
            try:
                pixmap = window.composite_name_window_pixmap()
                dpy.sync()
                try:
                    reports.append(dump(pixmap, label + "-redirected"))
                finally:
                    pixmap.free()
                    dpy.sync()
            except (error.XError, OSError, RuntimeError) as exc:
                reports.append(dict(name=label, error=str(exc)))
        for child in json.loads((out / "expanded/native-children.json").read_text()):
            if child["map_state"] != X.IsViewable or child["window_class"] != X.InputOutput:
                continue
            x0, y0, x1, y1 = child["bounds"]
            if x1 <= left or x0 >= right or y1 <= top or y0 >= bottom:
                continue
            try:
                window = dpy.create_resource_object("window", child["window"])
                reports.append(dump(window, f"child-{window.id}"))
            except (error.XError, OSError, RuntimeError) as exc:
                reports.append(dict(name=f"child-{child['window']}", error=str(exc)))
    except (error.XError, OSError, RuntimeError) as exc:
        reports.append(dict(error=str(exc)))
    finally:
        dpy.close()
    (folder / "report.json").write_text(json.dumps(reports, indent=2) + "\n")
    print(f"Saved independent live X11 evidence for restore {index}", flush=True)


if len(sys.argv) > 2:
    if sys.argv[2] == "--restore-evidence":
        restore_evidence(int(sys.argv[3]), int(sys.argv[4]))
        sys.exit(0)
    if sys.argv[2] == "--hidden":
        from Xlib import X, display, error

        dpy = display.Display()
        try:
            window = dpy.create_resource_object("window", int(sys.argv[3]))
            try:
                assert window.get_attributes().map_state == X.IsUnmapped, (
                    "Retired native spanning surface is still mapped")
            except error.BadWindow:
                # The compositor helper intentionally destroys on hide;
                # the uncomposited child may retain an unmapped resource.
                pass
        finally:
            dpy.close()
        sys.exit(0)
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
# A single successful remap does not establish compositor correctness.
# Keep every intermediate capture and check the original pixel tolerances
# on three real hide/restore transitions, not a retry-until-green test.
transitions = []
for i in range(1, 4):
    hidden = f"hidden/overlay-{i}"
    restored = f"expanded/restored-{i}"
    transitions.extend((hidden, restored))
    assert changed("hidden/before", hidden, expanded) <= 80, (
        "Hiding the spanning connection left residual pixels", i)
    assert changed("expanded/overlay", restored, expanded) <= 80, (
        "Restored spanning pixels differ from the original", i)
for path in ("expanded/before", "expanded/overlay", "local/overlay",
             "expanded/after", "local/after", *transitions):
    assert changed("sibling/overlay", path, sibling) <= 80, (
        "Spanning update disturbed independent sibling", path)
print(f"X11 {out.name}: spanning pixels, clip shrink/hide/restore, real input, "
      "independent drawing and cleanup passed")
