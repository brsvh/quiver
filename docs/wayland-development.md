# Native Wayland / PGTK development

Quiver's native Wayland backend draws in the GTK paint lifecycle rather than
using a global Wayland overlay or requiring a patched Emacs. The lab
builds the same optional module as an installed package.

## Approach

In [Emacs 30.1](https://github.com/emacs-mirror/emacs/blob/emacs-30.1/src/pgtkterm.c)
and [31.1](https://github.com/emacs-mirror/emacs/blob/emacs-31.1/src/pgtkterm.c),
the PGTK draw handler paints its current backing surface into GTK's
Cairo context and returns FALSE. Both use the `EmacsFixed` widget
([30.1 widget implementation](https://github.com/emacs-mirror/emacs/blob/emacs-30.1/src/emacsgtkfixed.c)).
The [GTK3 draw signal](https://docs.gtk.org/gtk3/signal.Widget.draw.html)
permits a connected-after handler to draw into that context.

The renderer locates exactly one mapped `EmacsFixed` in a uniquely titled
GtkWindow, and verifies its GDK display is Wayland. No private Emacs
symbols, widget struct layouts, or compositor-specific extensions are
used. It draws shared Quiver cubic geometry with Cairo OVER blending
inside the clip. It does not create a native input surface at all.
GTK handles damage and redisplay. The hook is disconnected on clear or
widget destruction; resize/unmap invalidates the last geometry.
The runtime GType name and title lookup are still integration
assumptions, not an official Emacs extension interface. Fail closed
if those assumptions don't hold.

## Browser lab

```sh
docker compose -f dev/wayland/compose.yaml up --build -d
```

Open [http://localhost:6081/vnc.html?autoconnect=true&resize=scale](http://localhost:6081/vnc.html?autoconnect=true&resize=scale).
The Debian 13 image uses Emacs 30.1 PGTK and Weston 14, nested into
an outer Xvfb display solely for noVNC access, screenshots and physical
mouse input. The outer display has no window manager. Weston's normal X11
output window fills the dedicated capture screen, without requesting the
blocking X11 fullscreen handshake. Only the native Wayland Emacs client
requests fullscreen inside the kiosk compositor. Weston runs its software renderer and kiosk shell with no
Xwayland. Emacs is started with GDK_BACKEND=wayland and DISPLAY unset.
The module additionally rejects a non-Wayland GDK display.

The lab compiles the module through the normal build script and opens the
existing semantic demo, using the default installed renderer registry. Move point over a definition or
reference. The X11 lab can stay open on port 6080. The Wayland lab uses
6081 and a read-only checkout. Never expose the passwordless local
development desktop publicly.

## Automated integration checks

```sh
docker compose -f dev/wayland/compose.yaml run --rm wayland smoke
```

The graphical smoke test requires a genuine native Wayland PGTK frame,
verifies the GTK draw-after callback is invoked, verifies identical
geometry skips an update, redraws the frame, clicks the same token
before and after rendering, and checks real screenshots against
Cairo source-over blending at 65% opacity. Fullscreen kiosk geometry
is asserted before measuring pixels. The test clears the overlay and
checks both the screenshot and native binding for cleanup.

## Acceptance and next steps

The development implementation passed CI on Emacs 30.1 and 31.1 at
scales 1 and 2: Cairo pixels, physical input, scrolling, split resizing,
window deletion, buffer replacement, frame rebinding, hide/show, frame
deletion and independent GTK widget destruction. The installed integration
uses the same native drawing code, and the graphical test additionally
checks lazy module loading, the default registry and semantic auto mode.
Other compositors (GNOME/Mutter, KDE/KWin), ordinary non-fullscreen frame
resizing, focus transitions and fractional scaling remain to be validated.
Child frames and ambiguous GTK widget hierarchies are deliberately rejected.
No compiler runs automatically during installation or activation.

To reproduce the scale-2 and Emacs 31.1 tests locally:

```sh
docker compose -f dev/wayland/compose.yaml run --rm -e QUIVER_WAYLAND_SCALE=2 wayland smoke
docker build --target lab31 -f dev/wayland/Dockerfile -t quiver-wayland:31.1 .
docker run --init --rm -e QUIVER_WAYLAND_SCALE=2 -v "$PWD:/checkout:ro" quiver-wayland:31.1 smoke
```

Weston uses the same logical 1440x1000 output in each case. At scale 2,
Xvfb captures 2880x2000 physical pixels; the test asserts GTK's reported
scale, scales physical pointer coordinates and compares Cairo pixels
using the corresponding device scale. No GDK scale override is used.
The Emacs 31.1 image uses the checksum-pinned official GNU release
built with PGTK and dynamic modules. The default local image remains
the Debian Emacs 30.1 package.

### Startup diagnostics

If the browser cannot connect, inspect the container instead of repeatedly
refreshing the page:

```sh
docker compose -f dev/wayland/compose.yaml ps -a
docker compose -f dev/wayland/compose.yaml logs --tail=100 wayland
```

A successful startup logs `Native Wayland socket ready`, `Weston outer
capture window ready` and `noVNC HTTP frontend ready on port 6080`.
After changing startup scripts, rebuild and recreate the container.
The existing package-install layer is reused when only startup code changes.
The first two CI attempts stalled in Weston initialization before the Wayland
socket was usable, even with Openbox. Weston 14.0.2's X11 backend waits for
both MapNotify and ConfigureNotify in its fullscreen branch; the ordinary
screen-sized window bypasses that blocking path. See [the versioned source](https://github.com/microsoft/weston-mirror/blob/14.0.2/libweston/backend-x11/x11.c).
The revised startup and VNC handshake are covered by graphical CI.

Compose now runs the startup script directly from the read-only checkout.
For startup-only changes, reuse the built image:

```sh
docker compose -f dev/wayland/compose.yaml up --no-build --force-recreate -d
docker compose -f dev/wayland/compose.yaml logs -f wayland
```

The CI browser startup check also exercises the published HTTP port and the
internal VNC handshake separately from the Emacs rendering test.

The outer X11 VNC process is launched with `WAYLAND_DISPLAY` and
`WAYLAND_SOCKET` unset and `XDG_SESSION_TYPE=x11`: x11vnc 0.9.17
otherwise exits on the inherited Wayland environment despite an explicit
X display (reproduced independently with Xvfb). Startup now verifies the
RFB greeting on IPv4 loopback before starting websockify, checks the HTTP
endpoint, and monitors VNC alongside Weston and Emacs. A successful browser
startup logs `VNC RFB handshake ready on 127.0.0.1:5900` before HTTP readiness.
