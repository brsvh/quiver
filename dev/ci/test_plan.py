"""Regression coverage for conservative, platform-specific CI selection."""
import subprocess
import unittest

from plan import ALL, LANES, PORTABLE, SCOPES, select_event, select_paths


class PlanTests(unittest.TestCase):
    def test_full_preserves_all_lanes(self):
        self.assertEqual(len(LANES), 18)
        self.assertEqual(len(ALL), 18)
        self.assertEqual(len({item["name"] for item in LANES}), 18)
        for item in LANES:
            self.assertTrue(item["os"])
            self.assertGreater(item["timeout"], 0)

    def test_platform_changes(self):
        cases = {
            "x11": ["native/quiver-x11-alpha.c", "quiver-x11-alpha.el",
                    "dev/x11/ci.sh", "tests/quiver-x11-span-smoke.el"],
            "wayland": ["native/quiver-pgtk.c", "dev/wayland/start.sh",
                        "tests/quiver-pgtk-native-smoke.el"],
            "windows": ["native/quiver-win32.cpp", "quiver-win32.el",
                        "dev/windows/run-gui.ps1", "build-windows.ps1"],
            "macos": ["native/quiver.m", "tests/quiver-ns-native-test.el",
                      "dev/macos/run-gui.sh", "tests/quiver-ns-ci.el"],
        }
        for scope, paths in cases.items():
            for path in paths:
                with self.subTest(path=path):
                    self.assertEqual(select_paths([path, "README.md"]), SCOPES[scope])

    def test_native_lane_counts(self):
        self.assertEqual(len(SCOPES["x11"]), 1)
        self.assertEqual(len(SCOPES["wayland"]), 7)
        self.assertEqual(len(SCOPES["windows"]), 4)
        self.assertEqual(len(SCOPES["macos"]), 3)
        self.assertTrue(PORTABLE <= SCOPES["windows"])
        self.assertIn("macos-gui", SCOPES["macos"])
        self.assertNotIn("macos-gui", SCOPES["lisp"])

    def test_shared_pixel_helper(self):
        self.assertEqual(select_paths(["tests/quiver-x11-alpha-pixels.py"]),
                         SCOPES["x11"] | SCOPES["wayland"])

    def test_mixed_platforms(self):
        self.assertEqual(select_paths(["native/quiver-x11.c", "native/quiver-win32.cpp"]),
                         SCOPES["x11"] | SCOPES["windows"])

    def test_shared_or_unknown_is_full(self):
        for path in ("quiver.el", "quiver-mode.el", "quiver-renderer.el", "quiver-build.el",
                     "quiver-lsp.el", "Makefile", "build.sh", "CHANGELOG.md",
                     "tests/quiver-visible-fixture.el", "packaging/melpa/quiver",
                     ".github/workflows/ci.yml", "dev/ci/plan.py", "unknown.txt"):
            with self.subTest(path=path):
                self.assertEqual(select_paths(["native/quiver-x11.c", path]), ALL)

    def test_docs_only(self):
        self.assertFalse(select_paths(["README.md", "docs/quiver-demo.gif"]))
        self.assertFalse(select_paths([]))

    def test_event_selection(self):
        event = {"pull_request": {"head": {"ref": "test/x11"},
                                  "base": {"sha": "abc"}}}
        diff = lambda base: ["native/quiver-x11.c"]
        # A PR cannot override automatic selection with a manual input.
        self.assertEqual(select_event("pull_request", event, "", "windows", diff),
                         SCOPES["x11"])
        event["pull_request"]["head"]["ref"] = "release/v0.6.0"
        self.assertEqual(select_event("pull_request", event, "", "auto", diff), ALL)
        self.assertEqual(select_event("push", {"before": "abc"}, "refs/heads/main",
                                      "auto", diff), SCOPES["x11"])
        self.assertEqual(select_event("push", {"before": "abc"}, "refs/tags/v0.6.0",
                                      "auto", diff), ALL)
        self.assertEqual(select_event("push", {"before": "0" * 40}, "", "auto", diff), ALL)
        self.assertEqual(select_event("workflow_dispatch", {}, "", "windows", diff),
                         SCOPES["windows"])

    def test_failed_diff_is_full(self):
        def bad_diff(_):
            raise subprocess.CalledProcessError(1, "git diff")
        self.assertEqual(select_event("push", {"before": "abc"}, "", "auto", bad_diff), ALL)


if __name__ == "__main__":
    unittest.main()
