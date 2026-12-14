"""Launch an actual graphical Emacs, fail on timeout or missing evidence."""
# SPDX-License-Identifier: GPL-3.0-or-later
import os
from pathlib import Path
import subprocess
import sys

def main():
    emacs, out = sys.argv[1:]
    out = Path(out)
    root = Path(__file__).resolve().parents[2]
    markers = ("ns-pixels-passed.txt", "frame-smoke-passed.txt")
    for marker in markers:
        (out / marker).unlink(missing_ok=True)
    log_path = out / "emacs.log"
    try:
        with log_path.open("w") as log:
            subprocess.run(
                [emacs, "-Q", "-L", str(root), "-l",
                 str(root / "tests/quiver-ns-ci.el")],
                cwd=root, stdout=log, stderr=subprocess.STDOUT, check=True,
                timeout=240, env=os.environ.copy(),
            )
    finally:
        # Make the failing stage visible directly in Actions, not only in
        # the downloaded artifact. Preserve the full log on disk as well.
        print(log_path.read_text(errors="replace"), flush=True)
    for marker in markers:
        if not (out / marker).is_file():
            raise RuntimeError(f"Graphical Emacs exited without {marker}")
    subprocess.run([sys.executable, str(root / "dev/macos/pixels.py"),
                    "--compare", str(out)], check=True)

if __name__ == "__main__":
    main()
