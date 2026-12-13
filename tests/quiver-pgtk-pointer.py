"""Inject actual XTEST motion into the dedicated nested Wayland lab.

xdotool's absolute mousemove uses XWarpPointer. Mutter's nested X11
backend can retain stale Wayland pointer coordinates after that warp
even while Xvfb reports the new position. XTEST motion uses the same
input source as the button events. No production code uses this helper.
"""
# SPDX-License-Identifier: GPL-3.0-or-later
from contextlib import closing
import sys

from Xlib import X, display
from Xlib.ext import xtest


def main(x: int, y: int) -> None:
    with closing(display.Display()) as connection:
        screen = connection.screen()
        if not (0 <= x < screen.width_in_pixels and
                0 <= y < screen.height_in_pixels):
            raise ValueError(f"Pointer target outside dedicated Xvfb screen: {x}, {y}")
        if not connection.has_extension("XTEST"):
            raise RuntimeError("Xvfb does not provide XTEST")
        xtest.fake_input(connection, X.MotionNotify, root=screen.root, x=x, y=y)
        connection.sync()
        actual = screen.root.query_pointer()
        if (actual.root_x, actual.root_y) != (x, y):
            raise RuntimeError(
                f"XTEST motion landed at {(actual.root_x, actual.root_y)}, "
                f"expected {(x, y)}"
            )


if __name__ == "__main__":
    main(*map(int, sys.argv[1:]))
