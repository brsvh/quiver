#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/../.."
app=$(cd "$1" && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
exec > >(tee "$out/lab.log") 2>&1
emacs="$app/Contents/MacOS/Emacs"
test -x "$emacs"
"$emacs" --version
header=$(find "$app/Contents" -name emacs-module.h -print -quit)
if [[ -z "$header" ]]; then
    # The separate headless setup-emacs installation supplies the ABI header
    # when the graphical distribution omits it. Match the major version.
    gui_major=$("$emacs" -Q --batch --eval '(princ emacs-major-version)')
    headless_major=$(emacs -Q --batch --eval '(princ emacs-major-version)')
    [[ "$gui_major" == "$headless_major" ]]
    headless_dir=$(emacs -Q --batch --eval '(princ invocation-directory)')
    for dir in "$headless_dir/../include" "$headless_dir/../../include" "$HOME/.nix-profile/include"; do
        if [[ -f "$dir/emacs-module.h" ]]; then header="$dir/emacs-module.h"; break; fi
    done
fi
if [[ -z "$header" ]]; then
    echo "No matching emacs-module.h; install the module headers or supply EMACS_INCLUDE." >&2
    test -f "${EMACS_INCLUDE:-/nonexistent}/emacs-module.h"
    header="$EMACS_INCLUDE/emacs-module.h"
fi
make all EMACS="$emacs" EMACS_INCLUDE="$(dirname "$header")"
# Dependencies are not evidence: keep them out of the artifact even on
# failure, and clean up on either exit path.
scratch=$(mktemp -d "${TMPDIR:-/tmp}/quiver-ns.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
python3 -m venv "$scratch/venv"
"$scratch/venv/bin/python" -m pip install --disable-pip-version-check 'Pillow==12.0.0'
xcrun swiftc dev/macos/window-list.swift -o "$scratch/window-list"
export QUIVER_PROBE_OUTPUT="$out"
export QUIVER_NS_PYTHON="$scratch/venv/bin/python"
export QUIVER_NS_WINDOW_LIST="$scratch/window-list"
"$QUIVER_NS_PYTHON" -m unittest discover -s dev/macos -p 'test_*.py'
"$QUIVER_NS_PYTHON" dev/macos/run-probe.py "$emacs" "$out"
