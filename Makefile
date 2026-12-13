EMACS ?= emacs
.PHONY: all test byte-compile package-smoke package-lint melpa-smoke lsp-mode-test native-smoke ns-gui-smoke x11-smoke x11-native-smoke x11-alpha-helper x11-alpha-smoke x11-multi-smoke svg-probe demo manual-demo routing-demo elisp-demo highlight-demo eglot-demo cross-file-demo clean
all:
	EMACS="$(EMACS)" EMACS_INCLUDE="$(EMACS_INCLUDE)" ./build.sh

test:
	"$(EMACS)" -Q --batch --eval '(setq native-comp-enable-subr-trampolines nil)' -L . -L examples -l tests/quiver-test.el -l tests/quiver-sessions-test.el -l tests/quiver-win32-test.el -l tests/quiver-mode-test.el -l tests/quiver-eglot-test.el -l tests/quiver-lsp-test.el -l tests/quiver-build-test.el -l tests/quiver-elisp-test.el -f ert-run-tests-batch-and-exit

byte-compile:
	"$(EMACS)" -Q --batch -L . -f batch-byte-compile quiver-renderer.el quiver.el quiver-x11-alpha.el quiver-win32.el quiver-mode.el quiver-build.el quiver-lsp.el quiver-eglot.el quiver-lsp-mode.el quiver-elisp.el

# Exercise package.el's VC installation and generated autoloads in isolation.
package-smoke:
	"$(EMACS)" -Q --batch -l tests/quiver-package-smoke.el

# Release checks; dependencies are installed explicitly, not by Quiver.
package-lint:
	"$(EMACS)" -Q --batch -l tests/quiver-package-lint.el

melpa-smoke:
	"$(EMACS)" -Q --batch -l tests/quiver-melpa-smoke.el

# Optional real-client integration. Install lsp-mode separately.
lsp-mode-test:
	"$(EMACS)" -Q --batch --eval '(progn (require (quote package)) (package-initialize))' -L . -l tests/quiver-lsp-mode-integration-test.el -f ert-run-tests-batch-and-exit

# Real CoreAnimation ownership in a headless native executable, then module ABI.
native-smoke:
	QUIVER_NS_LAYER_TEST=1 $(MAKE) all
	"$(EMACS)" -Q --batch -L . -l tests/quiver-ns-native-test.el -f ert-run-tests-batch-and-exit

# Run in a real graphical NS Emacs; advance the visual test with F8.
ns-gui-smoke: all
	"$(EMACS)" -Q -L . -l tests/quiver-ns-gui-smoke.el

# Must run in a graphical X11 Emacs (e.g. bash dev/x11/run-gui.sh make x11-smoke).
x11-smoke:
	"$(EMACS)" -Q -L . -l tests/quiver-x11-smoke.el

# Real shaped window, physical X pointer input, and screenshot evidence.
x11-native-smoke: all
	"$(EMACS)" -Q -L . -l tests/quiver-x11-native-smoke.el

# The same explicit build used by installed packages produces both artifacts.
x11-alpha-helper: all
	test -x quiver-x11-alpha-helper

x11-alpha-smoke: x11-alpha-helper
	"$(EMACS)" -Q -L . -l tests/quiver-x11-alpha-smoke.el

# Two simultaneous installed native surfaces (mode selected by environment).
x11-multi-smoke: all
	"$(EMACS)" -Q -L . -l tests/quiver-x11-multi-smoke.el

# Development-only child-frame probe; no native build or package autoloads.
svg-probe:
	"$(EMACS)" -Q -L . -l dev/x11/svg-probe.el

demo: all
	"$(EMACS)" -Q -L . -l examples/quiver-mock.el --eval '(quiver-semantic-demo)'

manual-demo: all
	"$(EMACS)" -Q -L . -l examples/quiver-demos.el --eval '(quiver-demo)'

routing-demo: all
	"$(EMACS)" -Q -L . -l examples/quiver-mock.el --eval '(quiver-routing-demo)'

elisp-demo: all
	"$(EMACS)" -Q -L . -l examples/quiver-demos.el --eval '(quiver-elisp-demo)'

highlight-demo:
	"$(EMACS)" -Q -L . -l examples/quiver-mock.el --eval '(setq quiver-backend (quote highlight))' --eval '(quiver-semantic-demo)'

# Open a real Python file; start any installed Python LSP server with M-x eglot.
eglot-demo: all
	"$(EMACS)" -Q -L . -l quiver-eglot.el --eval '(add-hook (quote eglot-managed-mode-hook) (function quiver-eglot-setup))' examples/demo.py

# Real Eglot two-document graphical release check (Git and Python 3).
cross-file-demo: all
	"$(EMACS)" -Q -L . -l examples/quiver-cross-file-demo.el

clean:
	rm -f quiver-native.so quiver-native.dylib quiver-x11.so quiver-pgtk.so quiver-x11-alpha-helper quiver-win32-helper.exe *.elc
