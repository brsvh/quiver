"""Move/restack the actual Emacs owner while no Lisp paint calls are made."""
import json
from pathlib import Path
import sys
import time

from Xlib import X, display
from PIL import Image
import subprocess

parent_id, surface_id = map(int, sys.argv[1:3])
output = Path(sys.argv[3])
geometry = json.loads((output / "geometry.json").read_text())
clip_x, clip_y, width, height = map(int, geometry["clip"])
dpy = display.Display()
root = dpy.screen().root
parent = dpy.create_resource_object("window", parent_id)
surface = dpy.create_resource_object("window", surface_id)
top = parent
while top.query_tree().parent.id != root.id:
    top = top.query_tree().parent
assert top.id != parent_id, "Need a reparented Emacs window"


def origin(window):
    p = root.translate_coords(window, 0, 0)
    return p.x, p.y


def wait_for(predicate, message):
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.05)
    raise AssertionError(message)


def adjacent():
    stack = [w.id for w in root.query_tree().children]
    return stack[stack.index(top.id)+1:stack.index(top.id)+2] == [surface_id]


def follows():
    x, y = origin(parent)
    return origin(surface) == (x+clip_x, y+clip_y)


def shot(name):
    path = output / (name + ".png")
    subprocess.run(["scrot", "-o", str(path)], check=True)
    with Image.open(path) as im:
        return im.convert("RGB")


original = origin(top)
cover = None
try:
    assert follows() and adjacent()
    top.configure(x=original[0]+80, y=original[1]+60)
    dpy.sync()
    wait_for(lambda: origin(top) != original and follows(), "Helper did not follow real Emacs frame")
    time.sleep(.35)
    x, y = origin(surface)
    # Verify the moved overlay still contains the same ARGB drawing,
    # allowing a small amount of editor redisplay/cursor variation.
    old = Image.open(output / "overlay.png").convert("RGB")
    moved = shot("moved")
    bx, by = geometry["root_x"]+clip_x, geometry["root_y"]+clip_y
    assert sum(a != b for a,b in zip(
        old.crop((bx,by,bx+width,by+height)).getdata(),
        moved.crop((x,y,x+width,y+height)).getdata())) <= 80
    cover = root.create_window(x, y, width, height, 0, dpy.screen().root_depth,
                               X.InputOutput, X.CopyFromParent,
                               background_pixel=0x8a2020, override_redirect=True)
    cover.map()
    dpy.sync()
    time.sleep(.35)
    expected_cover = (138, 32, 32)
    cover_bounds = (x, y, x+width, y+height)

    def assert_covered(name):
        image = shot(name).crop(cover_bounds)
        assert image.getextrema() == tuple((c, c) for c in expected_cover), (
            f"{name}: covering window was corrupted or arrows leaked over it: "
            f"{image.getextrema()}")

    assert_covered("covered")
    top.configure(stack_mode=X.Above)
    dpy.sync()
    wait_for(adjacent, "Helper did not restack after real Emacs raise")
    top.configure(sibling=cover, stack_mode=X.Below)
    dpy.sync()
    def below_cover():
        stack = [w.id for w in root.query_tree().children]
        return adjacent() and stack.index(surface_id) < stack.index(cover.id)

    wait_for(below_cover, "Helper did not restack below cover")
    time.sleep(.35)
    assert_covered("restacked")
    # Force an actual root-sibling order change without depending on the
    # WM honoring requests to raise its own decoration above an OR window.
    cover.configure(sibling=top, stack_mode=X.Above)
    dpy.sync()
    wait_for(below_cover, "Helper did not restore adjacency below cover")
    time.sleep(.35)
    assert_covered("restacked-cover")
finally:
    # Restore the test desktop even after an assertion, but do not replace
    # the original failure with a second exception from a retired surface.
    failed = sys.exc_info()[0] is not None
    try:
        if cover is not None:
            cover.destroy()
        top.configure(x=original[0], y=original[1], stack_mode=X.Above)
        dpy.sync()
        if not failed:
            wait_for(follows, "Helper did not follow restored frame")
    finally:
        dpy.close()
print("Actual Emacs frame: autonomous move/restack and occlusion passed")
