#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
platform=$(uname -s)
if [[ "$platform" != Darwin && "$platform" != Linux ]]; then
    echo 'Native builds support macOS NS and Linux X11/Wayland PGTK.' >&2
    exit 1
fi
EMACS=${EMACS:-emacs}
EMACS_INCLUDE=${EMACS_INCLUDE:-}
arch=$("$EMACS" -Q --batch --eval '(princ system-configuration)')
suffix=$("$EMACS" -Q --batch --eval '(princ (or module-file-suffix ""))')
invocation=$("$EMACS" -Q --batch --eval '(princ invocation-directory)')
major=$("$EMACS" -Q --batch --eval '(princ emacs-major-version)')
if [[ -z "$suffix" ]]; then
    echo 'This Emacs was built without dynamic module support.' >&2
    exit 1
fi
case "$arch" in
    aarch64-*|arm64-*) target=arm64 ;;
    x86_64-*) target=x86_64 ;;
    *) echo "Unsupported Emacs architecture: $arch" >&2; exit 1 ;;
esac
if [[ -z "$EMACS_INCLUDE" ]]; then
    candidates=("$invocation/../include" "$invocation/../../include" "$invocation/../Resources/include" "$invocation/../Resources" "$HOME/.nix-profile/include" /opt/homebrew/include /usr/local/include /usr/include)
    if command -v brew >/dev/null; then
        for formula in "emacs-plus@$major" emacs-plus emacs; do
            if prefix=$(brew --prefix "$formula" 2>/dev/null); then
                candidates+=("$prefix/include")
            fi
        done
    fi
    for dir in "${candidates[@]}"; do
        if [[ -f "$dir/emacs-module.h" ]]; then EMACS_INCLUDE=$dir; break; fi
    done
fi
if [[ ! -f "$EMACS_INCLUDE/emacs-module.h" ]]; then
    echo 'emacs-module.h not found. Set EMACS_INCLUDE to the directory containing the header for your Emacs version.' >&2
    exit 1
fi
# Build beside the destination, then rename only on success.  This avoids
# truncating a previously loaded module or destroying it on a failed build.
tmp=$(mktemp -d "$PWD/.quiver-build.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
echo "Building for $arch using $EMACS_INCLUDE/emacs-module.h"
if [[ "$platform" == Darwin ]]; then
    xcrun clang -arch "$target" -fobjc-arc -fmodules -Wall -Wextra -O2 -bundle \
        -I "$EMACS_INCLUDE" -framework AppKit -framework QuartzCore -framework CoreGraphics \
        native/quiver.m -o "$tmp/quiver-native$suffix"
    output="quiver-native$suffix"
    if [[ "${QUIVER_NS_LAYER_TEST:-0}" == 1 ]]; then
        xcrun clang -arch "$target" -fobjc-arc -fmodules -Wall -Wextra -O2 \
            -I "$EMACS_INCLUDE" -framework AppKit -framework QuartzCore -framework CoreGraphics \
            tests/quiver-ns-layer-test.m -o "$tmp/quiver-ns-layer-test"
        "$tmp/quiver-ns-layer-test"
    fi
else
    case "$(uname -m)" in
        aarch64|arm64) host=arm64 ;;
        x86_64) host=x86_64 ;;
        *) echo 'Unsupported Linux host architecture' >&2; exit 1 ;;
    esac
    if [[ "$target" != "$host" ]]; then
        echo 'Use a compiler for the running Emacs architecture.' >&2; exit 1
    fi
    backend=$("$EMACS" -Q --batch --eval '(princ (if (member "PGTK" (split-string system-configuration-features)) "pgtk" "x11"))')
    if [[ "$backend" == pgtk ]]; then
        if ! pkg-config --exists gtk+-3.0 cairo; then
            echo 'Install the GTK 3 and Cairo development packages for PGTK.' >&2
            exit 1
        fi
        read -r -a flags <<< "$(pkg-config --cflags gtk+-3.0 cairo)"
        read -r -a libs <<< "$(pkg-config --libs gtk+-3.0 cairo)"
        output="quiver-pgtk$suffix"
        "${CC:-cc}" -std=c11 -Wall -Wextra -O2 -fPIC -shared \
            -I "$EMACS_INCLUDE" "${flags[@]}" native/quiver-pgtk.c \
            -o "$tmp/$output" "${libs[@]}" -lm
    else
        if ! pkg-config --exists cairo xcb xcb-shape xcb-damage xcb-xfixes; then
            echo 'Install the Cairo, XCB, Shape, Damage and XFixes development packages.' >&2
            exit 1
        fi
        read -r -a flags <<< "$(pkg-config --cflags cairo xcb xcb-shape xcb-damage xcb-xfixes)"
        read -r -a libs <<< "$(pkg-config --libs cairo xcb xcb-shape xcb-damage xcb-xfixes)"
        output="quiver-x11$suffix"
        "${CC:-cc}" -std=c11 -Wall -Wextra -O2 -fPIC -shared \
            -I "$EMACS_INCLUDE" "${flags[@]}" native/quiver-x11.c \
            -o "$tmp/$output" "${libs[@]}" -lm
        # Smooth rendering is an optional second artifact.  Missing extra
        # libraries must not prevent users from building the shaped child.
        if [[ -f native/quiver-x11-alpha.c ]] && pkg-config --exists cairo x11 xext xrender xfixes xdamage; then
            read -r -a alpha_flags <<< "$(pkg-config --cflags cairo x11 xext xrender xfixes xdamage)"
            read -r -a alpha_libs <<< "$(pkg-config --libs cairo x11 xext xrender xfixes xdamage)"
            "${CC:-cc}" -std=c11 -Wall -Wextra -O2 "${alpha_flags[@]}" \
                native/quiver-x11-alpha.c -o "$tmp/quiver-x11-alpha-helper" "${alpha_libs[@]}" -lm
            file "$tmp/quiver-x11-alpha-helper"
        else
            echo 'Optional ARGB helper not built: install X11, Xext, XRender, XFixes and XDamage development libraries and include native/quiver-x11-alpha.c.'
        fi
    fi
fi
file "$tmp/$output"
mv -f "$tmp/$output" "$output"
if [[ -f "$tmp/quiver-x11-alpha-helper" ]]; then
    mv -f "$tmp/quiver-x11-alpha-helper" quiver-x11-alpha-helper
fi
echo "Build complete. Restart Emacs if an earlier module was loaded."
