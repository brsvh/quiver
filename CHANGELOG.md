# Changelog

## 0.1.0

First public release candidate.

- Native CoreAnimation binding arrows on macOS NS Emacs, with optional explicit compilation and highlighting fallback on other builds.
- Semantic providers for Eglot and lsp-mode, sharing standardized LSP request and response handling.
- Emacs 31 local Emacs Lisp scope analysis, including lexical shadowing and closures, without a language server.
- Cursor and opt-in mouse-hover activation, bounded semantic caching and adaptive arrow routing.
- Selected-window/frame lifecycle, stale-response rejection, and cancellation for lsp-mode requests.
- Manual drawing API, demonstrations, package installation and native-module build checks.
- Emacs 30.1+ support; lsp-mode 10+ for its adapter and Emacs 31+ for native Lisp analysis.

Known limits: one active window; same-document arrows only; single-row visible endpoints; Linux and Windows highlighting only; no multi-server or virtual-document lsp-mode buffers. See the README for provider limitations.
