#!/usr/bin/env bash
# Xvfb is the outer capture/input transport only. Emacs never sees DISPLAY.
set -euo pipefail
export QUIVER_WAYLAND_COMPOSITOR=${QUIVER_WAYLAND_COMPOSITOR:-weston}
compositor=$QUIVER_WAYLAND_COMPOSITOR
case "$compositor" in
    weston|mutter|kwin) ;;
    *) echo 'QUIVER_WAYLAND_COMPOSITOR must be weston, mutter or kwin' >&2; exit 2 ;;
esac
# Mutter and KWin need a session bus. Use one isolated bus for the
# compositor and its Emacs client; preserve Weston's existing startup.
session=(dbus-run-session --)
if [[ "$compositor" != weston ]]; then
    if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} ]]; then
        exec dbus-run-session -- bash "$0" "$@"
    fi
    session=()
fi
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
if [[ "$mode" != desktop && "$mode" != smoke && "$mode" != mixed ]]; then
    echo 'Usage: desktop | smoke | mixed' >&2
    exit 2
fi
# Output scale is distinct from GTK3's integer backing-buffer scale.
# Keep logical geometry fixed for the single-output tests.
export QUIVER_WAYLAND_SCALE=${QUIVER_WAYLAND_SCALE:-1}
case "$compositor:$QUIVER_WAYLAND_SCALE" in
    weston:1|weston:2|mutter:1|kwin:1|kwin:1.5) ;;
    *) echo 'Unsupported compositor/output scale combination' >&2; exit 2 ;;
esac
monitor_count=1
monitor_scales=1
case "$QUIVER_WAYLAND_SCALE" in
    1) physical_width=1440; physical_height=1000 ;;
    1.5) physical_width=2160; physical_height=1500 ;;
    2) physical_width=2880; physical_height=2000 ;;
esac
if [[ "$mode" == mixed ]]; then
    if [[ "$compositor" != mutter || "$QUIVER_WAYLAND_SCALE" != 1 ]]; then
        echo 'Mixed-DPI mode requires the Mutter target' >&2
        exit 2
    fi
    # Two 1440x1000 physical monitors, one at 1x and one at 2x.
    # Mutter's dummy backend uses physical layout when the experimental
    # scale-monitor-framebuffer feature is disabled (the isolated default).
    monitor_count=2
    monitor_scales=1,2
    physical_width=2880
fi
export DISPLAY=:97 QUIVER_CAPTURE_DISPLAY=:97
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d /tmp/quiver-wayland.XXXXXX)
chmod 700 "$XDG_RUNTIME_DIR"
export WAYLAND_DISPLAY=wayland-quiver
pids=()
compositor_log="/tmp/quiver-$compositor.log"
cleanup() {
    if [[ -n ${QUIVER_PROBE_OUTPUT:-} && -w $QUIVER_PROBE_OUTPUT ]]; then
        for log in "$compositor_log" /tmp/quiver-xvfb.log /tmp/quiver-wayland-info.log /tmp/quiver-emacs.log /tmp/quiver-span-emacs.log /tmp/quiver-frame-emacs.log; do
            if [[ -f "$log" ]]; then cp "$log" "$QUIVER_PROBE_OUTPUT/" || true; fi
        done
        if [[ "$compositor" == kwin && "$QUIVER_WAYLAND_SCALE" == 1.5 &&
              -f "${XDG_CONFIG_HOME:-}/kwinoutputconfig.json" ]]; then
            cp "$XDG_CONFIG_HOME/kwinoutputconfig.json" "$QUIVER_PROBE_OUTPUT/" || true
        fi
    fi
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

# The dedicated outer Xvfb screen has no window manager. Start only
# the requested compositor, with its own Wayland socket and no Xwayland.
# Weston uses its normal screen-sized output (no fullscreen handshake).
# Mutter uses Mesa software GL; KWin can use its X11 SHM QPainter path.
case "$compositor" in
    weston)
        env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET weston --backend=x11 --renderer=pixman \
            --shell=kiosk-shell.so --no-config --idle-time=0 \
            --width=1440 --height=1000 --scale="$QUIVER_WAYLAND_SCALE" --socket="$WAYLAND_DISPLAY" \
            --log="$compositor_log" &
        ;;
    mutter)
        dpkg-query -W mutter
        env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET GDK_BACKEND=x11 \
            LIBGL_ALWAYS_SOFTWARE=1 GSETTINGS_BACKEND=memory \
            MUTTER_DEBUG_NUM_DUMMY_MONITORS="$monitor_count" MUTTER_DEBUG_DUMMY_MONITOR_SCALES="$monitor_scales" \
            MUTTER_DEBUG_DUMMY_MODE_SPECS=1440x1000 \
            mutter --wayland --nested --no-x11 --wayland-display="$WAYLAND_DISPLAY" \
            >"$compositor_log" 2>&1 &
        ;;
    kwin)
        dpkg-query -W kwin-wayland
        if [[ "$QUIVER_WAYLAND_SCALE" == 1.5 ]]; then
            # KWin 6.3 generates a workspace configuration that otherwise
            # overwrites the nested backend's --scale. Seed its native
            # configuration store for the one known X11-0 output.
            # This is a fresh, private config directory, not a user profile.
            export XDG_CONFIG_HOME="$XDG_RUNTIME_DIR/config"
            mkdir -p "$XDG_CONFIG_HOME"
            cp dev/wayland/kwin-fractional.json "$XDG_CONFIG_HOME/kwinoutputconfig.json"
        fi
        env -u WAYLAND_DISPLAY -u WAYLAND_SOCKET KWIN_COMPOSE=Q XCURSOR_THEME=breeze_cursors \
            kwin_wayland --x11-display "$DISPLAY" --socket "$WAYLAND_DISPLAY" \
            --width 1440 --height 1000 --scale "$QUIVER_WAYLAND_SCALE" --output-count 1 \
            >"$compositor_log" 2>&1 &
        ;;
esac
compositor_pid=$!
pids+=("$compositor_pid")
wayland_ready() {
    [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] &&
        timeout 2s env -u DISPLAY wayland-info >/tmp/quiver-wayland-info.log 2>&1 &&
        grep -q xdg_wm_base /tmp/quiver-wayland-info.log &&
        grep -q wl_output /tmp/quiver-wayland-info.log
}
deadline=$((SECONDS + 45))
while ((SECONDS < deadline)); do
    if wayland_ready; then break; fi
    if ! kill -0 "$compositor_pid" 2>/dev/null; then cat "$compositor_log"; exit 1; fi
    sleep .1
done
if ! wayland_ready; then
    echo "$compositor did not expose a usable Wayland display" >&2
    for log in /tmp/quiver-xvfb.log "$compositor_log" /tmp/quiver-wayland-info.log; do
        if [[ -f "$log" ]]; then
            echo "=== $log ==="
            cat "$log"
        fi
    done
    exit 1
fi
echo "Native Wayland socket ready: $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ($compositor)"

if [[ "$compositor" == kwin && "$QUIVER_WAYLAND_SCALE" == 1.5 ]]; then
    # Verify that KWin applied the native output configuration. Neither
    # the client nor GTK is given a scale override.
    deadline=$((SECONDS + 15))
    while ((SECONDS < deadline)); do
        if wayland_ready &&
           grep -Eq 'logical_width: 1440, logical_height: 1000' /tmp/quiver-wayland-info.log &&
           grep -Eq 'x: 0, y: 0, scale: 2,' /tmp/quiver-wayland-info.log; then
            break
        fi
        sleep .1
    done
    if ! wayland_ready ||
       ! grep -Eq 'logical_width: 1440, logical_height: 1000' /tmp/quiver-wayland-info.log ||
       ! grep -Eq 'x: 0, y: 0, scale: 2,' /tmp/quiver-wayland-info.log; then
        echo 'KWin did not configure the expected real 150% output' >&2
        cat "$compositor_log" "$XDG_CONFIG_HOME/kwinoutputconfig.json" /tmp/quiver-wayland-info.log
        exit 1
    fi
    echo 'Verified KWin logical 1440x1000, physical 2160x1500, wl_output scale 2'
fi

# The pixel verifier assumes that the compositor's outer capture window
# fills the Xvfb output. Require a unique, viewable, borderless root
# child with the exact expected geometry before starting Emacs. There
# are no other GUI applications on this dedicated X display yet.
capture_geometry_matches() {
    local info=$1
    grep -Eq 'Absolute upper-left X:[[:space:]]+0$' <<< "$info" &&
    grep -Eq 'Absolute upper-left Y:[[:space:]]+0$' <<< "$info" &&
    grep -Eq "Width:[[:space:]]+${physical_width}$" <<< "$info" &&
    grep -Eq "Height:[[:space:]]+${physical_height}$" <<< "$info" &&
    grep -Eq 'Border width:[[:space:]]+0$' <<< "$info" &&
    grep -Eq 'Map State:[[:space:]]+IsViewable$' <<< "$info" &&
    grep -Eq 'Class:[[:space:]]+InputOutput$' <<< "$info"
}
capture_window() {
    local candidate info
    local -a matches=()
    # Preserve the known Weston class lookup. Other compositors need not
    # expose the same X11 title/class; geometry is checked for every one.
    while read -r candidate; do
        [[ -n "$candidate" ]] || continue
        info=$(xwininfo -id "$candidate" 2>/dev/null) || continue
        if capture_geometry_matches "$info"; then matches+=("$candidate"); fi
    done < <(
        if [[ "$compositor" == weston ]]; then
            xdotool search --onlyvisible --class '^Weston Compositor$' 2>/dev/null || true
        else
            xwininfo -root -children | awk '/^[[:space:]]+0x[0-9a-fA-F]+[[:space:]]/ {print $1}'
        fi
    )
    if (( ${#matches[@]} == 1 )); then printf '%s\n' "${matches[0]}"; fi
}
outer_window=""
for ((i=0;i<100;i++)); do
    outer_window=$(capture_window)
    if [[ -n "$outer_window" ]]; then break; fi
    if ! kill -0 "$compositor_pid" 2>/dev/null; then cat "$compositor_log"; exit 1; fi
    sleep .1
done
if [[ -z "$outer_window" ]]; then
    echo "No unique mapped $compositor output matching the dedicated capture screen" >&2
    xwininfo -root -tree
    cat "$compositor_log"
    exit 1
fi
xwininfo -id "$outer_window"
timeout 5s xdotool windowfocus --sync "$outer_window"
export QUIVER_CAPTURE_WINDOW="$outer_window"
echo "$compositor outer capture window ready: $outer_window"

if [[ "$mode" == smoke || "$mode" == mixed ]]; then
    test_file=tests/quiver-pgtk-native-smoke.el
    if [[ "$mode" == mixed ]]; then
        test_file=tests/quiver-pgtk-mixed-smoke.el
        # Place the outer pointer on the first monitor before Emacs maps.
        python3 tests/quiver-pgtk-pointer.py 1300 900
    fi
    # Retain protocol-level evidence for the new compositors, including
    # pointer enter/motion/button events before the first native draw.
    # Keep the normal CI log readable; the complete trace is an artifact.
    trace=()
    if [[ "$compositor" != weston ]]; then trace=(WAYLAND_DEBUG=client); fi
    run_probe() {
        local file=$1 log=$2 status=0
        timeout --kill-after=5s 120s env -u DISPLAY GDK_BACKEND=wayland "${trace[@]}" \
            "${session[@]}" emacs -Q --fullscreen -L . \
            -l "$file" >"$log" 2>&1 || status=$?
        grep -vE '^\[[[:space:]0-9.]+\]' "$log" || true
        if (( status != 0 )); then
            cat "$compositor_log"
            if [[ "$compositor" != weston ]]; then
                echo '=== Wayland pointer and keyboard focus events ==='
                grep -E 'wl_pointer[@#][0-9]+\.(enter|leave|motion|button)|wl_keyboard[@#][0-9]+\.(enter|leave)' \
                    "$log" | tail -n 60 || true
            fi
        fi
        return "$status"
    }
    if [[ "$mode" == smoke ]]; then
        # Run new native spanning regressions first, in their own Emacs
        # process. Preserve the original complete integration afterwards.
        span_output="${QUIVER_PROBE_OUTPUT:-$(mktemp -d)}/spanning"
        mkdir -p "$span_output"
        QUIVER_PROBE_OUTPUT="$span_output" run_probe \
            tests/quiver-pgtk-span-smoke.el /tmp/quiver-span-emacs.log
        frame_output="${QUIVER_PROBE_OUTPUT:-$(mktemp -d)}/frames"
        mkdir -p "$frame_output"
        QUIVER_PROBE_OUTPUT="$frame_output" run_probe \
            tests/quiver-frame-smoke.el /tmp/quiver-frame-emacs.log
    fi
    run_probe "$test_file" /tmp/quiver-emacs.log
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
env -u DISPLAY GDK_BACKEND=wayland "${session[@]}" \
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
    if ! kill -0 "$web_pid" "$compositor_pid" "$emacs_pid" "$vnc_pid" 2>/dev/null; then
        cat "$compositor_log" /tmp/quiver-emacs.log /tmp/quiver-vnc.log
        exit 1
    fi
    sleep .1
done
python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:6080/vnc.html", timeout=2).close()'
if wait -n "$web_pid" "$compositor_pid" "$emacs_pid" "$vnc_pid"; then
    echo "A graphical lab process exited" >&2
else
    echo "A graphical lab process failed" >&2
fi
cat "$compositor_log" /tmp/quiver-emacs.log /tmp/quiver-vnc.log
exit 1
