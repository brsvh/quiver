"""Verify the visible cyan stroke follows the live frame between outputs."""
# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import sys
from PIL import Image


def ink(image):
    # The fixture contains only gray text/background. Cyan at this
    # opacity is specific to the arrow, not the underlying editor.
    return sum(r < 100 and g > 110 and b > 110 and abs(g - b) < 30
               for r, g, b in image.getdata())


def main(directory):
    for name, active in (("scale1", 0), ("scale2", 1),
                         ("returned", 0), ("cleared", None)):
        with Image.open(directory / f"{name}.png") as source:
            image = source.convert("RGB")
        assert image.size == (2880, 1000), image.size
        counts = [ink(image.crop((1440*i, 0, 1440*(i+1), 1000)))
                  for i in range(2)]
        for i, count in enumerate(counts):
            if i == active:
                assert count > 100, f"{name}: no visible arrow on output {i}: {counts}"
            else:
                assert count <= 8, f"{name}: stale cyan pixels on output {i}: {counts}"
        print(f"Mixed-DPI {name}: cyan pixels per physical output {counts}")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
