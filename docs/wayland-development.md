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

The renderer requires a single outermost `EmacsFixed` in a uniquely titled
GtkWindow and verifies that the widget is mapped on Wayland. The search
stops at each `EmacsFixed` so nested child frames cannot interfere with
the parent, even when a completion popup stays hidden. No private Emacs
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
The additional compositor matrix runs the same installed renderer checks
under standalone Mutter (GNOME's compositor) and KWin (KDE's compositor)
with Debian's Emacs 30.1 PGTK and one unscaled output. Both pass the
full graphical suite. Additional CI jobs validate KWin at 150% and a
live Mutter 1x/2x monitor transition. This does not establish full
GNOME Shell or Plasma desktop compatibility. Ordinary non-fullscreen
frame resizing and broader focus transitions remain to be validated.
Quiver still rejects child frames as drawing targets and requires an
unambiguous parent widget.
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

## Mutter and KWin lab targets

The optional targets install Debian's standalone Mutter and KWin Wayland
compositors, using their nested X11 output backends. The actual client is
native Wayland: Xvfb is only the outer capture/input transport, Xwayland is
not enabled, and Emacs runs with `DISPLAY` unset and `GDK_BACKEND=wayland`.
Mutter uses Mesa software GL and a 1440x1000 dummy monitor; KWin uses the
QPainter software compositor with a single 1440x1000 output. Both have an
isolated D-Bus session and use the same strict fullscreen pixel, input,
redraw, split and frame lifecycle assertions as Weston.

```sh
docker build --target lab-mutter -f dev/wayland/Dockerfile -t quiver-wayland:mutter .
docker run --init --rm -v "$PWD:/checkout:ro" quiver-wayland:mutter smoke

docker build --target lab-kwin -f dev/wayland/Dockerfile -t quiver-wayland:kwin .
docker run --init --rm -v "$PWD:/checkout:ro" quiver-wayland:kwin smoke
```

For interactive browser testing, use `desktop` instead of `smoke` and add
`-p 127.0.0.1:6082:6080` for Mutter or `-p 127.0.0.1:6083:6080` for KWin
before the image name. Do not expose the local VNC frontend publicly.
CI records the installed compositor version, verifies a unique mapped
capture window at the required geometry, and uploads screenshots, startup
logs and client Wayland protocol traces for Mutter/KWin. The KWin lab
removes the Debian binary's unnecessary CAP_SYS_NICE file capability at
image build time so it can run without elevating Docker privileges.
Pointer tests inject absolute XTEST motion instead of XWarpPointer
(xdotool's absolute mousemove). Mutter 48.7 forwarded button events
but not the warp as Wayland pointer motion in the initial CI run.
The helper verifies the outer pointer position and the existing tests
require both baseline and overlay clicks to hit the same token.
Motion, press and release run in separate event-loop turns. These tests are nested-compositor integration checks, not
hardware-accelerated, GNOME Shell or Plasma session tests. The existing
Weston Emacs 30/31 and 1x/2x matrix remains unchanged in scope.

## Fractional scaling and mixed DPI

The additional scaling matrix exercises KWin's real 150% output with
GTK3's integer backing scale 2 and Mutter's two dummy monitors at 1x/2x.
The fractional run preserves the complete native GUI suite, including
physical input and lifecycle. Its independent Cairo reference checks
stroke coverage, interior alpha blending, unchanged background outside
a narrow resampling envelope and cleanup; integer output tests retain
their existing exact pixel assertions.

KWin's workspace may reset the initial command-line scale. The lab
seeds KWin 6.3's native output configuration store in a fresh private
XDG_CONFIG_HOME with a 150% scale for its single X11-0 output. It then
requires the reported logical dimensions and integer backing scale
before launching Emacs. This avoids the nested output-ID failure seen
with kscreen-doctor and does not override GTK's scale.

The mixed-DPI run moves the same fullscreen Emacs frame and live
manual drawing session from the left monitor to the right monitor and
back via Mutter's Super+Shift+Right/Left shortcuts. The test asserts
actual GTK scale changes, new paint callbacks and clip geometry without
manual refresh/rebinding after the move, plus visible arrow placement
and cleanup on the two physical outputs. It does not set GDK_SCALE.
PGTK sessions sample a cheap native geometry key while bound; a scale,
allocation, mapping or native invalidation change queues the normal
Lisp refresh. GTK still rejects outdated geometry rather than painting
it at the new scale, and the watcher is cancelled when the session clears.
Other backends do not start the watcher.

```sh
docker build --target lab-kwin -f dev/wayland/Dockerfile -t quiver-wayland:kwin .
docker run --init --rm -e QUIVER_WAYLAND_SCALE=1.5 \
  -v "$PWD:/checkout:ro" quiver-wayland:kwin smoke

docker build --target lab-mutter -f dev/wayland/Dockerfile -t quiver-wayland:mutter .
docker run --init --rm -v "$PWD:/checkout:ro" quiver-wayland:mutter mixed
```

Both scaling cases passed CI. Mixed fractional scales on two monitors,
physical GPU/display hardware and non-fullscreen frame moves are not
covered by this matrix.

## Native failure recovery

The full PGTK smoke suite also detaches the real native widget binding
during an active semantic session. It requires temporary fallback
highlights, automatic reattachment and repaint, cleanup of temporary
highlights, and preservation of the accepted result without another
provider request. This passes on Weston with Emacs 30.1 and 31.1 at
integer scales 1 and 2, Mutter at 1x, and KWin at 1x and 150%.
The tests cover recoverable binding and operation errors, not crashes
that terminate the Emacs process.

### Startup diagnostics

If the browser cannot connect, inspect the container instead of repeatedly
refreshing the page:

```sh
docker compose -f dev/wayland/compose.yaml ps -a
docker compose -f dev/wayland/compose.yaml logs --tail=100 wayland
```

A successful startup logs `Native Wayland socket ready`, the selected
compositor's `outer capture window ready` and, in desktop mode,
`noVNC HTTP frontend ready on port 6080`.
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

## Independent split drawing

The native PGTK module now exposes opaque per-drawing handles. Each handle
owns its own weak reference to EmacsFixed, GTK signal connections, clip,
curve cache, geometry invalidation generation and paint counters. Multiple
handlers may draw into the same widget, but each uses a separate saved,
clipped Cairo context. No new window, input region, backing-store write,
or compositor-specific protocol is introduced. Clearing one handle leaves
the other handles attached. A retired handle's GTK cleanup is deferred to
the GUI main context if it is reclaimed by Lisp GC without explicit clear.
Rebuild with `M-x quiver-build-native` and restart Emacs after upgrading
from the singleton module ABI.

The existing single-output test now includes two simultaneously drawn
splits with independent style and scroll changes, physical clicks through
both surfaces, per-clip Cairo reference checks, targeted detachment and
final cleanup. It runs in the same Weston, Mutter, KWin and real 150%
output environments as the existing integration test. Full CI is required
to validate the new simultaneous path. Public multi-window activation is
not enabled yet.
