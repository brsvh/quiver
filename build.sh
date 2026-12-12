#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -s) != Darwin ]]; then
    echo 'The native prototype can only be built on macOS.' >&2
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
    candidates=("$invocation/../include" "$invocation/../../include" "$invocation/../Resources/include" "$invocation/../Resources" "$HOME/.nix-profile/include" /opt/homebrew/include /usr/local/include)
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
xcrun clang -arch "$target" -fobjc-arc -fmodules -Wall -Wextra -O2 -bundle \
    -I "$EMACS_INCLUDE" -framework AppKit -framework QuartzCore -framework CoreGraphics \
    native/quiver.m -o "$tmp/quiver-native$suffix"
file "$tmp/quiver-native$suffix"
mv -f "$tmp/quiver-native$suffix" "quiver-native$suffix"
echo "Build complete. Restart Emacs if an earlier module was loaded."
