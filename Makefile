EMACS ?= emacs
.PHONY: all test demo manual-demo highlight-demo eglot-demo clean
all:
	EMACS="$(EMACS)" EMACS_INCLUDE="$(EMACS_INCLUDE)" ./build.sh

test:
	"$(EMACS)" -Q --batch -L . -l tests/quiver-test.el -l tests/quiver-mode-test.el -l tests/quiver-eglot-test.el -f ert-run-tests-batch-and-exit

demo: all
	"$(EMACS)" -Q -L . -l quiver-mock.el --eval '(quiver-semantic-demo)'

manual-demo: all
	"$(EMACS)" -Q -L . -l quiver.el --eval '(quiver-demo)'

highlight-demo:
	"$(EMACS)" -Q -L . -l quiver-mock.el --eval '(setq quiver-backend (quote highlight))' --eval '(quiver-semantic-demo)'

# Open a real Python file; start any installed Python LSP server with M-x eglot.
eglot-demo: all
	"$(EMACS)" -Q -L . -l quiver-eglot.el --eval '(add-hook (quote eglot-managed-mode-hook) (function quiver-eglot-setup))' examples/demo.py

clean:
	rm -f quiver-native.so quiver-native.dylib *.elc
