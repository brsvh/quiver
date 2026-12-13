#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Assisted-by: ChatGPT:GPT-6.2
"""Development-only lifecycle test for an independently owned ARGB sibling."""
import argparse
import contextlib
import json
import select
import subprocess
import sys
import time
from pathlib import Path
import runpy

import cairo
from Xlib import X, Xatom, Xutil, display, error

probe = runpy.run_path(str(Path(__file__).with_name('alpha-probe.py')))
argb_visual = probe['argb_visual']
empty_input = probe['empty_input']
damage_all = probe['damage_all']
shot = probe['shot']
settle = probe['settle']


def snapshot(dpy, parent):
    """Return (root ancestor, inner origin, chain sizes) for a viewable window."""
    root = dpy.screen().root
    chain = []
    window = parent
    for _ in range(32):
        if window.id == root.id or window.get_attributes().map_state != X.IsViewable:
            return None
        geom = window.get_geometry()
        chain.append((window.id, geom.width, geom.height))
        tree = window.query_tree()
        if tree.parent.id == root.id:
            origin = root.translate_coords(parent, 0, 0)
            return window, (origin.x, origin.y), tuple(chain)
        window = tree.parent
    return None


def compositor(dpy):
    atom = dpy.intern_atom(f'_NET_WM_CM_S{dpy.get_default_screen()}')
    owner = dpy.get_selection_owner(atom)
    return getattr(owner, 'id', owner)


def render(dpy, root, w, h):
    """Use a fixed transparent fixture; lifecycle, not routing, is under test."""
    image = cairo.ImageSurface(cairo.FORMAT_ARGB32, w, h)
    cr = cairo.Context(image)
    cr.set_source_rgba(0, 1, 1, .65)
    cr.set_line_width(3)
    cr.set_line_cap(cairo.LINE_CAP_ROUND)
    cr.move_to(12, 16)
    cr.curve_to(w-22, 16, w-22, h-18, w-55, h-18)
    cr.stroke()
    image.flush()
    data = bytes(image.get_data())
    stride = image.get_stride()
    assert sys.byteorder == 'little' and stride == w*4
    pixmap = root.create_pixmap(w, h, 32)
    gc = pixmap.create_gc()
    # Stay below the core X11 request-size limit.
    rows_per_request = max(1, min(32, 60000 // stride))
    for y in range(0, h, rows_per_request):
        rows = min(rows_per_request, h-y)
        pixmap.put_image(gc, 0, y, w, rows, X.ZPixmap, 32, 0,
                         data[y*stride:(y+rows)*stride])
    gc.free()
    return pixmap


def worker(parent_id, clip):
    """Own one surface in a separate process. EOF or invalidation retires it."""
    with contextlib.redirect_stdout(sys.stderr):
        dpy = display.Display()
    root = dpy.screen().root
    parent = dpy.create_resource_object('window', parent_id)
    try:
        initial = snapshot(dpy, parent)
        cm = compositor(dpy)
        if initial is None or not cm:
            raise RuntimeError('Need a viewable parent and compositor')
        top, origin, chain = initial
        x, y, w, h = clip
        if not (0 <= x and 0 <= y and 1 <= w <= 2048 and 1 <= h <= 2048
                and x+w <= chain[0][1] and y+h <= chain[0][2]):
            raise RuntimeError('Clip outside parent')
        visual = argb_visual(dpy.screen())
        cmap = root.create_colormap(visual.visual_id, X.AllocNone)
        pixmap = render(dpy, root, w, h)
        overlay = root.create_window(
            origin[0]+x, origin[1]+y, w, h, 0, 32, X.InputOutput,
            visual.visual_id, colormap=cmap, background_pixmap=pixmap,
            border_pixel=0, override_redirect=True)
        dpy.sync()
        empty_input(overlay)
        overlay.configure(sibling=top, stack_mode=X.Above)
        overlay.map()
        dpy.sync()
        print(json.dumps({'window': overlay.id, 'ancestor': top.id}), flush=True)
        # This bounded polling prototype is intentionally independent of
        # the editor event loop. Retire stale geometry when resize is detected.
        # A production implementation should use native event tracking.
        while not select.select([sys.stdin], [], [], .025)[0]:
            try:
                state = snapshot(dpy, parent)
                if state is None or state[2] != chain or compositor(dpy) != cm:
                    break
                new_top, new_origin, _ = state
                siblings = [child.id for child in root.query_tree().children]
                index = siblings.index(new_top.id)
                above = siblings[index+1:index+2]
                if new_origin != origin or above != [overlay.id]:
                    overlay.configure(x=new_origin[0]+x, y=new_origin[1]+y,
                                      sibling=new_top, stack_mode=X.Above)
                    dpy.sync()
                    origin = new_origin
            except (error.BadWindow, ValueError):
                break
    finally:
        # Disconnect owns destruction even if the owner was killed or
        # the coordinator stopped reading. No resources owned by the editor.
        dpy.close()


def wait_until(predicate, label, seconds=4):
    deadline = time.monotonic()+seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.05)
    raise AssertionError(label)


def window_exists(dpy, xid):
    try:
        dpy.create_resource_object('window', xid).get_attributes()
        return True
    except error.BadWindow:
        return False


def selftest(output):
    output.mkdir(parents=True, exist_ok=True)
    dpy = display.Display()
    screen = dpy.screen()
    root = screen.root
    visual = argb_visual(screen)
    cmap = root.create_colormap(visual.visual_id, X.AllocNone)
    outer = root.create_window(100, 100, 460, 300, 0, 32, X.InputOutput,
                               visual.visual_id, colormap=cmap,
                               background_pixel=0xff20242c, border_pixel=0)
    outer.set_wm_name('Quiver lifecycle owner')
    outer.set_wm_class('quiver-probe', 'QuiverProbe')
    outer.change_property(dpy.intern_atom('_NET_WM_WINDOW_TYPE'), Xatom.ATOM, 32,
                          [dpy.intern_atom('_NET_WM_WINDOW_TYPE_NORMAL')])
    outer.set_wm_normal_hints(flags=Xutil.PMinSize | Xutil.PMaxSize,
                              min_width=460, min_height=300,
                              max_width=460, max_height=300)
    inner = outer.create_window(20, 24, 400, 240, 0, 32, X.InputOutput,
                                visual.visual_id, colormap=cmap,
                                background_pixel=0xff20242c, border_pixel=0,
                                event_mask=X.ButtonPressMask)
    inner.map()
    outer.map()
    processes = []
    cover = None
    try:
        wait_until(lambda: snapshot(dpy, inner) is not None, 'Owner not viewable')
        settle(dpy)
        gc = inner.create_gc(foreground=0xffeeeeee)
        for i in range(12):
            inner.fill_rectangle(gc, 8, 8+i*16, 230, 4)
        gc.free()
        settle(dpy)
        damage_all(inner, 400, 240)
        settle(dpy)
        top, origin, chain = snapshot(dpy, inner)
        print('INITIAL', top.id, origin, chain, flush=True)
        assert top.id != inner.id and top.id != outer.id, 'Expected WM reparented owner'
        clip = [24, 32, 300, 160]

        def launch():
            p = subprocess.Popen([sys.executable, __file__, '--parent', str(inner.id),
                                  '--clip', *map(str, clip)], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, text=True)
            processes.append(p)
            if not select.select([p.stdout], [], [], 5)[0]:
                raise RuntimeError('Tracker startup timed out')
            line = p.stdout.readline()
            if not line:
                raise RuntimeError(f"Tracker exited: {p.poll()}")
            info = json.loads(line)
            assert info['ancestor'] == snapshot(dpy, inner)[0].id
            return p, info['window']

        p, xid = launch()
        overlay = dpy.create_resource_object('window', xid)
        settle(dpy)
        initial = shot('tracked', output)
        stroke = (origin[0]+clip[0]+12, origin[1]+clip[1]+16)
        assert initial.getpixel(stroke)[1] > 130, 'No blended stroke'
        # No commands are sent to the tracker for any of these transitions.
        top.configure(x=260, y=220)
        dpy.sync()
        wait_until(lambda: (lambda a,b:(a.x,a.y)==(b[0]+clip[0],b[1]+clip[1]))(
            root.translate_coords(overlay,0,0), snapshot(dpy,inner)[1]), 'Move not tracked')
        settle(dpy)
        new_origin = snapshot(dpy,inner)[1]
        print('MOVED', new_origin, snapshot(dpy,inner)[2], flush=True)
        assert new_origin != origin, 'Parent did not actually move'
        moved = shot('moved', output)
        assert moved.getpixel((new_origin[0]+clip[0]+12,new_origin[1]+clip[1]+16))[1] > 130
        # Raise an unrelated window, then the owner, and lower the owner
        # again. Root sibling order must track the real WM frame.
        cover = root.create_window(240,200,500,340,0,screen.root_depth,X.InputOutput,
                                   X.CopyFromParent,background_pixel=0x8a2020,
                                   override_redirect=True)
        cover.map()
        dpy.sync()
        settle(dpy)
        pos=(new_origin[0]+clip[0]+12,new_origin[1]+clip[1]+16)
        assert shot('covered',output).getpixel(pos)==(138,32,32)

        def adjacent():
            ids=[w.id for w in root.query_tree().children]
            return ids[ids.index(top.id)+1:ids.index(top.id)+2]==[xid]

        top.configure(stack_mode=X.Above)
        dpy.sync()
        wait_until(adjacent,'Restack above raised owner failed')
        top.configure(stack_mode=X.Below,sibling=cover)
        dpy.sync()
        wait_until(adjacent,'Restack below cover failed')
        settle(dpy)
        assert shot('restacked',output).getpixel(pos)==(138,32,32)
        cover.unmap()
        dpy.sync()
        # A size change invalidates the coordinate snapshot; do not keep
        # drawing stale paths even if the editor hasn't responded yet.
        inner.configure(width=380)
        dpy.sync()
        wait_until(lambda:p.poll() is not None and not window_exists(dpy,xid),'Resize left stale surface')
        assert p.returncode==0
        p,xid=launch()
        inner.unmap()
        dpy.sync()
        wait_until(lambda:p.poll() is not None and not window_exists(dpy,xid),'Unmap left stale surface')
        assert p.returncode==0
        inner.map()
        dpy.sync()
        wait_until(lambda:snapshot(dpy,inner) is not None,'Owner did not remap')
        p,xid=launch()
        p.stdin.close()
        wait_until(lambda:p.poll() is not None and not window_exists(dpy,xid),'EOF left stale surface')
        assert p.returncode==0
        p,xid=launch()
        inner.destroy()
        dpy.sync()
        wait_until(lambda:p.poll() is not None and not window_exists(dpy,xid),'Destroy left stale surface')
        assert p.returncode==0
        print('ARGB lifecycle passed: WM ancestor, autonomous move/restack, occlusion, resize/unmap/EOF/destroy cleanup',flush=True)
    finally:
        for p in processes:
            if p.poll() is None:
                p.terminate()
            p.wait(timeout=5)
        if cover is not None:
            cover.destroy()
        outer.destroy()
        dpy.sync()
        dpy.close()


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--parent',type=int)
    parser.add_argument('--clip',type=int,nargs=4)
    parser.add_argument('--output',type=Path)
    args=parser.parse_args()
    if args.parent is not None:
        worker(args.parent,args.clip)
    else:
        selftest(args.output)
