#!/usr/bin/env bash
set -euo pipefail

# Copy the checkout rather than sharing native binaries or bytecode with
# the host. The mounted checkout is read-only and changes are picked up
# by restarting the container, not by writing back into the host.
test -f /checkout/quiver.el
rsync -rlt --delete \
    --exclude='.git' --exclude='*.elc' --exclude='*.eln' \
    --exclude='*.so' --exclude='*.dylib' --exclude='*.dll' \
    --exclude='quiver-x11-alpha-helper' \
    --exclude='.quiver-build.*' --exclude='quiver-autoloads.el' \
    --exclude='quiver-pkg.el' /checkout/ /work/quiver/
cd /work/quiver

if [[ "$1" != desktop ]]; then
    exec "$@"
fi

# Explicit development-only build; normal installed Quiver never compiles
# on startup. Stop on a build failure instead of silently showing highlights.
make all

pids=()
cleanup() {
    if ((${#pids[@]})); then kill "${pids[@]}" 2>/dev/null || true; fi
}
trap cleanup EXIT
trap 'exit 0' TERM INT

Xvfb "$DISPLAY" -screen 0 1440x1000x24 -nolisten tcp -ac \
    +extension Composite +extension RENDER &
pids+=("$!")
for ((i=0; i<100; i++)); do
    if xdpyinfo >/dev/null 2>&1; then break; fi
    sleep 0.1
done
xdpyinfo >/dev/null
openbox >/tmp/quiver-openbox.log 2>&1 &
pids+=("$!")

# XRender compositing is useful for future translucent X11 overlays.
# It is optional: the desktop and geometry tests also work without it.
if [[ "${QUIVER_COMPOSITOR:-1}" == 1 ]]; then
    picom --backend xrender --config /dev/null >/tmp/quiver-picom.log 2>&1 &
    pids+=("$!")
fi

# The VNC server listens only within this container. Compose publishes
# only the noVNC web endpoint, on the host's loopback interface.
x11vnc -display "$DISPLAY" -localhost -rfbport 5900 \
    -forever -shared -nopw -noxdamage -quiet >/tmp/quiver-vnc.log 2>&1 &
pids+=("$!")
websockify --web=/usr/share/novnc 0.0.0.0:6080 localhost:5900 &
web_pid=$!
pids+=("$web_pid")

extra=()
if [[ "${QUIVER_X11_ALPHA:-0}" == 1 ]]; then
    test -x quiver-x11-alpha-helper
    extra=(--eval '(setq quiver-x11-rendering (quote alpha))')
fi
emacs -Q -L . "${extra[@]}" -l examples/quiver-mock.el \
    --eval '(quiver-semantic-demo)' >/tmp/quiver-emacs.log 2>&1 &
pids+=("$!")
wait "$web_pid"
