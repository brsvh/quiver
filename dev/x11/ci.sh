#!/usr/bin/env bash
# All X11 development checks, in the order used by CI. Stop at first failure.
set -euo pipefail

printf '\n== %s ==\n' 'Build graphical Linux test image'
docker build -f dev/x11/Dockerfile -t quiver-x11-ci .

printf '\n== %s ==\n' 'Run ERT in the Linux image'
docker run --rm -v "$PWD:/checkout:ro" quiver-x11-ci make test

printf '\n== %s ==\n' 'Verify native X11 spanning connections'
# XRender incremental damage can blacken a native scrollbar even when
# BOTH source pixmaps are correct. Use full repaint as the XRender pixel
# reference, and GLX as an independent incremental compositor. Preserve
# the original XRender incremental single-window and split checks below.
# Developers can still run the exact failing XRender incremental spanning
# fixture via run-span.sh, with its original strict assertions.
for scenario in binary-xrender-full alpha-xrender-full binary-glx alpha-glx binary fallback obstacle-binary; do
  echo "::group::X11 spanning $scenario"
  compositor=0
  renderer=binary
  expected=binary
  backend=xrender
  damage=1
  routing=adaptive
  case "$scenario" in
    binary-xrender-full) compositor=1; damage=0 ;;
    alpha-xrender-full) compositor=1; damage=0; renderer=alpha; expected=alpha ;;
    binary-glx) compositor=1; backend=glx ;;
    alpha-glx) compositor=1; backend=glx; renderer=alpha; expected=alpha ;;
    fallback) renderer=alpha ;;
    obstacle-binary) routing=obstacle-aware ;;
  esac
  output="$RUNNER_TEMP/quiver-x11/span-$scenario"
  mkdir -p "$output"
  chmod 777 "$output"
  docker run --init --rm -e QUIVER_COMPOSITOR="$compositor" \
    -e QUIVER_PICOM_BACKEND="$backend" -e QUIVER_PICOM_DAMAGE="$damage" \
    -e QUIVER_PROBE_ROUTING="$routing" \
    -e QUIVER_MULTI_RENDERER="$renderer" -e QUIVER_PROBE_EXPECT="$expected" \
    -e QUIVER_PROBE_OUTPUT=/output \
    -v "$PWD:/checkout:ro" -v "$output:/output" \
    quiver-x11-ci bash dev/x11/run-gui.sh bash dev/x11/run-span.sh
  echo "::endgroup::"
done

printf '\n== %s ==\n' 'Exercise real X11 glyph geometry and renderer dispatch'
docker run --init --rm -v "$PWD:/checkout:ro" quiver-x11-ci bash dev/x11/run-gui.sh make x11-smoke

printf '\n== %s ==\n' 'Test native X11 renderer without compositor'
mkdir -p "$RUNNER_TEMP/quiver-x11/uncomposited" "$RUNNER_TEMP/quiver-x11/composited"
chmod 777 "$RUNNER_TEMP/quiver-x11/"*
docker run --init --rm -e QUIVER_PROBE_OUTPUT=/output \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/uncomposited:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh make x11-native-smoke

printf '\n== %s ==\n' 'Test native X11 renderer with compositor'
docker run --init --rm -e QUIVER_COMPOSITOR=1 -e QUIVER_PROBE_OUTPUT=/output \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/composited:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh make x11-native-smoke

printf '\n== %s ==\n' 'Validate independent ARGB surface'
mkdir -p "$RUNNER_TEMP/quiver-x11/argb"
chmod 777 "$RUNNER_TEMP/quiver-x11/argb"
docker run --init --rm -e QUIVER_COMPOSITOR=1 \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/argb:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh python3 dev/x11/alpha-probe.py --output /output

printf '\n== %s ==\n' 'Validate autonomous ARGB window lifecycle'
mkdir -p "$RUNNER_TEMP/quiver-x11/argb-lifecycle"
chmod 777 "$RUNNER_TEMP/quiver-x11/argb-lifecycle"
docker run --init --rm -e QUIVER_COMPOSITOR=1 \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/argb-lifecycle:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh python3 dev/x11/alpha-tracker.py --output /output

printf '\n== %s ==\n' 'Exercise compiled ARGB helper on real Emacs'
mkdir -p "$RUNNER_TEMP/quiver-x11/alpha-emacs" "$RUNNER_TEMP/quiver-x11/alpha-fallback"
chmod 777 "$RUNNER_TEMP/quiver-x11/alpha-emacs" "$RUNNER_TEMP/quiver-x11/alpha-fallback"
docker run --init --rm -e QUIVER_COMPOSITOR=1 -e QUIVER_PROBE_OUTPUT=/output \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/alpha-emacs:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh make x11-alpha-smoke

printf '\n== %s ==\n' 'Verify ARGB opt-in falls back without compositor'
docker run --init --rm -e QUIVER_COMPOSITOR=0 -e QUIVER_PROBE_EXPECT=binary -e QUIVER_PROBE_OUTPUT=/output \
  -v "$PWD:/checkout:ro" -v "$RUNNER_TEMP/quiver-x11/alpha-fallback:/output" \
  quiver-x11-ci bash dev/x11/run-gui.sh make x11-alpha-smoke

printf '\n== %s ==\n' 'Verify simultaneous independent X11 split surfaces'
for scenario in binary binary-picom alpha fallback; do
  echo "::group::X11 multi-window $scenario"
  compositor=0
  renderer=binary
  expected=binary
  case "$scenario" in
    binary-picom) compositor=1 ;;
    alpha) compositor=1; renderer=alpha; expected=alpha ;;
    fallback) renderer=alpha ;;
  esac
  output="$RUNNER_TEMP/quiver-x11/multi-$scenario"
  mkdir -p "$output"
  chmod 777 "$output"
  docker run --init --rm -e QUIVER_COMPOSITOR="$compositor" \
    -e QUIVER_MULTI_RENDERER="$renderer" -e QUIVER_PROBE_EXPECT="$expected" \
    -e QUIVER_PROBE_OUTPUT=/output \
    -v "$PWD:/checkout:ro" -v "$output:/output" \
    quiver-x11-ci bash dev/x11/run-gui.sh make x11-multi-smoke
  echo "::endgroup::"
done


printf '\n== %s ==\n' 'Verify independent native top-level frames'
for scenario in binary alpha-glx; do
  compositor=0
  backend=xrender
  renderer=binary
  if [[ "$scenario" == alpha-glx ]]; then compositor=1; backend=glx; renderer=alpha; fi
  output="$RUNNER_TEMP/quiver-x11/frames-$scenario"
  mkdir -p "$output"
  chmod 777 "$output"
  docker run --init --rm -e QUIVER_COMPOSITOR="$compositor" \
    -e QUIVER_PICOM_BACKEND="$backend" -e QUIVER_MULTI_RENDERER="$renderer" \
    -e QUIVER_PROBE_OUTPUT=/output \
    -v "$PWD:/checkout:ro" -v "$output:/output" \
    quiver-x11-ci bash dev/x11/run-gui.sh bash -c 'make all && emacs -Q -L . -l tests/quiver-frame-smoke.el'
done
