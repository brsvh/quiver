# Quiver — semantic arrows for Emacs

Quiver draws DrRacket-style arrows between definitions and their references directly over ordinary Emacs source buffers. It uses semantic information from an existing language server through Eglot, rather than matching identifier names. The macOS renderer draws transparent CoreAnimation vector paths without modifying the source text or its undo history. A highlighting-only fallback works when native rendering is unavailable.

## Requirements

- GNU Emacs 30.1 or later (developed against Emacs 30.2 and its bundled Eglot).
- For graphical arrows: the macOS NS port of Emacs, dynamic-module support, the Xcode command-line tools and a matching `emacs-module.h` header.
- For automatic annotations: an Eglot-compatible language server, or a custom semantic provider.

Native rendering is optional; the Lisp package and highlighting fallback do not require an Apple SDK. Other graphical backends are not implemented yet.

## Installation

```sh
git clone https://github.com/vidjuheffex/quiver.git
cd quiver
make
```

Set `EMACS` to your Emacs executable and `EMACS_INCLUDE` to the directory containing its `emacs-module.h` if automatic detection does not work. Start a new Emacs process after rebuilding the dynamic module.

Add to your Emacs configuration:

```elisp
(add-to-list 'load-path "/absolute/path/to/quiver")
(with-eval-after-load 'eglot
  (require 'quiver-eglot)
  (add-hook 'eglot-managed-mode-hook #'quiver-eglot-setup))
```

For an already-managed buffer, run `M-x quiver-eglot-enable`. Move point to a definition or reference to see its semantic connections. `M-x quiver-eglot-disable` removes the adapter from the current buffer. The hook enables it again on reconnect. `M-x quiver-mode` toggles the semantic minor mode; a provider must be configured for it to do useful work.

## Demos and tests

```sh
make test
make demo
make eglot-demo
```

`make demo` opens a read-only Scheme fixture containing two separate bindings with the same name. Move point among the occurrences; only the corresponding binding is connected. `make manual-demo` opens the original editable renderer demonstration. `make highlight-demo` runs the semantic fixture without a native module, including on non-macOS builds.

`make eglot-demo` opens an editable Python fixture. Run `M-x eglot` in that buffer with an installed Python language server. If necessary, install one using `uv tool install python-lsp-server` and ensure `pylsp` is on your PATH. The demo uses the server you have installed; Quiver does not install or start a separate client.

## Configuration

- `quiver-backend`: `auto` (native where available, otherwise highlights) or `highlight`.
- `quiver-idle-delay`: 0.2 seconds by default.
- `quiver-highlight-references`: whether to highlight endpoints alongside arrows; fallback always highlights.
- `quiver-line-width`, `quiver-opacity`, `quiver-max-arrows`: appearance and visible arrow limit.
- Faces: `quiver-definition`, `quiver-reference`, `quiver-stroke`.
- `quiver-eglot-reference-fallback`: use references if document highlights are unsupported; disable if workspace queries are too expensive.
- `quiver-eglot-request-timeout`: seconds per semantic request, default 3.

Use `M-x quiver-refresh` to reapply settings and refresh semantic results. `M-x quiver-mode-diagnostics`, `M-x quiver-eglot-diagnostics`, and `M-x eglot-events-buffer` help diagnose rendering, normalization and server traffic.

## Manual renderer API

The renderer works independently of Eglot and semantic providers:

```elisp
(require 'quiver)
(quiver-draw (selected-window) '(20 . 26) '((55 . 61) (62 . 68)))
(quiver-clear)
```

Use actual half-open buffer positions. Interactive commands `quiver-mark-source`, `quiver-add-target` and `quiver-clear` can connect arbitrary identifiers. Disable semantic mode when manually annotating the same window. The renderer owns its own markers and does not modify the buffer.

## Semantic providers

```elisp
(require 'quiver-mode)

(defun my-binding-provider (query deliver)
  ;; Example only: use real semantic information in a production provider.
  (funcall deliver
           (when (memq (quiver-query-position query) '(1 2 3 5 6 7))
             (make-quiver-result
              :definition '(1 . 4)
              :references '((5 . 8)))))
  nil)

(setq-local quiver-provider-function #'my-binding-provider)
(quiver-mode 1)
```

A provider receives a `quiver-query` containing the buffer, selected window, point, modification tick and provider identity. It calls `deliver` once with a `quiver-result` or nil. All ranges are half-open integer Emacs buffer positions in the query buffer. A definition is optional; references without a local definition are highlighted. The queried point must be within a reported range. A synchronous provider returns nil after delivering; an asynchronous provider can return a zero-argument cancellation function and deliver later on the Emacs main thread. Results are rejected after edits, relevant context changes, cancellation or mode disable. Providers must not modify the buffer.

The Eglot adapter uses standard asynchronous definition and document-highlight requests (or references as a fallback), synchronizes pending edits, and converts negotiated LSP position encodings. External and ambiguous definitions are highlights-only. It shares the existing Eglot session. Two private Eglot helpers are isolated in the adapter; future Eglot versions may require compatibility updates.

## Status and limitations

This is an experimental first import of the working prototype, version 0.0.4. The macOS renderer, manual editing demo, nested-binding demo and Python/Eglot demo were exercised successfully on a real macOS Emacs 30.2 setup before the rename. The source includes 34 ERT tests; a complete post-rename test run and native build have not yet been performed.

- One active editor window across the session; no simultaneous or cross-file arrows.
- Visible, single-row endpoints and heuristic Bézier routing.
- Initial native view selection uses temporary frame-title matching, then a weak view reference.
- Eglot's existing highlighting is unchanged, so it can issue redundant document-highlight requests.
- Stale replies are discarded, but server-side request cancellation is not implemented.
- Linux and Windows have highlighting fallback only.

See the implementation for the renderer, controller, provider and native module contracts. Ocotillo can use the ordinary Eglot adapter once its language server supplies the relevant standard LSP methods.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
