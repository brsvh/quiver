#!/usr/bin/env bash
# Xvfb is the outer capture/input transport only. Emacs never sees DISPLAY.
set -euo pipefail
test -f /checkout/quiver.el
rsync -rlt --delete \
    --exclude='.git' --exclude='*.elc' --exclude='*.eln' \
    --exclude='*.so' --exclude='*.dylib' --exclude='*.dll' \
    --exclude='quiver-x11-alpha-helper' --exclude='.quiver-build.*' \
    --exclude='quiver-autoloads.el' --exclude='quiver-pkg.el' \
    /checkout/ /work/quiver/
cd /work/quiver

bash build.sh
mode=${1:-desktop}
if [[ "$mode" != desktop && "$mode" != smoke ]]; then
    echo 'Usage: desktop | smoke' >&2
    exit 2
fi
# Keep logical output geometry fixed; Weston multiplies it by output scale.
# The outer Xvfb screen and xdotool use physical pixels.
export QUIVER_WAYLAND_SCALE=${QUIVER_WAYLAND_SCALE:-1}
case "$QUIVER_WAYLAND_SCALE" in
    1|2) ;;
    *) echo 'QUIVER_WAYLAND_SCALE must be 1 or 2' >&2; exit 2 ;;
esac
physical_width=$((1440 * QUIVER_WAYLAND_SCALE))
physical_height=$((1000 * QUIVER_WAYLAND_SCALE))
export DISPLAY=:97 QUIVER_CAPTURE_DISPLAY=:97
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d /tmp/quiver-wayland.XXXXXX)
chmod 700 "$XDG_RUNTIME_DIR"
export WAYLAND_DISPLAY=wayland-quiver
pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    rm -rf "$XDG_RUNTIME_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

Xvfb "$DISPLAY" -screen 0 "${physical_width}x${physical_height}x24" -nolisten tcp -ac >/tmp/quiver-xvfb.log 2>&1 &
pids+=("$!")
for ((i=0;i<100;i++)); do
    if xdpyinfo >/dev/null 2>&1; then break; fi
    sleep .1
done
xdpyinfo >/dev/null

# The dedicated outer Xvfb screen has no window manager. Weston's normal
# X11 output window is created at (0,0) with no border. Avoid its blocking
# fullscreen map/configure handshake; only the Wayland client below
# requests fullscreen.
env -u WAYLAND_DISPLAY weston --backend=x11 --renderer=pixman \
    --shell=kiosk-shell.so --no-config --idle-time=0 \
    --width=1440 --height=1000 --scale="$QUIVER_WAYLAND_SCALE" --socket="$WAYLAND_DISPLAY" \
    --log=/tmp/quiver-weston.log &
weston_pid=$!
pids+=("$weston_pid")
wayland_ready() {
    [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] &&
        timeout 2s env -u DISPLAY wayland-info >/tmp/quiver-wayland-info.log 2>&1
}
deadline=$((SECONDS + 20))
while ((SECONDS < deadline)); do
    if wayland_ready; then break; fi
    if ! kill -0 "$weston_pid" 2>/dev/null; then cat /tmp/quiver-weston.log; exit 1; fi
    sleep .1
done
if ! wayland_ready; then
    echo "Weston did not expose a usable Wayland display" >&2
    for log in /tmp/quiver-xvfb.log /tmp/quiver-weston.log /tmp/quiver-wayland-info.log; do
        if [[ -f "$log" ]]; then
            echo "=== $log ==="
            cat "$log"
        fi
    done
    exit 1
fi
echo "Native Wayland socket ready: $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"

# Verify the capture/input transport really covers the output.
outer_window=""
for ((i=0;i<50;i++)); do
    outer_window=$(xdotool search --onlyvisible --class '^Weston Compositor$' 2>/dev/null | head -n1 || true)
    if [[ -n "$outer_window" ]]; then break; fi
    sleep .1
done
if [[ -z "$outer_window" ]]; then
    echo "No mapped Weston output window" >&2
    xwininfo -root -tree
    exit 1
fi
geometry=$(xwininfo -id "$outer_window")
printf '%s\n' "$geometry"
if ! grep -Eq 'Absolute upper-left X:[[:space:]]+0$' <<< "$geometry" ||
   ! grep -Eq 'Absolute upper-left Y:[[:space:]]+0$' <<< "$geometry" ||
   ! grep -Eq "Width:[[:space:]]+${physical_width}$" <<< "$geometry" ||
   ! grep -Eq "Height:[[:space:]]+${physical_height}$" <<< "$geometry"; then
    echo "Weston output does not match the dedicated capture screen" >&2
    exit 1
fi
timeout 5s xdotool windowfocus --sync "$outer_window"
echo "Weston outer capture window ready: $outer_window"

if [[ "$mode" == smoke ]]; then
    if ! timeout --kill-after=5s 120s env -u DISPLAY GDK_BACKEND=wayland \
        dbus-run-session -- emacs -Q --fullscreen -L . \
        -l tests/quiver-pgtk-native-smoke.el; then
        cat /tmp/quiver-weston.log
        exit 1
    fi
    exit 0
fi

# The passwordless VNC socket is confined to the container; only its
# browser endpoint is published on host loopback by Compose.
# x11vnc 0.9.17 refuses a Wayland session based on the environment,
# even with an explicit X display. It captures the OUTER Xvfb only.
env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET XDG_SESSION_TYPE=x11 \
    x11vnc -display "$DISPLAY" -localhost -rfbport 5900 \
    -forever -shared -nopw -noxdamage >/tmp/quiver-vnc.log 2>&1 &
vnc_pid=$!
pids+=("$vnc_pid")
vnc_ready() {
    python3 - <<'PY'
import socket
try:
    with socket.create_connection(("127.0.0.1", 5900), timeout=1) as conn:
        with conn.makefile("rb") as stream:
            ready = stream.read(12).startswith(b"RFB ")
except OSError:
    ready = False
raise SystemExit(0 if ready else 1)
PY
}
deadline=$((SECONDS + 15))
until vnc_ready; do
    if ! kill -0 "$vnc_pid" 2>/dev/null || ((SECONDS >= deadline)); then
        echo "x11vnc failed its RFB handshake" >&2
        cat /tmp/quiver-vnc.log
        exit 1
    fi
    sleep .1
done
echo "VNC RFB handshake ready on 127.0.0.1:5900"
websockify --web=/usr/share/novnc 0.0.0.0:6080 127.0.0.1:5900 &
web_pid=$!
pids+=("$web_pid")
env -u DISPLAY GDK_BACKEND=wayland dbus-run-session -- \
    emacs -Q --fullscreen -L . \
    -l examples/quiver-mock.el --eval '(quiver-semantic-demo)' \
    >/tmp/quiver-emacs.log 2>&1 &
pids+=("$!")
emacs_pid=$!
# Report readiness only after the HTTP frontend responds.
for ((i=0;i<100;i++)); do
    if python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:6080/vnc.html", timeout=1).close()' 2>/dev/null; then
        echo "noVNC HTTP frontend ready on port 6080"
        break
    fi
    if ! kill -0 "$web_pid" "$weston_pid" "$emacs_pid" "$vnc_pid" 2>/dev/null; then
        cat /tmp/quiver-weston.log /tmp/quiver-emacs.log /tmp/quiver-vnc.log
        exit 1
    fi
    sleep .1
done
python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:6080/vnc.html", timeout=2).close()'
if wait -n "$web_pid" "$weston_pid" "$emacs_pid" "$vnc_pid"; then
    echo "A graphical lab process exited" >&2
else
    echo "A graphical lab process failed" >&2
fi
cat /tmp/quiver-weston.log /tmp/quiver-emacs.log /tmp/quiver-vnc.log
exit 1
