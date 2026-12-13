"""Strict, real desktop smoke test for the standalone Win32 probe."""
# SPDX-License-Identifier: GPL-3.0-or-later
import ctypes as C
from ctypes import wintypes as W
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import time

from PIL import ImageGrab


user = C.WinDLL("user32", use_last_error=True)
dwm = C.WinDLL("dwmapi")
shcore = C.WinDLL("shcore")
HWND = W.HWND


class WindowInfo(C.Structure):
    _fields_ = [
        ("cbSize", W.DWORD),
        ("rcWindow", W.RECT),
        ("rcClient", W.RECT),
        ("dwStyle", W.DWORD),
        ("dwExStyle", W.DWORD),
        ("dwWindowStatus", W.DWORD),
        ("cxWindowBorders", W.UINT),
        ("cyWindowBorders", W.UINT),
        ("atomWindowType", W.WORD),
        ("wCreatorVersion", W.WORD),
    ]


user.GetWindowInfo.argtypes = [HWND, C.POINTER(WindowInfo)]
user.GetWindowInfo.restype = W.BOOL
user.MonitorFromWindow.argtypes = [HWND, W.DWORD]
user.MonitorFromWindow.restype = W.HANDLE
shcore.GetDpiForMonitor.argtypes = [W.HANDLE, C.c_int, C.POINTER(W.UINT), C.POINTER(W.UINT)]
shcore.GetDpiForMonitor.restype = C.c_long
user.SetProcessDpiAwarenessContext.argtypes = [C.c_void_p]
user.SetProcessDpiAwarenessContext.restype = W.BOOL
user.GetForegroundWindow.restype = HWND
user.GetDpiForWindow.argtypes = [HWND]
user.GetDpiForWindow.restype = W.UINT
user.SetForegroundWindow.argtypes = [HWND]
user.SetForegroundWindow.restype = W.BOOL
user.WindowFromPoint.argtypes = [W.POINT]
user.WindowFromPoint.restype = HWND
user.GetAncestor.argtypes = [HWND, W.UINT]
user.GetAncestor.restype = HWND
user.IsWindow.argtypes = [HWND]
user.IsWindow.restype = W.BOOL
user.IsWindowVisible.argtypes = [HWND]
user.IsWindowVisible.restype = W.BOOL
user.SetCursorPos.argtypes = [C.c_int, C.c_int]
user.SetCursorPos.restype = W.BOOL
user.mouse_event.argtypes = [W.DWORD, W.DWORD, W.DWORD, W.DWORD, C.c_size_t]
user.GetWindow.argtypes = [HWND, W.UINT]
user.GetWindow.restype = HWND
user.GetSystemMetrics.argtypes = [C.c_int]
user.GetSystemMetrics.restype = C.c_int
user.PostMessageW.argtypes = [HWND, W.UINT, W.WPARAM, W.LPARAM]
user.PostMessageW.restype = W.BOOL
user.GetWindowLongW.argtypes = [HWND, C.c_int]
user.GetWindowLongW.restype = W.LONG
user.GetWindowRect.argtypes = [HWND, C.POINTER(W.RECT)]
user.GetWindowRect.restype = W.BOOL
user.SetWindowPos.argtypes = [HWND, HWND, C.c_int, C.c_int, C.c_int, C.c_int, W.UINT]
user.SetWindowPos.restype = W.BOOL
user.ShowWindowAsync.argtypes = [HWND, C.c_int]
user.ShowWindowAsync.restype = W.BOOL
user.IsIconic.argtypes = [HWND]
user.IsIconic.restype = W.BOOL
user.RedrawWindow.argtypes = [HWND, C.c_void_p, C.c_void_p, W.UINT]
user.RedrawWindow.restype = W.BOOL


def wait_for(predicate, message, seconds=12):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            result = predicate()
        except (OSError, ValueError):
            result = None
        if result:
            return result
        time.sleep(.08)
    raise AssertionError(message)


def physical_client(hwnd):
    info = WindowInfo()
    info.cbSize = C.sizeof(info)
    assert user.GetWindowInfo(hwnd, C.byref(info)), "GetWindowInfo failed"
    r = info.rcClient
    assert r.right > r.left and r.bottom > r.top
    return r.left, r.top, r.right, r.bottom


def monitor_dpi(hwnd):
    # The PM-aware test process can query the effective monitor DPI
    # independently of the worker's hidden PMv2 window.
    monitor = user.MonitorFromWindow(hwnd, 2)
    x, y = W.UINT(), W.UINT()
    assert monitor and shcore.GetDpiForMonitor(monitor, 0, C.byref(x), C.byref(y)) == 0
    assert x.value == y.value and x.value > 0
    return x.value


def client_transform(hwnd):
    rect = physical_client(hwnd)
    owner = user.GetDpiForWindow(hwnd)
    dpi = monitor_dpi(hwnd)
    assert owner > 0
    return rect, dpi / owner


def screen_point(hwnd, x, y):
    (left, top, _, _), scale = client_transform(hwnd)
    return left + math.floor(x*scale+.5), top + math.floor(y*scale+.5)


def park(hwnd):
    left, top, right, bottom = physical_client(hwnd)
    assert user.SetCursorPos(max(left, right-20), max(top, bottom-30))
    time.sleep(.25)


def screenshot(path, bounds):
    dwm.DwmFlush()
    time.sleep(.25)
    image = ImageGrab.grab(bbox=bounds, all_screens=True).convert("RGB")
    image.save(path)
    return image


def click(hwnd, local):
    assert user.GetForegroundWindow() == hwnd, "Emacs is not foreground"
    x, y = screen_point(hwnd, *local)
    assert user.SetCursorPos(x, y)
    time.sleep(.2)
    user.mouse_event(0x0002, 0, 0, 0, 0)
    time.sleep(.08)
    user.mouse_event(0x0004, 0, 0, 0, 0)


def assert_point(out, bounds):
    wait_for(lambda: bounds[0] <= int((out / "point.txt").read_text()) < bounds[1],
             f"Physical click missed buffer range {bounds}")


def probe_ready(process, out):
    if process.poll() is not None:
        raise RuntimeError(f"Helper exited: {(out / 'helper.log').read_text()}")
    for line in (out / "helper.log").read_text().splitlines():
        if line.startswith("ready "):
            return list(map(int, line.split()[1:]))


def compare(out, before, painted, raw):
    width, height = before.size
    assert len(raw) == width * height * 4
    bg, fg = before.load(), painted.load()
    stroke = partial = incorrect = unrelated = max_error = 0
    ink_point = None
    for y in range(height):
        for x in range(width):
            i = (y*width+x)*4
            b, g, r, a = raw[i:i+4]
            assert max(r, g, b) <= a, "Backing surface is not premultiplied"
            expected = tuple(round(c + v*(255-a)/255)
                             for c, v in zip((r, g, b), bg[x,y]))
            error = max(abs(u-v) for u, v in zip(expected, fg[x,y]))
            if a:
                stroke += 1
                partial += a < 150
                incorrect += error > 4
                max_error = max(max_error, error)
                if a >= 150 and ink_point is None:
                    ink_point = (x, y)
            else:
                unrelated += error != 0
    assert sum(min(p) > 160 for p in before.getdata()) > 100, "No visible parent text"
    print(f"Win32 alpha: {stroke} stroke pixels, {partial} antialiased, "
          f"{incorrect} blend differences, {unrelated} background changes, "
          f"max stroke error {max_error}", flush=True)
    assert stroke > 100 and partial > 30 and ink_point is not None
    assert incorrect <= 8, "Incorrect desktop source-over composition"
    assert unrelated <= 80, "Unrelated background changed"
    return ink_point


def assert_curve_geometry(geom, width, height, raw):
    """Independently sample the physical cubic; the raw buffer alone is
    not proof that the arrow is attached to the expected coordinates."""
    sx = width / geom["clip"][2]
    sy = height / geom["clip"][3]
    a = geom["curve"]
    samples = []
    for i in range(501):
        t = i / 500
        u = 1-t
        x = sx * (u**3*a[0] + 3*u*u*t*a[2] + 3*u*t*t*a[4] + t**3*a[6])
        y = sy * (u**3*a[1] + 3*u*u*t*a[3] + 3*u*t*t*a[5] + t**3*a[7])
        samples.append((x, y))
    radius = math.ceil(max(sx, sy)*geom["style"][4]/2)+1
    covered = 0
    for x, y in samples[25:-25:5]:
        found = any(
            raw[(py*width+px)*4+3] > 64
            for py in range(max(0, round(y)-radius), min(height, round(y)+radius+1))
            for px in range(max(0, round(x)-radius), min(width, round(x)+radius+1))
        )
        covered += found
    assert covered >= 85, f"Only {covered}/91 physical cubic samples touched stroke"
    print(f"Independent physical cubic coverage: {covered}/91", flush=True)


def window_rect(hwnd):
    rect = W.RECT()
    assert user.GetWindowRect(hwnd, C.byref(rect)), "GetWindowRect failed"
    return rect.left, rect.top, rect.right, rect.bottom


def clip_rect(geom):
    x, y, w, h = geom["clip"]
    (left, top, right, bottom), scale = client_transform(geom["hwnd"])
    a, b = left+math.floor(x*scale+.5), top+math.floor(y*scale+.5)
    c, d = left+math.floor((x+w)*scale+.5), top+math.floor((y+h)*scale+.5)
    assert a >= left and b >= top and c <= right+1 and d <= bottom+1, (
        f"Clip exceeds physical client: {(a,b,c,d)}, client={(left,top,right,bottom)}, scale={scale}"
    )
    return a, b, min(c, right), min(d, bottom)


def mouse_click(x, y):
    assert user.SetCursorPos(x, y)
    time.sleep(.15)
    user.mouse_event(0x0002, 0, 0, 0, 0)
    time.sleep(.08)
    user.mouse_event(0x0004, 0, 0, 0, 0)


def activate(geom):
    hwnd = geom["hwnd"]
    user.SetForegroundWindow(hwnd)
    if user.GetForegroundWindow() != hwnd:
        mouse_click(*screen_point(hwnd, *geom["source_click"]))
    wait_for(lambda: user.GetForegroundWindow() == hwnd, "Could not restore Emacs focus")


def matching_overlay(worker, overlay, geom):
    if worker.poll() is not None:
        raise RuntimeError(f"Overlay worker exited prematurely: {worker.returncode}")
    return user.IsWindowVisible(overlay) and window_rect(overlay) == clip_rect(geom)


def open_worker(helper, geom, out):
    out.mkdir(parents=True, exist_ok=True)
    with (out / "helper.log").open("wb") as log:
        worker = subprocess.Popen(
            [str(helper), *map(str, [geom["hwnd"], geom["pid"], *geom["clip"],
                                    *geom["curve"], *geom["style"]]),
             str(out / "surface.bgra")],
            stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
    try:
        overlay, ox, oy, ow, oh = wait_for(
            lambda: probe_ready(worker, out), "Lifecycle worker did not become ready"
        )
        assert (ox, oy, ox+ow, oy+oh) == clip_rect(geom)
        assert user.GetWindow(overlay, 4) == geom["hwnd"]
        return worker, overlay
    except BaseException:
        if worker.poll() is None:
            worker.terminate()
            worker.wait(timeout=8)
        raise


def wait_retired(worker, overlay):
    worker.wait(timeout=8)
    assert worker.returncode == 0, f"Worker retirement returned {worker.returncode}"
    assert not user.IsWindow(overlay), "Overlay survived owner or geometry loss"


def fixture_command(editor, out, command):
    (out / "ack.txt").unlink(missing_ok=True)
    pending = out / "command.tmp"
    pending.write_text(command, encoding="ascii")
    pending.replace(out / "command.txt")

    def done():
        if (out / "emacs-error.txt").exists():
            raise RuntimeError((out / "emacs-error.txt").read_text())
        if editor.poll() is not None:
            raise RuntimeError(f"Emacs exited during {command}: {editor.returncode}")
        return (out / "ack.txt").read_text() == command

    wait_for(done, f"Emacs did not acknowledge {command}")
    return json.loads((out / "geometry.json").read_text())


def open_occluder(helper, bounds, out):
    x, y, right, bottom = bounds
    with (out / "occluder.log").open("wb") as log:
        process = subprocess.Popen(
            [str(helper), "--occluder", *map(str, (x, y, right-x, bottom-y))],
            stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )

    def ready():
        if process.poll() is not None:
            raise RuntimeError(f"Occluder exited: {(out / 'occluder.log').read_text()}")
        for line in (out / "occluder.log").read_text().splitlines():
            if line.startswith("occluder "):
                return int(line.split()[1])

    try:
        hwnd = wait_for(ready, "Independent occluding window did not start")
        assert window_rect(hwnd) == bounds
        return process, hwnd
    except BaseException:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=8)
        raise


def lifecycle(editor, helper, geom, out, before):
    """Track the live owner without any Lisp/native drawing update."""
    hwnd = geom["hwnd"]
    worker = occluder_process = None
    try:
        lifecycle_out = out / "lifecycle"
        worker, overlay = open_worker(helper, geom, lifecycle_out)
        raw = (lifecycle_out / "surface.bgra").read_bytes()
        old_bounds = clip_rect(geom)
        old_window = window_rect(hwnd)
        # Use an actual position change, keeping the complete frame on screen.
        dx = min(240, user.GetSystemMetrics(0) - old_window[2] - 8)
        dy = min(90, user.GetSystemMetrics(1) - old_window[3] - 8)
        assert dx >= 100 and dy >= 40, "Not enough desktop space for movement test"
        # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
        assert user.SetWindowPos(hwnd, None, old_window[0]+dx, old_window[1]+dy,
                                 0, 0, 0x0015)
        wait_for(lambda: clip_rect(geom) ==
                 tuple(value + (dx if i % 2 == 0 else dy)
                       for i, value in enumerate(old_bounds)),
                 "Emacs did not move to requested coordinates")
        wait_for(lambda: matching_overlay(worker, overlay, geom),
                 "Overlay did not autonomously follow frame")
        assert user.GetForegroundWindow() == hwnd
        park(hwnd)
        moved_bounds = clip_rect(geom)
        moved = screenshot(lifecycle_out / "moved.png", moved_bounds)
        ix, iy = compare(lifecycle_out, before, moved, raw)
        print(f"Win32 autonomous move: {old_bounds} -> {moved_bounds}", flush=True)

        # Real parent invalidation must not erase or misplace the popup.
        assert user.RedrawWindow(hwnd, None, None, 0x0001 | 0x0080 | 0x0100)
        redrawn = screenshot(lifecycle_out / "redrawn.png", moved_bounds)
        compare(lifecycle_out, before, redrawn, raw)
        click(hwnd, geom["target_click"])
        assert_point(out, geom["target"])
        click(hwnd, geom["source_click"])
        assert_point(out, geom["source"])
        park(hwnd)

        # Another process owns this opaque popup. It covers the actual
        # stroke and takes foreground focus; no simulated focus event.
        sx, sy, _, _ = moved_bounds
        occlusion = (sx+ix-20, sy+iy-20, sx+ix+200, sy+iy+150)
        occluder_process, other = open_occluder(helper, occlusion, lifecycle_out)
        mouse_click(occlusion[0]+10, occlusion[1]+10)
        wait_for(lambda: user.GetForegroundWindow() == other,
                 "Independent window did not gain focus")
        wait_for(lambda: not user.IsWindowVisible(overlay), "Overlay remained visible over other app")
        assert worker.poll() is None, "Focus loss incorrectly retired helper"
        assert user.GetAncestor(user.WindowFromPoint(W.POINT(sx+ix, sy+iy)), 2) == other
        covered = screenshot(lifecycle_out / "occluded.png", occlusion)
        # The whole opaque window, including the formerly painted pixel.
        assert sum(pixel != (93, 37, 113) for pixel in covered.getdata()) <= 80, (
            "Overlay or other damage appeared on the occluding window"
        )
        assert user.PostMessageW(other, 0x0010, 0, 0)
        occluder_process.wait(timeout=8)
        assert occluder_process.returncode == 0
        activate(geom)
        click(hwnd, geom["source_click"])
        assert_point(out, geom["source"])
        park(hwnd)
        wait_for(lambda: matching_overlay(worker, overlay, geom),
                 "Overlay did not restore on foreground return")
        compare(lifecycle_out, before, screenshot(lifecycle_out / "focus-returned.png",
                                                  moved_bounds), raw)
        print("Win32 independent occlusion and foreground recovery passed", flush=True)

        # Windows may hide an owned popup automatically on minimize;
        # the worker must remain alive and restore its original geometry.
        user.ShowWindowAsync(hwnd, 6)  # SW_MINIMIZE
        wait_for(lambda: user.IsIconic(hwnd), "Frame did not minimize")
        wait_for(lambda: not user.IsWindowVisible(overlay), "Minimized owner left overlay visible")
        assert worker.poll() is None
        screenshot(lifecycle_out / "minimized.png",
                   (0, 0, user.GetSystemMetrics(0), user.GetSystemMetrics(1)))
        user.ShowWindowAsync(hwnd, 9)  # SW_RESTORE
        wait_for(lambda: not user.IsIconic(hwnd) and user.IsWindowVisible(hwnd),
                 "Frame did not restore")
        activate(geom)
        park(hwnd)
        wait_for(lambda: matching_overlay(worker, overlay, geom),
                 "Overlay did not restore after minimize")
        compare(lifecycle_out, before, screenshot(lifecycle_out / "restored.png",
                                                  clip_rect(geom)), raw)
        print("Win32 minimize/restore passed without helper restart", flush=True)

        # Return to the original position to leave room for a larger frame.
        assert user.SetWindowPos(hwnd, None, old_window[0], old_window[1], 0, 0, 0x0015)
        wait_for(lambda: matching_overlay(worker, overlay, geom),
                 "Overlay did not follow second move")
        assert user.SetWindowPos(hwnd, None, 0, 0,
                                 old_window[2]-old_window[0]+80,
                                 old_window[3]-old_window[1]+48,
                                 0x0016)  # NOMOVE | NOZORDER | NOACTIVATE
        wait_retired(worker, overlay)
        assert "retired: client size changed" in (lifecycle_out / "helper.log").read_text()
        assert editor.poll() is None and user.IsWindow(hwnd)
        resized = fixture_command(editor, out, "geometry")
        assert resized["hwnd"] == hwnd and resized["clip"][2:] != geom["clip"][2:]
        print("Win32 resize retired stale geometry; fresh clip:", resized["clip"], flush=True)

        # Fresh Lisp geometry may attach a new helper to the resized owner.
        activate(resized)
        click(hwnd, resized["source_click"])
        assert_point(out, resized["source"])
        park(hwnd)
        rebound_out = out / "rebound"
        rebound_out.mkdir(exist_ok=True)
        resized_before = screenshot(rebound_out / "before.png", clip_rect(resized))
        worker, overlay = open_worker(helper, resized, rebound_out)
        compare(rebound_out, resized_before,
                screenshot(rebound_out / "overlay.png", clip_rect(resized)),
                (rebound_out / "surface.bgra").read_bytes())
        print("Win32 fresh geometry reattachment passed", flush=True)

        # Replace the actual bound Emacs frame while keeping the same PID.
        replacement = fixture_command(editor, out, "replace-frame")
        wait_retired(worker, overlay)
        assert editor.poll() is None and not user.IsWindow(hwnd)
        assert replacement["pid"] == geom["pid"] and replacement["hwnd"] != hwnd
        print("Win32 owning frame destruction passed with Emacs still alive", flush=True)

        # Finally terminate only the dedicated test Emacs. The worker
        # owns a process handle and must disappear without Lisp cleanup.
        activate(replacement)
        worker, overlay = open_worker(helper, replacement, out / "owner-exit")
        editor.terminate()
        editor.wait(timeout=8)
        wait_retired(worker, overlay)
        assert not user.IsWindow(replacement["hwnd"])
        print("Win32 owner process exit retired the native window independently", flush=True)
    finally:
        for process in (occluder_process, worker):
            if process is not None and process.poll() is None:
                process.terminate()
                process.wait(timeout=8)


def terminate_owned_worker(surface, owner_pid, owner_hwnd):
    """Terminate only the worker proven to own this fixture's overlay HWND."""
    kernel = C.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.argtypes = [W.DWORD, W.BOOL, W.DWORD]
    kernel.OpenProcess.restype = W.HANDLE
    kernel.TerminateProcess.argtypes = [W.HANDLE, W.UINT]
    kernel.TerminateProcess.restype = W.BOOL
    kernel.CloseHandle.argtypes = [W.HANDLE]
    kernel.CloseHandle.restype = W.BOOL
    user.GetWindowThreadProcessId.argtypes = [HWND, C.POINTER(W.DWORD)]
    user.GetWindowThreadProcessId.restype = W.DWORD
    worker_pid = W.DWORD()
    assert user.GetWindow(surface["hwnd"], 4) == owner_hwnd
    assert user.GetWindowThreadProcessId(surface["hwnd"], C.byref(worker_pid))
    assert worker_pid.value == surface["worker"] and worker_pid.value != owner_pid
    handle = kernel.OpenProcess(0x0001, False, worker_pid.value)
    assert handle, "Cannot open dedicated renderer worker"
    try:
        assert kernel.TerminateProcess(handle, 1)
    finally:
        kernel.CloseHandle(handle)


def installed_renderer(editor, helper, original, out):
    """Exercise the installed helper through the default semantic registry."""
    geom = fixture_command(editor, out, "geometry")
    hwnd = geom["hwnd"]
    assert hwnd == original["hwnd"]
    activate(geom)
    click(hwnd, geom["source_click"])
    assert_point(out, geom["source"])
    park(hwnd)
    bounds = clip_rect(geom)
    root = out / "installed"
    root.mkdir(exist_ok=True)
    before = screenshot(root / "before.png", bounds)
    # The direct probe uses the same native raster implementation and
    # provides a physical reference for the installed transport.
    reference, probe_hwnd = open_worker(helper, geom, root / "reference")
    try:
        raw = (root / "reference" / "surface.bgra").read_bytes()
        compare(root, before, screenshot(root / "reference.png", bounds), raw)
        assert user.PostMessageW(probe_hwnd, 0x0010, 0, 0)
        wait_retired(reference, probe_hwnd)
    finally:
        if reference.poll() is None:
            reference.terminate()
            reference.wait(timeout=8)

    def state():
        if (out / "emacs-error.txt").exists():
            raise RuntimeError((out / "emacs-error.txt").read_text())
        return json.loads((out / "native-status.json").read_text())

    def drawn(previous_worker=None, minimum_serial=0):
        value = state()
        if (value["ready"] and value["backend"] == "w32" and value["status"] == "drawn"
                and value["overlays"] == 0 and value["worker"] != previous_worker
                and value["serial"] >= minimum_serial and value["hwnd"]
                and user.IsWindowVisible(value["hwnd"])):
            return value

    fixture_command(editor, out, "native-enable")
    first = wait_for(drawn, "Default semantic registry did not draw Windows arrows", 20)
    assert first["requests"] == 1
    assert user.GetWindow(first["hwnd"], 4) == hwnd
    assert user.GetDpiForWindow(first["hwnd"]) == monitor_dpi(hwnd)
    painted = screenshot(root / "installed.png", bounds)
    compare(root, before, painted, raw)
    click(hwnd, geom["target_click"])
    assert_point(out, geom["target"])
    click(hwnd, geom["source_click"])
    assert_point(out, geom["source"])
    park(hwnd)
    print(f"Installed Win32 renderer drew and accepted physical input: {first}", flush=True)

    # Changed style must use the same worker and advance its serial.
    fixture_command(editor, out, "native-narrow")
    narrow = wait_for(lambda: drawn(minimum_serial=first["serial"]+1),
                      "Changed geometry was not acknowledged")
    assert narrow["worker"] == first["worker"] and narrow["hwnd"] == first["hwnd"]
    changed = screenshot(root / "narrow.png", bounds)
    assert sum(a != b for a,b in zip(changed.getdata(), painted.getdata())) > 30
    fixture_command(editor, out, "native-restore")
    restored = wait_for(lambda: drawn(minimum_serial=narrow["serial"]+1),
                        "Restored style was not acknowledged")
    assert restored["worker"] == first["worker"] and restored["requests"] == 1
    compare(root, before, screenshot(root / "restored.png", bounds), raw)
    print("Installed Win32 persistent worker acknowledged changed and restored style", flush=True)

    terminate_owned_worker(first, geom["pid"], hwnd)

    def fallback():
        value = state()
        if (value["active"] and not value["ready"] and value["overlays"] == 2
                and value["error"] and not user.IsWindow(first["hwnd"])):
            return value
    fallen = wait_for(fallback, "Worker loss did not restore semantic highlights")
    assert fallen["requests"] == 1
    (root / "fallback.json").write_text(json.dumps(fallen), encoding="utf-8")
    recovered = wait_for(lambda: drawn(previous_worker=first["worker"]),
                         "Native Windows recovery did not reattach", 20)
    assert recovered["requests"] == 1 and recovered["hwnd"] != first["hwnd"]
    compare(root, before, screenshot(root / "recovered.png", bounds), raw)
    print("Installed Win32 recovered from real worker termination without requerying", flush=True)
    fixture_command(editor, out, "native-disable")
    wait_for(lambda: not state()["active"] and not user.IsWindow(recovered["hwnd"]),
             "Mode disable left an active native surface")
    after = screenshot(root / "after.png", bounds)
    assert sum(a != b for a,b in zip(before.getdata(), after.getdata())) <= 80
    print("Installed Win32 mode cleanup passed", flush=True)


def simultaneous_windows(editor, helper, original, out):
    """Verify two installed worker HWNDs coexist over distinct real splits."""
    root = out / "multi-window"
    root.mkdir(exist_ok=True)
    fixture_command(editor, out, "multi-setup")
    geoms = json.loads((out / "multi-geometry.json").read_text())
    assert len(geoms) == 2
    hwnd = original["hwnd"]
    assert all(g["hwnd"] == hwnd for g in geoms)
    bounds = [clip_rect(g) for g in geoms]
    assert bounds[0][3] <= bounds[1][1], "Split clips overlap"
    activate(geoms[0])
    park(hwnd)
    before = [screenshot(root / f"before-{i}.png", rect)
              for i, rect in enumerate(bounds)]

    # Compare against the independently captured native raster in each
    # clip. No test-only drawing API is used by the installed instances.
    raws = []
    for i, geom in enumerate(geoms):
        reference, overlay = open_worker(helper, geom, root / f"reference-{i}")
        try:
            raw = (root / f"reference-{i}" / "surface.bgra").read_bytes()
            compare(root, before[i],
                    screenshot(root / f"reference-{i}.png", bounds[i]), raw)
            assert user.PostMessageW(overlay, 0x0010, 0, 0)
            wait_retired(reference, overlay)
            raws.append(raw)
        finally:
            if reference.poll() is None:
                reference.terminate()
                reference.wait(timeout=8)

    def state():
        return json.loads((out / "multi-status.json").read_text())

    def both_drawn():
        values = state()
        if all(v["active"] and v["controller"] and v["ready"] and v["overlays"] == 0
               and v["status"] == "drawn" and v["worker"]
               and v["hwnd"] and user.IsWindowVisible(v["hwnd"]) for v in values):
            return values

    def unchanged_owner(index, first, current):
        assert current[index]["worker"] == first[index]["worker"]
        assert current[index]["hwnd"] == first[index]["hwnd"]

    def verify(index, stage):
        painted = screenshot(root / f"{stage}-{index}.png", bounds[index])
        ink = compare(root, before[index], painted, raws[index])
        hit = user.WindowFromPoint(W.POINT(bounds[index][0]+ink[0],
                                         bounds[index][1]+ink[1]))
        assert user.GetAncestor(hit, 2) == hwnd, "Arrow intercepted physical input"
        return painted

    fixture_command(editor, out, "multi-draw")
    first = wait_for(both_drawn, "Two installed split surfaces did not coexist", 20)
    assert len({v["worker"] for v in first}) == 2
    assert len({v["hwnd"] for v in first}) == 2
    assert all(v["requests"] == 1 for v in first)
    for i, v in enumerate(first):
        assert user.GetWindow(v["hwnd"], 4) == hwnd
        assert user.GetDpiForWindow(v["hwnd"]) == monitor_dpi(hwnd)
        assert window_rect(v["hwnd"]) == bounds[i]
    painted = [verify(i, "both") for i in range(2)]
    print(f"Win32 simultaneous split overlays: {first}", flush=True)

    # Physical clicks must select the intended split and its real text,
    # not the transparent overlay. Selection must not retire either one.
    for i, geom in enumerate(geoms):
        click(hwnd, geom["target_click"])
        wait_for(lambda: state()[i]["selected"] and
                 geom["target"][0] <= state()[i]["point"] < geom["target"][1],
                 "Click-through did not select the split's target")
        click(hwnd, geom["source_click"])
        wait_for(lambda: geom["source"][0] <= state()[i]["point"] < geom["source"][1],
                 "Click-through did not return to the split's source")
        unchanged_owner(0, first, state())
        unchanged_owner(1, first, state())
    park(hwnd)

    # Capture the current baseline after selection, then compare the
    # unaffected sibling while a different stroke is acknowledged in A.
    before_change = screenshot(root / "before-change-0.png", bounds[0])
    sibling = screenshot(root / "before-change-1.png", bounds[1])
    fixture_command(editor, out, "multi-narrow-first")
    narrow = wait_for(lambda: both_drawn() and
                      state()[0]["serial"] > first[0]["serial"] and state(),
                      "First split did not acknowledge its new style")
    unchanged_owner(0, first, narrow)
    unchanged_owner(1, first, narrow)
    assert narrow[1]["serial"] == first[1]["serial"], "Sibling redraw was not isolated"
    changed = screenshot(root / "narrow-0.png", bounds[0])
    assert sum(a != b for a,b in zip(before_change.getdata(), changed.getdata())) > 30
    assert sum(a != b for a,b in zip(sibling.getdata(),
                                   screenshot(root / "narrow-1.png", bounds[1]).getdata())) <= 80
    fixture_command(editor, out, "multi-restore-first")
    restored = wait_for(lambda: both_drawn() and
                        state()[0]["serial"] > narrow[0]["serial"] and state(),
                        "First split did not acknowledge restored style")
    unchanged_owner(0, first, restored)
    unchanged_owner(1, first, restored)
    assert restored[1]["serial"] == first[1]["serial"]
    verify(0, "restored")
    verify(1, "restored")

    # The first split is unselected after the physical clicks above.
    # Its real worker failure must restore highlights and retry while
    # the selected sibling remains continuously ready.
    assert not restored[0]["selected"] and restored[1]["selected"]
    terminate_owned_worker(restored[0], original["pid"], hwnd)

    def first_fallback():
        values = state()
        unchanged_owner(1, first, values)
        assert values[1]["ready"] and values[1]["requests"] == 1
        if (values[0]["controller"] and not values[0]["ready"]
                and values[0]["overlays"] == 2 and values[0]["error"]
                and not user.IsWindow(restored[0]["hwnd"])):
            return values

    fallen = wait_for(first_fallback, "Unselected split did not enter highlight fallback")
    assert fallen[0]["requests"] == 1
    (root / "first-fallback.json").write_text(json.dumps(fallen), encoding="utf-8")

    def first_recovered():
        values = both_drawn()
        if values and values[0]["worker"] != restored[0]["worker"]:
            return values

    recovered = wait_for(first_recovered, "Unselected split did not recover", 20)
    assert recovered[0]["hwnd"] != restored[0]["hwnd"]
    assert all(v["requests"] == 1 for v in recovered)
    unchanged_owner(1, first, recovered)
    assert recovered[1]["serial"] == first[1]["serial"]
    verify(0, "recovered")
    verify(1, "recovered")
    print("Win32 visible semantic background split recovered without requerying", flush=True)

    # Disable only the first document; the selected sibling's HWND,
    # serial and pixels must remain those of its original drawing.
    fixture_command(editor, out, "multi-clear-first")
    wait_for(lambda: not state()[0]["active"] and not state()[0]["controller"]
             and not user.IsWindow(recovered[0]["hwnd"]),
             "First split did not clear")
    remaining = state()
    unchanged_owner(1, first, remaining)
    assert remaining[1]["serial"] == first[1]["serial"]
    assert user.IsWindowVisible(first[1]["hwnd"])
    after = screenshot(root / "cleared-0.png", bounds[0])
    assert sum(a != b for a,b in zip(before[0].getdata(), after.getdata())) <= 80
    verify(1, "remaining")
    print("Win32 two public semantic split surfaces independently updated and cleared", flush=True)
    fixture_command(editor, out, "multi-cleanup")
    wait_for(lambda: not user.IsWindow(first[1]["hwnd"]), "Second split survived cleanup")
    print("Win32 simultaneous split cleanup passed", flush=True)


def spanning_windows(editor, helper, original, out):
    """Validate public same-document spans on the actual scaled desktop."""
    hwnd = original["hwnd"]

    def layout(kind):
        fixture_command(editor, out, "span-" + kind)
        return json.loads((out / "span-geometry.json").read_text())

    def state():
        return json.loads((out / "span-status.json").read_text())

    def drawn(geom, owner=True, serial=0):
        value = state()
        if (value["active"] and value["ready"] and value["owner"] == owner
                and value["controllers"] == value["sessions"] == 1
                and value["requests"] == 1 and value["overlays"] == 0
                and not value["error"] and value["status"] == "drawn"
                and value["serial"] >= serial and value["hwnd"]
                and value["clip"] == geom["clip"] and value["curves"] == [geom["curve"]]
                and user.IsWindowVisible(value["hwnd"])
                and window_rect(value["hwnd"]) == clip_rect(geom)):
            assert user.GetWindow(value["hwnd"], 4) == hwnd
            assert user.GetDpiForWindow(value["hwnd"]) == monitor_dpi(hwnd)
            return value

    def different(a, b):
        assert a.size == b.size
        return sum(p != q for p, q in zip(a.getdata(), b.getdata()))

    for side in ("right", "below"):
        root = out / "spanning" / side
        root.mkdir(parents=True, exist_ok=True)
        # Separate the editor's changing text from the rendered pixels:
        # obtain matching baselines and native reference rasters for both
        # layouts before starting any public semantic controller.
        expanded = layout(side)
        activate(expanded)
        park(hwnd)
        union = clip_rect(expanded)

        def capture(name):
            return screenshot(root / (name + ".png"), union)

        def crop(image, rect):
            return image.crop((rect[0]-union[0], rect[1]-union[1],
                               rect[2]-union[0], rect[3]-union[1]))

        def ref(geom, name, baseline):
            reference, popup = open_worker(helper, geom, root / ("reference-" + name))
            try:
                raw = (root / ("reference-" + name) / "surface.bgra").read_bytes()
                rect = clip_rect(geom)
                compare(root, crop(baseline, rect), crop(capture("reference-" + name), rect), raw)
                assert_curve_geometry(geom, rect[2]-rect[0], rect[3]-rect[1], raw)
                assert user.PostMessageW(popup, 0x0010, 0, 0)
                wait_retired(reference, popup)
                return raw
            finally:
                if reference.poll() is None:
                    reference.terminate()
                    reference.wait(timeout=8)

        def verify(geom, name, baseline, raw):
            rect = clip_rect(geom)
            image = capture(name)
            compare(root, crop(baseline, rect), crop(image, rect), raw)
            # Compare all pixels outside the current native clip as well.
            outside = image.copy()
            outside.paste(crop(baseline, rect), (rect[0]-union[0], rect[1]-union[1]))
            assert different(outside, baseline) <= 80, "Paint leaked outside current clip"
            return image

        before = capture("expanded-before")
        expanded_raw = ref(expanded, "expanded", before)
        local = layout("local")
        local_before = capture("local-before")
        local_raw = ref(local, "local", local_before)
        hidden = layout("hidden")
        hidden_before = capture("hidden-before")
        assert not hidden["curve"]
        assert layout("expanded") == expanded
        fixture_command(editor, out, "span-enable")
        first = wait_for(lambda: drawn(expanded), "Public spanning session did not draw", 20)
        verify(expanded, "expanded-overlay", before, expanded_raw)

        # Verify a genuinely painted pixel in the destination split is
        # hit-tested through the popup, then click its actual reference.
        remote = clip_rect(dict(expanded, clip=expanded["remote_clip"]))
        width, height = union[2]-union[0], union[3]-union[1]
        hit = next(((x, y) for y in range(remote[1]-union[1], remote[3]-union[1])
                    for x in range(remote[0]-union[0], remote[2]-union[0])
                    if 0 <= x < width and 0 <= y < height
                    and expanded_raw[(y*width+x)*4+3] >= 150), None)
        assert hit is not None, "No native stroke in destination text clip"
        actual = user.WindowFromPoint(W.POINT(union[0]+hit[0], union[1]+hit[1]))
        assert user.GetAncestor(actual, 2) == hwnd, "Spanning stroke intercepted input"
        click(hwnd, expanded["target_click"])
        peer = wait_for(lambda: drawn(expanded, owner=False), "Reference split did not own cached span")
        assert expanded["target"][0] <= peer["point"] < expanded["target"][1]
        wait_for(lambda: not user.IsWindow(first["hwnd"]),
                 "Retired selected owner retained native window")
        click(hwnd, expanded["source_click"])
        returned = wait_for(lambda: drawn(expanded), "Source split did not regain cached span")
        assert expanded["source"][0] <= returned["point"] < expanded["source"][1]
        wait_for(lambda: not user.IsWindow(peer["hwnd"]),
                 "Retired reference owner retained native window")
        park(hwnd)
        verify(expanded, "returned", before, expanded_raw)

        assert layout("local") == local
        shrunk = wait_for(lambda: drawn(local, serial=returned["serial"]+1),
                          "Native spanning clip did not shrink")
        assert (shrunk["hwnd"], shrunk["worker"]) == (returned["hwnd"], returned["worker"])
        verify(local, "local-overlay", local_before, local_raw)
        assert layout("hidden") == hidden

        def hidden_ready():
            value = state()
            return (value["active"] and not value["ready"] and value["overlays"] == 2
                    and value["status"] == "hidden" and value["worker"] == shrunk["worker"]
                    and value["requests"] == 1 and not user.IsWindowVisible(shrunk["hwnd"]))

        wait_for(hidden_ready, "Hidden spanning geometry did not retain highlight fallback")
        concealed = capture("hidden-overlay")
        # Fallback deliberately highlights the visible definition. Allow
        # only its text row (and a two-pixel glyph overhang) to differ.
        row = clip_rect(dict(hidden, clip=hidden["source_row"]))
        rect = (max(union[0], row[0]-2), max(union[1], row[1]-2),
                min(union[2], row[2]+2), min(union[3], row[3]+2))
        concealed.paste(crop(hidden_before, rect), (rect[0]-union[0], rect[1]-union[1]))
        assert different(concealed, hidden_before) <= 80, "Hide left residual arrow pixels"
        assert layout("expanded") == expanded
        restored = wait_for(lambda: drawn(expanded, serial=shrunk["serial"]+1),
                            "Hidden span did not restore")
        assert (restored["hwnd"], restored["worker"]) == (returned["hwnd"], returned["worker"])
        verify(expanded, "restored", before, expanded_raw)
        fixture_command(editor, out, "span-disable")
        wait_for(lambda: not state()["active"] and state()["sessions"] == 0
                 and state()["controllers"] == 0 and not user.IsWindow(restored["hwnd"]),
                 "Spanning cleanup left native or semantic ownership")
        assert different(capture("expanded-after"), before) <= 80
        fixture_command(editor, out, "span-cleanup")
        print(f"Win32 {side}: public spanning pixels, cached handoff, shrink, "
              "hide, restore and cleanup passed", flush=True)


def live_dpi_transition(editor, helper, dpi_lab, original, out):
    """Change real desktop DPI while one Emacs frame remains alive.

    This exercises stale-raster retirement and fresh attachment, not the
    future installed renderer's automatic recovery or two-monitor moves.
    Only the disposable CI desktop can run the scale setter.
    """
    assert os.environ.get("GITHUB_ACTIONS") == "true"
    hwnd, pid = original["hwnd"], original["pid"]
    worker = None
    overlay = None
    root = out / "live-dpi"
    root.mkdir(exist_ok=True)
    try:
        for index, percent in enumerate((150, 125, 150)):
            stage = root / f"{index}-{percent}"
            stage.mkdir(exist_ok=True)
            if index:
                assert worker.poll() is None and user.IsWindowVisible(overlay), (
                    "Expected an active native raster before changing DPI"
                )
                old_overlay = overlay
                old_stage = root / f"{index-1}-{(150, 125, 150)[index-1]}"
                subprocess.run([str(dpi_lab), "set", str(percent)], check=True)
                wait_retired(worker, old_overlay)
                old_log = (old_stage / "helper.log").read_text()
                assert any(reason in old_log for reason in (
                    "retired: overlay DPI changed",
                    "retired: DPI or monitor changed",
                    "retired: client size changed",
                    "retired: client geometry unavailable",
                )), f"Old raster did not report geometry invalidation: {old_log}"
                assert editor.poll() is None and user.IsWindow(hwnd)
                print(f"Win32 live DPI change to {percent}% retired old raster", flush=True)
                # Let the real WM_DPICHANGED/DWM transition reach Emacs.
                # The next native HWND must independently report the new DPI.
                wait_for(lambda: monitor_dpi(hwnd) == 96*percent//100,
                         "Monitor DPI did not reach requested scale")
                time.sleep(.5)
            geom = fixture_command(editor, out, "geometry")
            assert (geom["hwnd"], geom["pid"]) == (hwnd, pid), (
                "DPI transition replaced the original Emacs frame or process"
            )
            activate(geom)
            click(hwnd, geom["target_click"])
            assert_point(out, geom["target"])
            click(hwnd, geom["source_click"])
            assert_point(out, geom["source"])
            park(hwnd)
            print(f"Live DPI geometry: {geom}, physical client={physical_client(hwnd)}, "
                  f"owner DPI={user.GetDpiForWindow(hwnd)}, monitor DPI={monitor_dpi(hwnd)}",
                  flush=True)
            bounds = clip_rect(geom)
            sx, sy, right, bottom = bounds
            w, h = right-sx, bottom-sy
            assert 0 <= sx < right <= user.GetSystemMetrics(0)
            assert 0 <= sy < bottom <= user.GetSystemMetrics(1)
            before = screenshot(stage / "before.png", bounds)
            (stage / "geometry.json").write_text(json.dumps(geom), encoding="utf-8")
            worker, overlay = open_worker(helper, geom, stage)
            actual_dpi = user.GetDpiForWindow(overlay)
            owner_dpi = user.GetDpiForWindow(hwnd)
            assert actual_dpi == 96*percent//100 and owner_dpi > 0, (
                f"Requested {percent}%, native DPI owner={owner_dpi}, overlay={actual_dpi}"
            )
            # Independently check the DPI ratio, allowing endpoint rounding.
            # A system-aware Emacs can keep its original DPI while DWM
            # scales its physical client area on a changed desktop.
            ratio = actual_dpi / owner_dpi
            logical_w, logical_h = geom["clip"][2:]
            assert abs(w-logical_w*ratio) <= 2 and abs(h-logical_h*ratio) <= 2, (
                f"Unexpected owner-to-physical mapping: {logical_w}x{logical_h}, "
                f"{w}x{h}, DPI {owner_dpi}->{actual_dpi}"
            )
            raw = (stage / "surface.bgra").read_bytes()
            ix, iy = compare(stage, before, screenshot(stage / "overlay.png", bounds), raw)
            assert_curve_geometry(geom, w, h, raw)
            hit = user.WindowFromPoint(W.POINT(sx+ix, sy+iy))
            assert user.GetAncestor(hit, 2) == hwnd, "Scaled stroke intercepts input"
            click(hwnd, geom["target_click"])
            assert_point(out, geom["target"])
            click(hwnd, geom["source_click"])
            assert_point(out, geom["source"])
            park(hwnd)
            assert user.GetForegroundWindow() == hwnd
            print(f"Win32 live DPI {percent}%: same HWND={hwnd}, PID={pid}, "
                  f"owner={owner_dpi}, overlay={actual_dpi}, "
                  f"logical={logical_w}x{logical_h}, physical={w}x{h}", flush=True)
        assert user.PostMessageW(overlay, 0x0010, 0, 0)
        wait_retired(worker, overlay)
        after = screenshot(stage / "after.png", bounds)
        remaining = sum(a != b for a, b in zip(before.getdata(), after.getdata()))
        assert remaining <= 80, f"Live DPI test left {remaining} residual pixels"
        print("Win32 live 150% -> 125% -> 150% reattachment passed on same frame", flush=True)
    finally:
        if worker is not None and worker.poll() is None:
            worker.terminate()
            worker.wait(timeout=8)


def main(emacs, helper, out):
    out.mkdir(parents=True, exist_ok=True)
    # A real GUI desktop is required; a session-zero or locked runner
    # must fail, not silently substitute an offscreen bitmap test.
    assert user.SetProcessDpiAwarenessContext(C.c_void_p(-4)), "Cannot set PMv2 DPI context"
    print("Screen:", user.GetSystemMetrics(0), user.GetSystemMetrics(1), flush=True)
    expected_scale = int(os.environ.get("QUIVER_PROBE_SCALE", "100"))
    expected_dpi = expected_scale * 96 // 100
    env = dict(os.environ, QUIVER_PROBE_OUTPUT=str(out))
    with (out / "emacs.log").open("wb") as log:
        editor = subprocess.Popen(
            [str(emacs), "-Q", "-L", ".", "-l", "dev/windows/fixture.el"],
            env=env, stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        worker = None
        try:
            geometry_path = out / "geometry.json"
            def geometry_ready():
                if (out / "emacs-error.txt").exists():
                    raise RuntimeError((out / "emacs-error.txt").read_text())
                if editor.poll() is not None:
                    raise RuntimeError(f"Emacs exited with {editor.returncode}")
                return json.loads(geometry_path.read_text())
            geom = wait_for(geometry_ready, "Native Emacs fixture did not start", 45)
            hwnd = geom["hwnd"]
            assert user.IsWindow(hwnd), "Fixture did not supply real HWND"
            assert user.GetDpiForWindow(hwnd) > 0, "Invalid owner DPI"
            user.SetForegroundWindow(hwnd)
            wait_for(lambda: user.GetForegroundWindow() == hwnd,
                     "No active interactive Emacs desktop")
            bounds = clip_rect(geom)
            sx, sy, right, bottom = bounds
            w, h = right-sx, bottom-sy
            assert sx >= 0 and sy >= 0 and right <= user.GetSystemMetrics(0) and bottom <= user.GetSystemMetrics(1), "Fixture is outside the physical desktop"
            print("Frame geometry:", geom, "capture:", bounds, flush=True)
            click(hwnd, geom["target_click"])
            assert_point(out, geom["target"])
            click(hwnd, geom["source_click"])
            assert_point(out, geom["source"])
            park(hwnd)
            before = screenshot(out / "before.png", bounds)
            raw = out / "surface.bgra"
            with (out / "helper.log").open("wb") as helper_log:
                worker = subprocess.Popen(
                    [str(helper), *map(str, [hwnd, geom["pid"], *geom["clip"],
                                             *geom["curve"], *geom["style"]]), str(raw)],
                    stdout=helper_log, stderr=subprocess.STDOUT,
                    creationflags=subprocess.CREATE_NO_WINDOW,
                )
                overlay, ox, oy, ow, oh = wait_for(
                    lambda: probe_ready(worker, out), "Layered window did not become ready"
                )
                assert (ox, oy, ow, oh) == (sx, sy, w, h), "Layered window offset"
                assert user.GetWindow(overlay, 4) == hwnd, "Wrong popup owner"
                exstyle = user.GetWindowLongW(overlay, -20)
                assert exstyle & 0x00080000 and exstyle & 0x00000020
                assert exstyle & 0x08000000 and not exstyle & 0x00000008
                assert user.IsWindowVisible(overlay)
                assert user.GetForegroundWindow() == hwnd, "Overlay stole activation"
                actual_dpi = user.GetDpiForWindow(overlay)
                assert actual_dpi == expected_dpi, f"Desktop DPI {actual_dpi}, expected {expected_dpi}"
                print(f"Win32 real DPI: owner={user.GetDpiForWindow(hwnd)}, overlay={actual_dpi}, logical={geom['clip'][2:]}, physical={w}x{h}", flush=True)
                painted = screenshot(out / "overlay.png", bounds)
                pixels = raw.read_bytes()
                ix, iy = compare(out, before, painted, pixels)
                assert_curve_geometry(geom, w, h, pixels)
                # Hit-test a genuinely painted (nonzero alpha) point as
                # well as clicking the real target token through the popup.
                hit = user.WindowFromPoint(W.POINT(sx+ix, sy+iy))
                assert user.GetAncestor(hit, 2) == hwnd, "Stroke intercepts hit testing"
                click(hwnd, geom["target_click"])
                assert_point(out, geom["target"])
                click(hwnd, geom["source_click"])
                assert_point(out, geom["source"])
                park(hwnd)
                assert user.PostMessageW(overlay, 0x0010, 0, 0), "Could not close popup"
                worker.wait(timeout=8)
                assert worker.returncode == 0
                assert not user.IsWindow(overlay), "Native window survived clear"
                after = screenshot(out / "after.png", bounds)
                remaining = sum(a != b for a,b in zip(before.getdata(), after.getdata()))
                assert remaining <= 80, f"Clear left {remaining} changed pixels"
                print(f"Real Win32 layered-window probe passed: {remaining} after clear", flush=True)
            installed_renderer(editor, helper, geom, out)
            simultaneous_windows(editor, helper, geom, out)
            spanning_windows(editor, helper, geom, out)
            geom = fixture_command(editor, out, "geometry")
            if expected_scale == 100:
                # Installed semantic activation may have caused redisplay;
                # the independent lifecycle probe must use fresh geometry.
                geom = fixture_command(editor, out, "geometry")
                before = screenshot(out / "lifecycle-before.png", clip_rect(geom))
                lifecycle(editor, helper, geom, out, before)
            else:
                print(f"Win32 real {expected_scale}% static rendering and click-through passed", flush=True)
                if expected_scale == 150 and os.environ.get("QUIVER_PROBE_DPI_LAB"):
                    live_dpi_transition(editor, helper,
                                        Path(os.environ["QUIVER_PROBE_DPI_LAB"]),
                                        geom, out)
        finally:
            if worker is not None and worker.poll() is None:
                worker.terminate()
                worker.wait(timeout=8)
            if editor.poll() is None:
                editor.terminate()
                editor.wait(timeout=8)


def independent_frames(emacs, helper, out):
    """Check real owned HWNDs and actual external focus during the frame smoke."""
    root = out / "frames"
    root.mkdir(exist_ok=True)
    env = dict(os.environ, QUIVER_PROBE_OUTPUT=str(root))
    report = root / "frame-smoke.log"
    with (root / "emacs.log").open("wb") as log:
        editor = subprocess.Popen(
            [str(emacs), "-Q", "-L", ".", "-l", "tests/quiver-frame-smoke.el"],
            env=env, stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        occluder = None
        try:
            def checkpoint():
                if editor.poll() is not None:
                    raise AssertionError("Emacs exited before native frame checkpoint")
                return json.loads((root / "frame-native-ready.json").read_text())

            records = wait_for(checkpoint, "Native frame checkpoint did not arrive", 75)
            assert len(records) == 2, "Expected two independent frame records"
            owners = [r["owner"] for r in records]
            overlays = [r["overlay"] for r in records]
            assert len(set(owners)) == len(set(overlays)) == 2

            def owned_group(record):
                owner, overlay = record["owner"], record["overlay"]
                if not user.IsWindowVisible(overlay):
                    return False
                assert user.GetWindow(overlay, 4) == owner, "Wrong native popup owner"
                assert not user.GetWindowLongW(overlay, -20) & 0x8, "Popup is topmost"
                above = user.GetWindow(owner, 3)  # GW_HWNDPREV
                for _ in range(256):
                    if above == overlay:
                        return True
                    if not above or user.GetWindow(above, 4) != owner:
                        return False
                    above = user.GetWindow(above, 3)
                return False

            wait_for(lambda: all(owned_group(r) for r in records),
                     "Visible frame overlays not in their native owner groups", 5)
            foreground = user.GetForegroundWindow()
            assert foreground in owners, "Neither fixture frame is foreground"
            for record in records:
                geom = dict(hwnd=record["owner"], clip=record["clip"])
                assert window_rect(record["overlay"]) == clip_rect(geom), (
                    "Native overlay does not match its own frame clip"
                )
            print("Win32 real foreground and background HWNDs, clips and stacking verified",
                  flush=True)

            left, top, right, bottom = physical_client(foreground)
            bounds = (left+10, top+10, min(left+190, right), min(top+100, bottom))
            occluder, cover = open_occluder(helper, bounds, root)
            user.SetForegroundWindow(cover)
            if user.GetForegroundWindow() != cover:
                mouse_click(bounds[0]+20, bounds[1]+20)
            wait_for(lambda: user.GetForegroundWindow() == cover,
                     "Could not focus independent Win32 client")
            wait_for(lambda: all(not user.IsWindowVisible(hwnd) for hwnd in overlays),
                     "External client retained an Emacs overlay")
            wait_for(lambda: (root / "frame-focus-lost.txt").read_text().strip() == "retired",
                     "External focus loss did not retire semantic owners")
            wait_for(lambda: all(not user.IsWindow(hwnd) for hwnd in overlays),
                     "Retired frame overlays were not destroyed")
            print("Win32 external focus retired both independent native owners", flush=True)

            user.SetForegroundWindow(foreground)
            if user.GetForegroundWindow() != foreground:
                x, y, right, bottom = window_rect(foreground)
                mouse_click((x+right)//2, y+12)
            wait_for(lambda: user.GetForegroundWindow() == foreground,
                     "Could not restore frame focus")
            occluder.terminate()
            occluder.wait(timeout=8)
            occluder = None
            assert editor.wait(timeout=35) == 0, "Native frame smoke failed"
            assert (root / "frame-smoke-passed.txt").read_text().strip() == "passed"
        finally:
            if occluder is not None and occluder.poll() is None:
                occluder.terminate()
                occluder.wait(timeout=8)
            if editor.poll() is None:
                editor.terminate()
                editor.wait(timeout=8)
            if report.exists():
                print(report.read_text(encoding="utf-8"), flush=True)


if __name__ == "__main__":
    emacs, helper, output = (Path(x).resolve() for x in sys.argv[1:])
    main(emacs, helper, output)
    independent_frames(emacs, helper, output)
