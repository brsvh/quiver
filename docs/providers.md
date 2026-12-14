# Semantic providers and drawing API

[Back to Quiver](../README.md)

Quiver uses binding information from an existing language server, Emacs's
Lisp analyzer, or a custom provider. It does not try to infer bindings from
identifier spelling. The accuracy of language-server arrows depends on the
server's definition and occurrence responses.

## Eglot

Add `(add-hook 'eglot-managed-mode-hook #'quiver-eglot-setup)` to your
configuration. For a buffer already managed by Eglot, run
`M-x quiver-eglot-enable`. `M-x quiver-eglot-disable` removes the adapter
from the current buffer; the hook enables it again on reconnect.

Eglot's own highlighting is left intact and may issue redundant
document-highlight requests. Quiver does not intercept Eglot's private
highlight or hover request paths. Cancellation is logical; stale replies
are discarded.

## lsp-mode

For lsp-mode 10 or later, use:

```elisp
(add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode-setup)
```

Use `M-x quiver-lsp-mode-enable` in an already managed buffer and
`M-x quiver-lsp-mode-disable` to remove the adapter. It shares the existing
connection and never installs or starts a server. The hook does not load
lsp-mode or replace another Quiver provider. The adapter uses the position
codecs introduced in lsp-mode 10; Emacs 30+ remains supported. Only ordinary
buffers with one initialized workspace are eligible; multi-server and
virtual-document buffers are skipped rather than mixing semantic identities
or coordinate systems. Use `M-x quiver-lsp-mode-diagnostics` to check eligibility.

lsp-mode honors explicit UTF-8/16/32 positions and the protocol's UTF-16
default, without changing the client's settings or synchronization.
Quiver cannot repair incorrect incremental updates sent by a client.

## Emacs Lisp without a language server

On Emacs 31 and later, Quiver can use the built-in `elisp-scope` library
to visualize written local bindings. Add `(add-hook 'emacs-lisp-mode-hook #'quiver-elisp-setup)` to your
configuration, or run
`M-x quiver-elisp-enable` in an Emacs Lisp buffer. `M-x quiver-elisp-disable`
removes only this provider. On Emacs 30 the setup hook is a harmless no-op;
all other Quiver features remain supported. No backport is included.

The provider handles lexical procedure arguments, closures, let/let*,
assignments and local function calls when the analyzer reports their binding
IDs and written definition positions. Variable arrows require
`lexical-binding` and exclude known special variables. It groups occurrences
by analyzer identity within a single top-level form, never by spelling.
Globals, generated or ambiguous binders, incomplete forms and unsupported
macro syntax are omitted. The adapter does not expand the analyzer's macro
trust policy; trusted code or macros approved by Emacs may be expanded under
Emacs's normal rules. It does not evaluate the inspected source as a program.
The analyzer's own limits still apply, including unknown function heads and
local-function forms it does not fully resolve.

The analysis runs synchronously after the usual Quiver debounce. For editor
responsiveness, `quiver-elisp-max-form-size` (default 65536 characters) limits
the size of the analyzed top-level form. Quiver's semantic cache and point/
hover behavior work normally. Run `M-x quiver-refresh` after changing
analyzer settings. Existing providers are not replaced by the setup hook;
if you explicitly want Eglot instead, disable the Lisp provider first.

Try `make elisp-demo` from a source checkout on Emacs 31 for an
editable fixture using the real analyzer, not a mock. Put point on either
`result` binding and observe the separate lexical groups.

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

A provider receives a `quiver-query` containing the buffer, owning window, that window's point or hover position, modification tick and provider identity, plus cache-context metadata. It calls `deliver` once with a `quiver-result` or nil. Legacy ranges are half-open integer Emacs buffer positions in the query buffer. A definition is optional; local references without a drawable definition are highlighted. The queried point must be within a reported range. A synchronous provider returns nil after delivering; an asynchronous provider can return a zero-argument cancellation function and deliver later on the Emacs main thread. Results are rejected after edits, relevant context changes, cancellation or mode disable. Providers must not modify the buffer. Providers can set the buffer-local `quiver-provider-context-function` to return a cheap, stable, eq-comparable connection or revision token. Set `:uncacheable t` in a `quiver-result` for partial or transient results that should not be reused.

For a cross-document result, a provider can capture another enabled compatible
buffer before dispatch using `(quiver-document-snapshot buffer)`. If that
returns a snapshot, report an endpoint as
`(make-quiver-location :document snapshot :range '(20 . 26))`.
A qualified location uses the target's own half-open buffer positions.
Both documents must use the same provider and non-nil connection token.
Existing providers returning only cons ranges require no changes. Do not
capture the remote revision after receiving an asynchronous result.

Both LSP adapters share `quiver-lsp.el`: capability-based request selection, reference parameters, plist/hash-table normalization, qualified document resolution, range round-trip validation, ambiguous definition filtering, asynchronous collection, stale-result rejection and deferred delivery. Client adapters handle connection identity, pending edits, negotiated coordinate conversion and transport. They reuse the existing client session. Eglot uses logical cancellation; lsp-mode additionally cancels outstanding transport requests by unique token and enforces per-request timeouts. Client-private helpers are isolated in their respective adapters. Future client releases may require compatibility updates. `make lsp-mode-test` exercises the real lsp-mode client over stdio with a deterministic Python 3 fixture; install lsp-mode separately to run it.
