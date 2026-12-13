#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Assisted-by: ChatGPT:GPT-6.2
"""Test a compositor-owned ARGB sibling on an isolated X server.

This is a development probe, not an installed Quiver renderer.
The owner is a synthetic window and moves/restacks are explicit;
automatic Emacs frame lifetime tracking is deliberately not claimed.
"""
import argparse
import ctypes as C
import subprocess
import sys
import time
from pathlib import Path

import cairo
from PIL import Image
from Xlib import X, display

W, H = 360, 200
CX, CY = 24, 32


def settle(dpy):
    dpy.sync()
    time.sleep(0.35)


def shot(name, output):
    path = output / (name + ".png")
    subprocess.run(["scrot", "-o", str(path)], check=True)
    with Image.open(path) as image:
        return image.convert("RGB")


def argb_visual(screen):
    return next(v for depth in screen.allowed_depths if depth.depth == 32
                for v in depth.visuals if v.visual_class == X.TrueColor
                and (v.red_mask, v.green_mask, v.blue_mask) ==
                (0xff0000, 0xff00, 0xff))


def empty_input(window):
    # python-xlib's Shape wrapper implements the original 1.0 protocol.
    # Use the library's ShapeInput constant (2) for Shape 1.1.
    x11 = C.CDLL("libX11.so.6")
    xext = C.CDLL("libXext.so.6")
    x11.XOpenDisplay.argtypes = [C.c_char_p]
    x11.XOpenDisplay.restype = C.c_void_p
    x11.XCloseDisplay.argtypes = [C.c_void_p]
    x11.XSync.argtypes = [C.c_void_p, C.c_int]
    x11.XFree.argtypes = [C.c_void_p]
    xext.XShapeCombineRectangles.argtypes = [
        C.c_void_p, C.c_ulong, C.c_int, C.c_int, C.c_int,
        C.c_void_p, C.c_int, C.c_int, C.c_int,
    ]
    xext.XShapeGetRectangles.argtypes = [
        C.c_void_p, C.c_ulong, C.c_int,
        C.POINTER(C.c_int), C.POINTER(C.c_int),
    ]
    xext.XShapeGetRectangles.restype = C.c_void_p
    connection = x11.XOpenDisplay(None)
    if not connection:
        raise RuntimeError("Cannot open Shape connection")
    try:
        xext.XShapeCombineRectangles(
            connection, window.id, 2, 0, 0, None, 0, 0, 0)
        count, ordering = C.c_int(-1), C.c_int()
        rects = xext.XShapeGetRectangles(
            connection, window.id, 2, C.byref(count), C.byref(ordering))
        if rects:
            x11.XFree(rects)
        x11.XSync(connection, 0)
        assert count.value == 0, "Input region not empty"
    finally:
        x11.XCloseDisplay(connection)


def damage_all(window, width, height):
    class Rect(C.Structure):
        _fields_ = [("x", C.c_short), ("y", C.c_short),
                    ("width", C.c_ushort), ("height", C.c_ushort)]

    x11 = C.CDLL("libX11.so.6")
    fixes = C.CDLL("libXfixes.so.3")
    damage = C.CDLL("libXdamage.so.1")
    x11.XOpenDisplay.argtypes = [C.c_char_p]
    x11.XOpenDisplay.restype = C.c_void_p
    x11.XCloseDisplay.argtypes = [C.c_void_p]
    x11.XSync.argtypes = [C.c_void_p, C.c_int]
    fixes.XFixesCreateRegion.argtypes = [
        C.c_void_p, C.POINTER(Rect), C.c_int]
    fixes.XFixesCreateRegion.restype = C.c_ulong
    fixes.XFixesDestroyRegion.argtypes = [C.c_void_p, C.c_ulong]
    damage.XDamageAdd.argtypes = [C.c_void_p, C.c_ulong, C.c_ulong]
    connection = x11.XOpenDisplay(None)
    if not connection:
        raise RuntimeError("Cannot open Damage connection")
    try:
        rect = Rect(0, 0, width, height)
        region = fixes.XFixesCreateRegion(connection, C.byref(rect), 1)
        damage.XDamageAdd(connection, window.id, region)
        fixes.XFixesDestroyRegion(connection, region)
        x11.XSync(connection, 0)
    finally:
        x11.XCloseDisplay(connection)


def main(output):
    output.mkdir(parents=True, exist_ok=True)
    dpy = display.Display()
    screen = dpy.screen()
    root = screen.root
    cm = dpy.get_selection_owner(
        dpy.intern_atom(f"_NET_WM_CM_S{dpy.get_default_screen()}"))
    if not cm:
        raise RuntimeError("No compositor; keep the binary child as fallback")
    visual = argb_visual(screen)
    cmap = root.create_colormap(visual.visual_id, X.AllocNone)
    windows = []
    try:
        parent = root.create_window(
            100, 100, 460, 300, 0, 32, X.InputOutput, visual.visual_id,
            colormap=cmap, background_pixel=0xff20242c, border_pixel=0,
            override_redirect=True, event_mask=X.ButtonPressMask)
        windows.append(parent)
        parent.map()
        settle(dpy)
        gc = parent.create_gc(foreground=0xffeeeeee)
        for row in range(16):
            parent.fill_rectangle(
                gc, 20, 12 + row*16, 280 - (row % 4)*36, 4)
        gc.free()
        settle(dpy)
        # Make a valid baseline even on the known ARGB/Picom damage path.
        damage_all(parent, 460, 300)
        settle(dpy)
        before = shot("before", output)
        assert before.getpixel((105, 105)) == (32, 36, 44)
        assert before.getpixel((125, 114)) == (238, 238, 238)

        surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, W, H)
        cr = cairo.Context(surface)
        cr.set_source_rgba(0, 1, 1, 0.65)
        cr.set_line_width(3.0)
        cr.set_line_cap(cairo.LINE_CAP_ROUND)
        cr.set_line_join(cairo.LINE_JOIN_ROUND)
        cr.move_to(10, 14)
        cr.curve_to(310, 14, 310, 166, 245, 166)
        cr.move_to(255, 160)
        cr.line_to(245, 166)
        cr.line_to(255, 172)
        cr.stroke()
        surface.flush()
        buf = bytes(surface.get_data())
        stride = surface.get_stride()
        if sys.byteorder != "little" or stride != W*4:
            raise RuntimeError("Probe requires packed little-endian ARGB32")
        pixmap = root.create_pixmap(W, H, 32)
        pgc = pixmap.create_gc()
        for y in range(0, H, 32):
            rows = min(32, H-y)
            pixmap.put_image(pgc, 0, y, W, rows, X.ZPixmap, 32, 0,
                             buf[y*stride:(y+rows)*stride])
        pgc.free()

        overlay = root.create_window(
            100+CX, 100+CY, W, H, 0, 32, X.InputOutput, visual.visual_id,
            colormap=cmap, background_pixmap=pixmap,
            border_pixel=0, override_redirect=True)
        windows.append(overlay)
        dpy.sync()
        empty_input(overlay)
        overlay.configure(sibling=parent, stack_mode=X.Above)
        overlay.map()
        settle(dpy)
        after = shot("overlay", output)

        # Cairo stores premultiplied channels. Check every pixel, including
        # the zero-alpha background, against source-over compositing.
        pixels = before.load(), after.load()
        good = edges = interior = 0
        worst = 0
        for y in range(H):
            for x in range(W):
                i = y*stride + 4*x
                b, g, r, a = buf[i:i+4]
                pos = (100+CX+x, 100+CY+y)
                bg = pixels[0][pos]
                actual = pixels[1][pos]
                expected = tuple(round(c + v*(255-a)/255)
                                 for c, v in zip((r, g, b), bg))
                worst = max(worst, *(abs(u-v)
                                     for u, v in zip(actual, expected)))
                if a:
                    good += 1
                    if a < 165:
                        edges += 1
                    else:
                        interior += 1
        assert good > 200 and edges > 30 and interior > 30
        assert worst <= 3, f"ARGB blend error: {worst}"

        # Click a painted stroke pixel, not just transparent space.
        dpy.xtest_fake_input(X.MotionNotify, root=root,
                             x=100+CX+10, y=100+CY+14)
        dpy.xtest_fake_input(X.ButtonPress, detail=1)
        dpy.xtest_fake_input(X.ButtonRelease, detail=1)
        settle(dpy)
        events = [dpy.next_event() for _ in range(dpy.pending_events())]
        assert any(e.type == X.ButtonPress for e in events), (
            "Stroke intercepted physical click")

        cover = root.create_window(
            90, 90, 480, 320, 0, screen.root_depth, X.InputOutput,
            X.CopyFromParent, background_pixel=0x8a2020,
            override_redirect=True)
        windows.append(cover)
        cover.map()
        settle(dpy)
        covered = shot("covered", output)
        assert covered.getpixel((100+CX+10, 100+CY+14)) == (138, 32, 32), (
            "Overlay leaked above another window")

        # A root sibling does not follow its owner by itself. These explicit
        # updates establish the operation a future lifecycle manager needs.
        parent.configure(x=180, y=180)
        overlay.configure(x=180+CX, y=180+CY, sibling=parent,
                          stack_mode=X.Above)
        settle(dpy)
        cover.unmap()
        settle(dpy)
        moved = shot("moved", output)
        old = (100+CX, 100+CY, 100+CX+W, 100+CY+H)
        new = (180+CX, 180+CY, 180+CX+W, 180+CY+H)
        assert moved.crop(new).tobytes() == after.crop(old).tobytes(), (
            "Moved overlay differs")
        overlay.unmap()
        settle(dpy)
        hidden = shot("hidden", output)
        assert hidden.crop(new).tobytes() == before.crop(old).tobytes(), (
            "Hide did not restore parent")
        print(f"ARGB blend passed: {good} stroke pixels ({edges} partial edges), "
              f"max error {worst}; click-through and stacking passed")
    finally:
        for window in reversed(windows):
            window.destroy()
        dpy.sync()
        dpy.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    main(args.output)
