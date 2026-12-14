"""Select the smallest safe CI matrix for a change.

Unknown and shared paths deliberately select the full matrix. Manual scope
only applies to workflow_dispatch; normal PRs cannot override path checks.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys


def lane(id_, name, family, *, os_="ubuntu-latest", timeout=20, **fields):
    return dict(
        id=id_, name=name, family=family, os=os_, timeout=timeout,
        fetch_depth=1, emacs="", target="", compositor="", scale="",
        mode="", artifact="",
    ) | fields


LANES = (
    lane("lisp-linux-30.1", "Emacs 30.1 / ubuntu-latest", "lisp", emacs="30.1"),
    lane("lisp-linux-30.2", "Emacs 30.2 / ubuntu-latest", "lisp", emacs="30.2"),
    lane("lisp-linux-31.1", "Emacs 31.1 / ubuntu-latest", "lisp", emacs="31.1"),
    lane("lisp-macos-30.2", "Emacs 30.2 / macos-15", "lisp", os_="macos-15", emacs="30.2"),
    lane("lisp-macos-31.1", "Emacs 31.1 / macos-15", "lisp", os_="macos-15", emacs="31.1"),
    lane("macos-gui", "macOS NS GUI lab", "macos-gui", os_="macos-15",
         emacs="31.1", timeout=25),
    lane("lsp-mode", "lsp-mode / real transport", "lsp-mode", timeout=15),
    lane("packaging", "MELPA packaging and lint", "packaging", timeout=15, fetch_depth=0),
    lane("x11", "Linux X11 GUI lab", "x11"),
    lane("wayland-30.1", "PGTK / native Wayland (Emacs 30.1)", "wayland", timeout=45,
         emacs="30.1", target="lab30"),
    lane("wayland-31.1", "PGTK / native Wayland (Emacs 31.1)", "wayland", timeout=45,
         emacs="31.1", target="lab31"),
    lane("wayland-mutter", "PGTK / mutter (Emacs 30.1)", "wayland-compositors",
         timeout=25, compositor="mutter"),
    lane("wayland-kwin", "PGTK / kwin (Emacs 30.1)", "wayland-compositors",
         timeout=25, compositor="kwin"),
    lane("wayland-fractional", "PGTK / KWin fractional 150% (Emacs 30.1)", "wayland-scaling",
         timeout=25, compositor="kwin", scale="1.5", mode="smoke", artifact="kwin-fractional"),
    lane("wayland-mixed", "PGTK / Mutter mixed DPI (Emacs 30.1)", "wayland-scaling",
         timeout=25, compositor="mutter", scale="1", mode="mixed", artifact="mutter-mixed"),
    lane("windows-100", "Win32 / native layered-window probe (Emacs 30.2)", "windows-gui",
         os_="windows-2025"),
    lane("windows-125", "Win32 / real 125% scaling (Emacs 30.2)", "windows-scaling",
         os_="windows-2025", scale=125),
    lane("windows-150", "Win32 / real 150% scaling (Emacs 30.2)", "windows-scaling",
         os_="windows-2025", scale=150),
)

ALL = frozenset(item["id"] for item in LANES)
PORTABLE = frozenset({"lisp-linux-30.1"})


def ids(*families):
    return frozenset(item["id"] for item in LANES if item["family"] in families)


SCOPES = {
    "full": ALL,
    "x11": ids("x11"),  # Includes the portable ERT suite inside the lab.
    "wayland": PORTABLE | ids("wayland", "wayland-compositors", "wayland-scaling"),
    "windows": PORTABLE | ids("windows-gui", "windows-scaling"),
    "macos": frozenset(item["id"] for item in LANES if item["os"] == "macos-15"),
    "lisp": ids("lisp"),
    "packaging": ids("packaging"),
}


def path_scopes(path):
    """Return affected scopes; None means a shared/unknown path (full)."""
    if path in {"README.md", "LICENSE"} or path.startswith("docs/"):
        return ()
    # The PGTK lab also imports this Cairo comparison helper.
    if path == "tests/quiver-x11-alpha-pixels.py":
        return ("x11", "wayland")
    if (path.startswith(("dev/x11/", "tests/quiver-x11-", "native/quiver-x11"))
            or path == "quiver-x11-alpha.el"):
        return ("x11",)
    if path.startswith(("dev/wayland/", "tests/quiver-pgtk-")) or path == "native/quiver-pgtk.c":
        return ("wayland",)
    if (path.startswith(("dev/windows/", "tests/quiver-win32-", "native/quiver-win32"))
            or path in {"quiver-win32.el", "build-windows.ps1"}):
        return ("windows",)
    if path.startswith(("dev/macos/", "tests/quiver-ns-")) or path == "native/quiver.m":
        return ("macos",)
    if path.startswith("packaging/") or path in {
        "tests/quiver-melpa-smoke.el", "tests/quiver-package-lint.el",
    }:
        # Recipes affect native source distribution as well as archives.
        # Keep all lanes for packaging changes; manual packaging is diagnostic.
        return None
    return None


def select_paths(paths):
    selected = set()
    for path in paths:
        scopes = path_scopes(path)
        if scopes is None:
            return ALL
        for scope in scopes:
            selected.update(SCOPES[scope])
    return frozenset(selected)


def changed_paths(base):
    # --no-renames makes both sides of a cross-platform rename visible.
    result = subprocess.run(
        ["git", "diff", "--name-only", "-z", "--no-renames", base, "HEAD", "--"],
        check=True, stdout=subprocess.PIPE,
    )
    return [os.fsdecode(path) for path in result.stdout.split(b"\0") if path]


def select_event(event_name, event, ref, scope, diff=changed_paths):
    if event_name == "workflow_dispatch":
        return SCOPES[scope]
    if ref.startswith("refs/tags/"):
        return ALL
    if event_name == "pull_request":
        pr = event["pull_request"]
        if pr["head"]["ref"].startswith("release/"):
            return ALL
        base = pr["base"]["sha"]
    elif event_name == "push":
        base = event["before"]
    else:
        return ALL
    if not base or not base.strip("0"):
        return ALL
    try:
        return select_paths(diff(base))
    except (OSError, subprocess.CalledProcessError):
        print("Cannot determine changed paths; selecting full CI.", file=sys.stderr)
        return ALL


def main():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    selection = select_event(
        os.environ["GITHUB_EVENT_NAME"], event, os.environ["GITHUB_REF"],
        os.environ.get("QUIVER_CI_SCOPE", "full"),
    )
    include = [item for item in LANES if item["id"] in selection]
    # The job-level condition skips the matrix when include is empty.
    # Keep a valid nonempty JSON matrix even on documentation-only runs.
    matrix = {"include": include or [LANES[0]]}
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
        print("matrix=" + json.dumps(matrix, separators=(",", ":")), file=output)
        print("run=" + ("true" if include else "false"), file=output)
    print("Selected lanes:", ", ".join(item["name"] for item in include) or "documentation only")


if __name__ == "__main__":
    main()
