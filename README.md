# Quiver — semantic arrows for Emacs

Quiver draws DrRacket-style arrows between definitions and their references directly over ordinary Emacs source buffers. It uses actual binding identities and semantic locations, rather than matching identifier names. Move point onto a binding or hover over one to see its connections.

Quiver draws without modifying source text or undo history and does not require a patched Emacs. A highlighting-only fallback works when native rendering is unavailable. Version 0.6.0 extends independent annotations to multiple top-level frames, connects visible bindings across splits and compatible source files, and adds optional obstacle-aware routing. All these policies are opt-in; existing local arrows remain the default.

| Provider | Requirement |
| --- | --- |
| Eglot | Emacs 30.1+ and an appropriate language server |
| lsp-mode | Emacs 30.1+, lsp-mode 10+, and an appropriate language server |
| Emacs Lisp | Emacs 31+ (built-in elisp-scope, no language server) |
| Custom providers and manual drawing | Emacs 30.1+ |

![Quiver showing semantic binding arrows in a Scheme buffer](docs/quiver-demo.gif)

*Quiver in action with Eglot and the Ocotillo Scheme language server.*

To opt in to the full new feature set:

```elisp
(setq quiver-frame-scope 'visible
      quiver-window-scope 'visible
      quiver-connection-scope 'frame
      quiver-routing 'obstacle-aware
      quiver-activation 'both)
```

Each option is independent; `obstacle-aware` does additional geometry work, and `frame` connection scope can request workspace references from the language server.

**Graphical arrows are available on macOS NS, Linux X11, Linux native Wayland/PGTK, and native Windows Emacs with optional native renderers.** Terminal frames and unsupported builds use highlights.

## Requirements

- GNU Emacs 30.1 or later. Native Lisp scope analysis requires Emacs 31 or later.
- For macOS/Linux graphical arrows: dynamic-module support and a matching `emacs-module.h` header. On macOS use NS Emacs and Xcode command-line tools; on Linux use X11 Emacs with Cairo/XCB/Shape development packages or PGTK Emacs on Wayland with GTK 3 and Cairo development packages.
- For Windows graphical arrows: native Windows 10/11 x64 Emacs and Visual Studio Build Tools with Desktop development with C++. The standalone helper needs neither an Emacs module header nor dynamic-module support.
- For automatic annotations: one of the semantic providers listed above.

Native rendering is optional; the Lisp package and highlighting fallback do not require native build tools. Linux X11 offers solid or antialiased click-through strokes using an independent compositor helper when available, or a shaped native child without it. Native Wayland draws antialiased translucent Cairo paths directly into GTK's paint context, without an extra window or compositor-specific protocol.

## Installation

### straight.el and use-package

```elisp
(use-package quiver
  :straight (:host github :repo "vidjuheffex/quiver"
             :files (:defaults "build.sh" "build-windows.ps1"
                       ("native" "native/quiver.m" "native/quiver-x11.c"
                        "native/quiver-x11-alpha.c" "native/quiver-pgtk.c"
                        "native/quiver-win32.cpp" "native/quiver-win32-surface.h")))
  :commands (quiver-build-native quiver-eglot-enable)
  :hook ((eglot-managed-mode . quiver-eglot-setup)
         (emacs-lisp-mode . quiver-elisp-setup)))
```

The explicit files directive includes the build script and preserves the
native source directory. Without it, straight may install only Lisp files.

### lsp-mode (optional)

If you use the third-party `lsp-mode` client instead of Eglot, add
`(lsp-managed-mode . quiver-lsp-mode-setup)` to Quiver's `use-package`
`:hook`, or use:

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

### Built-in package.el (Emacs 30+)

```elisp
(unless (package-installed-p 'quiver)
  (package-vc-install "https://github.com/vidjuheffex/quiver"))

(add-hook 'eglot-managed-mode-hook #'quiver-eglot-setup)
(add-hook 'emacs-lisp-mode-hook #'quiver-elisp-setup)
```

### Native renderer (optional)

**Upgrading from 0.4.x:** the macOS NS, Linux X11 and Wayland/PGTK
native module ABI changed in 0.5.0. After updating the Lisp package,
run `M-x quiver-build-native` and restart Emacs when the build succeeds.
Rebuild the optional X11 compositor helper with the same command.
On Windows clear active arrows before rebuilding the helper; the helper
protocol is unchanged and a restart is not required for the executable.
The selected-window default and existing provider hooks are unchanged.

**Upgrading from 0.5.x:** the NS, X11 and PGTK native module interfaces
are unchanged in 0.6.0. On macOS, rebuild the module and restart Emacs
for the autorelease-pool stability correction. On Windows, rebuild the helper for the new
version 2 application-focus protocol before enabling visible-frame scope.
Clear active arrows before rebuilding. A version 1 Windows helper still
works with the default selected-frame policy. Use `M-x quiver-build-native`;
native builds remain explicit.

On macOS, install the Xcode command-line tools. On Debian/Ubuntu Linux,
install the development packages for your Emacs build:

- X11: `build-essential pkg-config libcairo2-dev libxcb1-dev libxcb-shape0-dev libxcb-damage0-dev libxcb-xfixes0-dev`.
- Native Wayland (PGTK): `build-essential pkg-config libgtk-3-dev libcairo2-dev`.

On Windows, install Visual Studio Build Tools with the Desktop development
with C++ workload. No Bash, Emacs module header, Python, or extra graphics
library is required for the installed Windows renderer. The explicit build
uses PowerShell and the x64 compiler, producing `quiver-win32-helper.exe`
beside the Lisp package.

On macOS and Linux, ensure the matching Emacs module header is available.
On every supported platform, run `M-x quiver-build-native`. This starts
an asynchronous compilation buffer. On macOS and Linux the build uses the
executable of your current Emacs to select the module architecture and ABI;
Linux builds select X11 or PGTK from Emacs's compiled features, not the
current shell's display variables. Wayland antialiasing and opacity are
built in; no X11 helper or X11 alpha setting is required.

The Windows helper is an independent executable with no Emacs ABI
dependency. No platform's build installs tools or downloads dependencies.
For macOS/Linux, if the matching module header cannot be found, set
`quiver-native-header-directory` to its directory and try again.

After a successful first build, `M-x quiver-refresh` retries the renderer.
If an older native module was already loaded, restart Emacs. Package upgrades
or straight rebuilds may remove the compiled module or helper; run the
command again. On Windows clear any active arrows before rebuilding an
executable that is in use; a new helper does not require restarting Emacs.
On unsupported window systems or without a built renderer, the Lisp
package and highlighting still work.
No compiler is invoked automatically on installation, startup or Eglot activation.

### Composited Linux X11 arrows (optional)

For reliable solid rendering on composited X11, or per-pixel opacity
and antialiasing, additionally install
`libx11-dev libxext-dev libxrender-dev libxfixes-dev libxdamage-dev`,
then run `M-x quiver-build-native` again. The same build command produces
the native shaped module and the optional standalone C/Cairo helper. No
Python or external language server is needed for the helper itself.

```elisp
(setq quiver-x11-rendering 'alpha)
```

The default is `binary`, which preserves solid stroke coverage. With a compositor and the helper installed, it uses a separate root sibling to avoid parent repaint corruption. Without them it uses a shaped child.
Both sibling modes require a running compositor and a suitable ARGB visual.
If the helper is missing, exits, or does not acknowledge a command, Quiver
falls back to binary coverage, using a sibling if possible or the shaped
child otherwise. `M-x quiver-renderer-diagnostics` reports the actual opacity
mode. The composited paths have been tested under Xvfb/Openbox/Picom;
other window managers and compositors remain to be validated. The
shaped-child fallback can still exhibit repaint artifacts on some
composited ARGB parents without the helper.


### Manual checkout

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

## Try it

After installing, start your existing LSP client or open an Emacs Lisp buffer with the corresponding hook configured. Move point onto a local binding to show its connections. For self-contained demonstrations, clone the repository and use the Makefile targets below; development demo commands are intentionally not installed. Set `quiver-activation` to `both` if you want arrows on mouse hover as well as point.

## Demos and tests

```sh
make test
make byte-compile
make demo
make elisp-demo
make eglot-demo
```

Development demonstrations live in `examples/` and are not distributed in MELPA or straight.el packages. They are not autoloaded by package-vc. `make demo` opens a read-only Scheme fixture containing two separate bindings with the same name. Move point among the occurrences; only the corresponding binding is connected. `make manual-demo` opens the original editable renderer demonstration. `make highlight-demo` runs the semantic fixture without a native module, including on non-macOS builds.

`make eglot-demo` opens an editable Python fixture. Run `M-x eglot` in that buffer with an installed Python language server. If necessary, install one using `uv tool install python-lsp-server` and ensure `pylsp` is on your PATH. The demo uses the server you have installed; Quiver does not install or start a separate client.

The CI matrix runs byte compilation, ERT and an isolated package-vc
installation on Emacs 30.1/30.2/31.1 on Linux and 30.2/31.1 on macOS.
`make package-smoke` uses a Git checkout and may generate ignored package
metadata in it. `make native-smoke` checks compilation, independent native
CoreAnimation layer trees and module registration on macOS. CI Emacs binaries
are headless, so real NS view attachment, pixels and mouse interaction still
require a graphical Mac. Run `make ns-gui-smoke` with an NS Emacs executable
and follow the prompts using F8 to inspect independent semantic splits.

## Configuration

- `quiver-backend`: `auto` (native where available, otherwise highlights) or `highlight`. Auto mode keeps highlights if native attachment or a later update fails, and retries a supported graphical backend with exponential backoff (0.5–15 seconds) while the same binding remains eligible in its window. Recovery reuses the accepted semantic result without contacting the language server; it never compiles a module or replaces a manual drawing. Highlight-only and unsupported window systems do not retry.
- `quiver-activation`: `point` (default), `hover`, or `both`.
- `quiver-frame-scope`: `selected` (default), or `visible` for independent annotations in visible top-level frames on the selected graphical terminal.
- `quiver-window-scope`: `selected` (default), or `visible` for simultaneous independent annotations in each eligible frame.
- `quiver-connection-scope`: `window` (default), or `frame` to connect visible endpoints in compatible documents in the same frame.
- `quiver-idle-delay`: 0.2 seconds by default for uncached point bindings.
- `quiver-hover-delay`: 0.15 seconds of stable pointer hits before an uncached hover request.
- `quiver-hover-poll-interval`: 0.1 seconds between passive pointer samples (minimum 0.05).
- `quiver-cache-size`, `quiver-cache-ttl`: 32 positive results per buffer, expiring 15 seconds after the original response. Set either to zero to disable reuse across bindings.
- `quiver-highlight-references`: whether to highlight endpoints alongside arrows; fallback always highlights.
- `quiver-line-width`, `quiver-opacity`, `quiver-max-arrows`: appearance and visible arrow limit.
- `quiver-x11-rendering`: `binary` (default) or `alpha` (composited with fallback).
- `quiver-routing`: `adaptive` (default), `obstacle-aware` (bounded text and crossing avoidance), or `classic` (the original algorithm).
- `quiver-arrow-gap`: adaptive endpoint clearance, default 3 logical pixels.
- `quiver-lane-spacing`: preferred adaptive lane separation, default 8 logical pixels.
- Faces: `quiver-definition`, `quiver-reference`, `quiver-stroke`.
- `quiver-eglot-reference-fallback`: in window scope use references if document highlights are unsupported. Frame connection scope explicitly requests workspace references when supported.
- `quiver-eglot-request-timeout`: seconds per semantic request, default 3.
- `quiver-lsp-mode-reference-fallback`, `quiver-lsp-mode-request-timeout`: equivalent settings for lsp-mode.

### Mouse hover

For DrRacket-style pointer activation, set:

```elisp
(setq quiver-activation 'hover)
;; Or use both keyboard and mouse:
(setq quiver-activation 'both)
```

In `both` mode, point is initially authoritative. An editing command
returns to point; subsequent mouse movement switches to hover. Hover
inspects the text under the pointer without moving point or selecting
another window. Moving over whitespace, display objects, fringes, a
modeline, or outside the selected window clears hover annotations.
The pointer is remapped on each sample so scrolling and redisplay
can change the target even if the mouse has not moved. In combined mode
a scroll command returns authority to point, just like other commands.

Hover intentionally targets the selected ordinary window only, even
with visible-window scope. Polling is opt-in, stops on focus loss or
when leaving a managed GUI buffer, and skips active mouse tracking.
There are no mouse key bindings or changes to `track-mouse`.
Text terminals fall back to point.

Try `make demo`, set `quiver-activation` to `both` with `M-:`, and
move the mouse between the nested bindings without moving point.
Also test whitespace, window edges, scrolling, dragging to select text,
and returning to keyboard input. Batch tests exercise synthetic hits,
ownership handoff, timer cleanup and late-response rejection; real GUI
hit testing and mouse interaction must still be verified on a desktop.

### Multiple visible windows

Opt in globally:

```elisp
(setq quiver-window-scope 'visible
      quiver-activation 'both)
```

Each ordinary split displaying a managed buffer in an eligible
frame follows its own editing point, including independent points in two
views of the same buffer. With `both`, only the selected split switches
to hover; with `hover` alone, unselected graphical splits receive no
annotation. A failed native drawing falls back to highlights and retries
only in its own window, without replacing siblings or querying the
provider again. Focus loss and minibuffer activation suspend all
automatic annotations in the default selected-frame scope. Opt in to
multiple top-level frames separately.

The default `selected` policy is unchanged. A manual `quiver-draw` still
replaces all native drawings and takes precedence while it exists.
Automatic annotations use highlights during manual drawing and may
resume their native surfaces on the next observation after it clears.
Disable semantic mode for a persistent clear, or use `quiver-refresh`
to discard cached results and requery all eligible visible buffers.

### Multiple top-level frames

Opt in independently of window and connection scope:

```elisp
(setq quiver-frame-scope 'visible
      quiver-window-scope 'visible
      quiver-connection-scope 'frame)
```

Each eligible frame has its own selected window, controller ownership,
native clip, resource lifetime and backing scale. Even when two frames
show the same binding, each has an independent arrow. Selecting one
Emacs frame does not retire the other frame's point-based annotations.
Combined activation uses point in background frames; hover-only mode
still follows just the focused selected window. One shared focus
watcher observes frame visibility and effective application focus.
Asynchronous focus-out/focus-in handoffs retain existing owners while
focus loss is being confirmed; a persistent loss retires the group's
automatic annotations. Known external X11 focus is handled immediately,
and Windows workers independently hide on external foreground focus.
Returning to the application reuses still-valid cached bindings.

Only ordinary visible graphical top-level frames on the selected
graphical terminal participate. Child, minibuffer-only, hidden and
iconified frames do not own automatic drawings. Separate graphical terminals and text terminals are not pooled, even
if multiple displays are connected to one Emacs process. A minibuffer suspends its originating
frame and its host, not unrelated frames. Unsupported renderers retain
local highlight fallback. Manual drawing still has global priority.
Arrows may connect windows within one frame, never two OS windows.
On Windows, visible-frame scope requires the version 2 native helper;
run `M-x quiver-build-native` to upgrade. Older helpers remain compatible
with the default selected-frame scope.

### Connections across splits

Opt in to connecting a binding's visible definition and references across
ordinary windows of the same frame:

```elisp
(setq quiver-connection-scope 'frame)
;; Optional: activate independent bindings in all visible splits as well.
(setq quiver-window-scope 'visible)
```

Connection scope is separate from activation scope: even with
`quiver-window-scope` set to `selected`, a selected binding can connect to
a visible occurrence in another view or another compatible source file.
The definition may itself be visible only in another split. Prefer placements in the
activation window, preserve local routes, and reuse the remaining arrow
budget for spanning paths. When visible-window activation produces
multiple results for the same qualified definition and connection within
one frame, that frame's selected-first controller owns the native drawing;
other controllers
retain local occurrence highlights. Scrolling, resizing and showing
another already captured document reconcile geometry without new
provider requests. Native failure or absence of a drawable connection
retains window-local highlight fallback. Manual drawing stays local.

Both Eglot and lsp-mode support cross-file endpoints in ordinary local
file buffers already enabled with the same Quiver provider and connected
to the same server/workspace. Frame connection scope explicitly requests
workspace references when the server supports them, alongside local
document highlights where available. Switching between window and frame
scope re-queries these providers because request coverage changes.
The adapters capture compatible open documents before dispatch and flush
their pending changes. Only exact file URIs and round-trip-validated
coordinates from the server are accepted. No files are opened, no names
are matched, and no cross-file highlights are written into another
controller's window. If a document was not open and compatible when the
request began, inspect a new binding or use `M-x quiver-refresh`.

Only visible, single-row endpoints are drawn. The rectangular frame-local
clip can include intervening window UI; routing is not general obstacle
avoidance. Connections between separate top-level frames, remote/virtual
documents and unrelated workspaces are not supported.

To exercise two actual files in a source checkout without installing a
language server, run `make cross-file-demo` in graphical Emacs with Git
and Python 3 available. The demo starts the repository's deterministic
stdio LSP fixture through real Eglot. Click either `linked` identifier
and press F8 to check the acknowledged native cross-file arrow. This is
a development demo, not an installed package dependency.

### Arrow appearance

Adaptive routing prioritizes nearby visible references, removes duplicate
or overlapping endpoint rectangles, and allocates lanes independently
above, below, to the left and to the right of a binding. Source anchors
fan out along the relevant edge, short arcs use smaller bends, and lanes
compress near window edges. If neither appropriate side has enough
clearance, the connection is omitted rather than crossing its endpoint.
Endpoint geometry remains single-row.

For text-aware and crossing-aware routes, opt in:

```elisp
(setq quiver-routing 'obstacle-aware)
```

The obstacle-aware router starts with the same adaptive arrow selection
and considers up to 21 alternative single-cubic routes for each of the
16 nearest admitted references in a route set. It uses actual displayed
glyph rectangles, the strips between window and text edges, other
endpoint rectangles and already chosen paths. It prioritizes endpoint
clearance, fewer text intersections and crossings, reduced stroke
overlap and short paths. A candidate replaces its baseline only when its
sampled score improves; ties retain the baseline. Other references keep
their adaptive lanes, and local routes keep priority over spanning ones.

The sampler is capped at 512 position probes over at most 16 ordinary
windows per route set, with a bounded spatial index and 16 sampled
segments per cubic. Dense text is subsampled; unusual display objects,
unsampled glyphs, the exact arrowhead raster and other sessions' routes
are not fully modeled. Crossing a split boundary may be necessary. This
is a best-effort router, not a guaranteed obstacle-free path finder.
The original adaptive and classic modes are unchanged.

The native renderer scales the open arrowhead with stroke width and limits
it to the available terminal segment and endpoint separation. Its calling
convention is unchanged; rebuild the native module for the improved heads.

Try `make routing-demo` from a source checkout for a dense binding
fixture without a language server. Compare `adaptive`, `obstacle-aware` and `classic` by
setting `quiver-routing` and running `M-x quiver-refresh`. Resize the
window or change the arrow limit to exercise compact lanes.

### Cache and performance

Previously inspected bindings appear immediately when revisited within the
cache lifetime, including when the same buffer is shown in another split.
Edits, narrowing, changes to the visited file or provider, and Eglot
connection changes invalidate results. For cross-document changes Quiver
uses a conservative generation: edits in any Quiver-managed visiting
buffer or a save of any visited file invalidate cached results across the
session. Qualified endpoints additionally retain their target's buffer,
tick, bounds, filename and provider/connection snapshot. Changes in a
target document invalidate dependent drawings and cached results. Unobserved changes (external disk changes, unsaved edits in
unmanaged buffers, server-side changes) are not tracked; expiry bounds
reuse, but an active binding is not periodically refreshed. Failed or
partial requests and nil results are not cached.

Use `M-x quiver-refresh` to discard the cache and reapply settings.
`M-x quiver-performance-diagnostics` reports per-buffer cache hits, misses,
provider requests and last accepted request latency in milliseconds, plus
process-wide native update and no-op counts, active frame/controller/session counts, candidate evaluations,
route-cache hits and glyph probes. Obstacle-aware routing measures
displayed glyphs before looking up its two-entry per-session route cache
(local/expanded inputs); identical measured geometry and style reuse the
chosen curves without rescoring. Native rendering still computes geometry,
but avoids rebuilding paths or touching layers when
curves, style, attachment and backing scale are unchanged. Rebuild the
native module and restart Emacs to get the native optimization. `M-x quiver-mode-diagnostics`, `M-x quiver-renderer-diagnostics`, `M-x quiver-eglot-diagnostics`, and `M-x eglot-events-buffer` help diagnose rendering, normalization and server traffic.

## Emacs Lisp without a language server

On Emacs 31 and later, Quiver can use the built-in `elisp-scope` library
to visualize written local bindings. Add the hook shown above, or run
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

## Status and limitations

Quiver supports native graphical rendering on macOS NS, Linux X11,
Linux Wayland/PGTK and native Windows Emacs. The integrated 0.6.0 features
passed [all 19 CI jobs](https://github.com/vidjuheffex/quiver/actions/runs/49168809717)
(17 test lanes plus planning and result), including real split-spanning
and multi-frame semantic drawings on the Linux and Windows GUI labs.
macOS CI verifies independent native layer trees and module handles;
the graphical NS smoke and two-file Eglot demo are desktop maintainer
checks. The ERT suite includes real Lisp scope tests
(skipped without elisp-scope), plus a real lsp-mode stdio integration test.
See GitHub Actions for the current automated test and build results.

- Automatic annotations default to the selected frame and window, with independent opt-in visible-frame and visible-window scopes. Opt-in frame connection scope can span compatible open documents; no cross-frame arrows. Automatic annotations clear on known graphical application focus loss or when their frame is suspended by minibuffer activation. Manual drawings stay pinned to their target window until cleared or that window stops displaying its buffer.
- Visible, single-row endpoints and adaptive Bézier routing. Opt-in obstacle-aware routing samples displayed text and other routes within a bounded budget; avoidance is not guaranteed.
- On macOS, each drawing owns its own clipped CoreAnimation layer tree and weak view reference. Initial binding uses temporary frame-title matching. X11 binds by the inner window ID.
- Eglot's existing highlighting is unchanged, so it can issue redundant document-highlight requests. Emacs 30's Eglot piggybacks highlighting on hover, while 31 has a separate ElDoc function. Neither inspected version offers a shared snapshot-identified result; Quiver deliberately avoids intercepting those private request paths.
- Stale replies are discarded. Eglot cancellation is logical only; lsp-mode requests additionally use cancellation tokens.
- lsp-mode currently requires version 10's position codecs and one ordinary workspace. It honors explicit UTF-8/16/32 and the protocol's UTF-16 default for Quiver queries, without changing the client's own settings or document synchronization. If a client sends incorrect incremental updates, Quiver cannot repair them.
- Linux X11 uses Cairo and an empty X Shape input region. X Shape 1.1 and TrueColor are required. The default binary renderer uses solid strokes at nonzero opacity. With a compositor and the helper installed, both modes use independent root-level siblings tracked by separate processes. Alpha failure attempts a binary sibling before falling back to the shaped child. The child-only path can still exhibit repaint artifacts on some composited ARGB parents if the helper is unavailable. Picom 12.5's XRender incremental-damage spanning configuration has a documented scrollbar-composition artifact despite correct native source pixels; try GLX or disable incremental damage. See [the X11 development lab](docs/linux-development.md). Very short transient restacking races and other compositors are not covered by the current CI.
- Windows uses an owned, click-through layered window with GDI+ antialiasing and a persistent helper for the active drawing session. GUI CI validates native Emacs 30.2 x64 on Windows Server 2025 at 100%, 125%, and 150% scaling, including installed-renderer input, worker reuse, and automatic recovery after worker termination. The direct probe also passes window lifecycle checks at 100% and live scale changes on one display. Actual mixed-monitor moves, simultaneous multi-frame mixed-DPI transitions, installed-controller recovery during live DPI transitions, native ARM64, and other Windows/Emacs GUI configurations remain unverified. See the [Windows development lab](docs/windows-development.md).
- Native Wayland uses GTK 3 and a uniquely identified EmacsFixed widget. Nested CI validates Weston on Emacs 30.1 and 31.1 at scales 1 and 2, Mutter and KWin on Emacs 30.1, KWin at 150%, and live Mutter 1x/2x frame moves. Non-Wayland PGTK displays, child frames and ambiguous widget hierarchies are rejected; semantic mode falls back to highlights when attachment or updates fail. Full desktop shells, hardware rendering, simultaneous multi-frame mixed-monitor transitions and mixed fractional/integer monitor layouts remain outside the validated matrix.

For GUI lifecycle testing, use visible-window scope and open the same
source buffer in two splits at different bindings. Switch selection,
replace one split with a different buffer, and delete a split while a
semantic request is pending. The eligible sibling should retain its
drawing. Switch to another GUI frame, focus another application, enter
and leave the minibuffer, and close the frame showing arrows. With visible-frame scope, verify independent drawings persist while switching between Emacs frames; hidden/deleted frames and genuine app focus loss should retire only the affected owners. Eligible cached bindings should resume.
Batch tests cover controller transitions; the X11 GUI lab also verifies
real application focus changes, and the Linux/Windows labs exercise
physical input and independent native lifecycle. Run the graphical NS
smoke for real macOS split-window validation.

See the implementation for the renderer, controller, provider and native module contracts. Quiver is language-agnostic when using either LSP adapter: the accuracy of arrows depends on the server's definition and occurrence responses.

## Linux renderer development

The graphical renderer contract is in `quiver-renderer.el`; native NS, X11 and PGTK modules now use independent drawing handles. Rebuild these modules and restart Emacs when updating from the old singleton ABI. The Linux X11 adapter binds by native window ID, uses a separate checked XCB connection for the child, and can use a compositor-owned ARGB sibling through the optional C helper. See [Linux GUI development](docs/linux-development.md) for the isolated Docker desktop and graphical tests.

The [Wayland/PGTK lab](docs/wayland-development.md) builds the installed native GTK renderer and runs graphical integration checks on Emacs 30 and 31.

## Package development

The proposed MELPA recipe is in [`packaging/melpa/quiver`](packaging/melpa/quiver). It includes the native source and build script but no binaries, tests, or development documentation. MELPA availability is not implied by this recipe. `make package-lint` requires package-lint; `make melpa-smoke` requires package-build and tests the recipe's file list and both snapshot and tagged package builds in an isolated temporary checkout. See [release checklist](docs/releasing.md) for the remaining publication and upstream submission steps.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
