# Linux graphical development

The Linux X11 backend uses Cairo to rasterize Quiver's shared Bézier paths
into a shaped native child window. The window belongs to the actual inner
Emacs X window, so it moves and stacks with its parent. A separate XCB
connection uses checked requests, without installing a process-global Xlib
error handler. X Shape 1.1 gives the window an empty input region.

The shape uses binary coverage and solid stroke color for nonzero opacity.
It deliberately does not rely on ARGB child-window compositing (which
does not blend the child's pixels with its parent's). It works without
a compositor; smoother per-pixel alpha is separate future work.
For 32-bit ARGB parents, the renderer also requests a full parent damage
notification on actual map/unmap transitions when Damage 1.1 and XFixes 2
are available. This addresses a Picom/Xvfb incremental-repaint artifact
without writing into the parent's drawable or changing compositor settings.
The native diagnostics report parent depth and repaint count.

## Docker desktop

From the checkout:

```sh
docker compose -f dev/x11/compose.yaml up --build -d
```

Open [http://localhost:6080/vnc.html?autoconnect=true&resize=scale](http://localhost:6080/vnc.html?autoconnect=true&resize=scale).
The lab explicitly compiles the X11 module before starting the demo.
Move point to a local binding in the Scheme fixture. The host checkout
is read-only; the lab copies source into its own workspace, excluding
compiled host artifacts. Recreate the container after changes:

```sh
docker compose -f dev/x11/compose.yaml up --build --force-recreate -d
```

Wait for the browser desktop to appear before issuing graphical commands.
The browser is connected to the same Linux X server, not a host XQuartz
display. The VNC service is passwordless but internal to the container,
and Compose publishes noVNC on host loopback only. Do not expose the port
or mount sensitive data. If Picom/noVNC shows black rectangles, start the
desktop without the compositor:

```sh
QUIVER_COMPOSITOR=0 docker compose -f dev/x11/compose.yaml up --force-recreate -d
```

Debian's packaged Emacs 30.1 is the default. The optional 31.1 build
(`QUIVER_EMACS_VERSION=31.1`) compiles the official source archive and
requires more time and disk space; it is not required for this backend.

## Automated checks

```sh
docker compose -f dev/x11/compose.yaml run --rm x11 make test
docker compose -f dev/x11/compose.yaml run --rm x11 bash dev/x11/run-gui.sh make x11-smoke
docker compose -f dev/x11/compose.yaml run --rm x11 bash dev/x11/run-gui.sh make x11-native-smoke
```

The geometry smoke test uses a fake surface with real X11 glyph geometry.
The native smoke test builds the module, maps its shaped child window,
checks input shape and actual physical clicks, verifies cached updates,
and hides and releases the surface. CI runs the native test with
and without Picom, checks screenshots, and publishes visual evidence.

## Local agents and inspection

```sh
docker compose -f dev/x11/compose.yaml exec x11 xdotool getactivewindow getwindowname
docker compose -f dev/x11/compose.yaml exec x11 scrot -o /tmp/quiver.png
docker compose -f dev/x11/compose.yaml cp x11:/tmp/quiver.png ./quiver-test.png
```

A local agent can edit the checkout, recreate the lab, capture screenshots,
and simulate input without changing the normal macOS Emacs installation.
Use M-x quiver-renderer-diagnostics for the X11 window ID and shape details.

## SVG experiment

The development-only SVG child-frame probe demonstrated that stock Emacs
non-focusable child frames still intercept physical mouse input. The SVG
image also rendered an opaque background in the Xvfb lab. It remains in
dev/x11 for reproduction but is not used by the installed package or
required in CI.

## Remaining work

Manually validate dense bindings, scrolling, frame movement, resizing,
splits, focus and font scaling on multiple Linux desktops. Investigate
smooth alpha blending without compromising native stacking and input.
PGTK/Wayland needs a separate Wayland compositor and backend; Windows needs
a Windows GUI environment. Neither is implemented by this X11 backend.
