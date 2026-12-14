# Configuration and troubleshooting

[Back to Quiver](../README.md)

Use `M-x customize-group RET quiver RET` to browse the available settings.
The default configuration follows point in the selected window, with adaptive
routing and a native renderer when available.

## Settings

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
it to the available terminal segment and endpoint separation.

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
