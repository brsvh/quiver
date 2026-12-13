#!/usr/bin/env bash
# Real spanning sessions in the disposable X11 desktop; no shared Makefile changes.
set -euo pipefail
make all
exec "${EMACS:-emacs}" -Q -L . -l tests/quiver-x11-span-smoke.el
