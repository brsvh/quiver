"""Portable checks for the visual oracle (not a substitute for the GUI lab)."""
# SPDX-License-Identifier: GPL-3.0-or-later
import unittest

from PIL import Image, ImageDraw

from pixels import bezier, check_pixels


class PixelTests(unittest.TestCase):
    def test_scale_clip_and_curve(self):
        for scale in (1, 2):
            with self.subTest(scale=scale):
                record = dict(outer=[100, 100, 200, 220],
                              native=[100, 120, 200, 220],
                              drawings=[dict(scale=scale, clip=[10, 10, 80, 80],
                                             curves=[[10, 10, 30, 10, 50, 60, 70, 70]])])
                bounds = dict(Width=100, Height=120)
                image = Image.new("RGB", (100*scale, 120*scale), "#20242c")
                points = [bezier(record["drawings"][0]["curves"][0], n/100)
                          for n in range(101)]
                ImageDraw.Draw(image).line(
                    [((x+10)*scale, (y+30)*scale) for x, y in points],
                    fill="#00ffff", width=3*scale)
                check_pixels(image, record, bounds)
                bad = image.copy()
                ImageDraw.Draw(bad).rectangle((0, 25*scale, 5*scale, 30*scale),
                                             fill="#00ffff")
                with self.assertRaisesRegex(AssertionError, "outside"):
                    check_pixels(bad, record, bounds)
                with self.assertRaisesRegex(AssertionError, "Missing"):
                    check_pixels(Image.new("RGB", image.size, "#20242c"), record, bounds)

    def test_empty_baseline(self):
        record = dict(outer=[0, 0, 100, 120], native=[0, 20, 100, 120],
                      drawings=[])
        image = Image.new("RGB", (100, 120), "#20242c")
        check_pixels(image, record, dict(Width=100, Height=120))


if __name__ == "__main__":
    unittest.main()
