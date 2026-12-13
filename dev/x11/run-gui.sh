#!/usr/bin/env bash
# Fresh, bounded X11 environment for one-shot tests, not the interactive lab.
set -euo pipefail
export DISPLAY=:98
unset XAUTHORITY
tmp=$(mktemp -d)
# The disposable -ac server needs no cookie. Python Xlib still expects a file.
export XAUTHORITY="$tmp/Xauthority"
touch "$XAUTHORITY"
pids=()
cleanup() {
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
Xvfb "$DISPLAY" -screen 0 1440x1000x24 -nolisten tcp -ac \
    +extension Composite +extension RENDER >"$tmp/xvfb.log" 2>&1 &
pids+=("$!")
for ((i=0; i<100; i++)); do
    if xdpyinfo >/dev/null 2>&1; then break; fi
    sleep 0.1
done
if ! xdpyinfo >/dev/null 2>&1; then cat "$tmp/xvfb.log"; exit 1; fi
openbox >"$tmp/openbox.log" 2>&1 &
pids+=("$!")
for ((i=0; i<50; i++)); do
    if xprop -root _NET_SUPPORTING_WM_CHECK | grep -q 'window id'; then break; fi
    sleep 0.1
done
if [[ "${QUIVER_COMPOSITOR:-0}" == 1 ]]; then
    # Select the compositor's rendering strategy explicitly. The default
    # remains XRender with incremental damage for the original regressions.
    # The spanning suite also uses XRender's full-repaint reference and
    # GLX incremental composition; neither changes Quiver's rasterizer.
    backend=${QUIVER_PICOM_BACKEND:-xrender}
    damage=${QUIVER_PICOM_DAMAGE:-1}
    case "$backend" in
        xrender|glx) ;;
        *) echo "Unknown Picom backend: $backend" >&2; exit 2 ;;
    esac
    case "$damage" in
        1) damage_arg=--use-damage ;;
        0) damage_arg=--no-use-damage ;;
        *) echo "QUIVER_PICOM_DAMAGE must be 0 or 1" >&2; exit 2 ;;
    esac
    echo "Picom $(picom --version): backend=$backend incremental-damage=$damage"
    LIBGL_ALWAYS_SOFTWARE=1 picom --backend "$backend" "$damage_arg" \
        --config /dev/null >"$tmp/picom.log" 2>&1 &
    pids+=("$!")
    sleep 1
    if ! kill -0 "${pids[-1]}" 2>/dev/null; then
        cat "$tmp/picom.log"; exit 1
    fi
fi
echo "X11 display ready: $DISPLAY"
timeout --kill-after=5s 60s "$@"
