# Multi-window arrows (0.5.0 development record)

## Scope

Independent semantic annotations in ordinary Emacs windows, including
two splits displaying the same buffer at different points. Each window
owns its query, accepted binding, highlights, geometry and eventual
native resources. A query is still restricted to its own document;
cross-file arrows and arrows spanning two window clips are not part of
this milestone. No changes to provider interfaces are needed.

The initial target policy remains the selected ordinary window. Introduce
simultaneous visible-window activation only after native lifetime
isolation is verified. Keep the existing selected-window default; make
multi-window annotation opt-in. Point activation can use each window's
own point without selecting it. Hover remains selected-window-only in
the first implementation, and the combined mode follows point in
other eligible windows.

## Work sequence

1. **Window-scoped semantic controllers.** Replace the global active
   controller with an identity-checked window registry. Reconcile
   target snapshots, independently cancel retired requests, preserve
   window-specific highlights, and keep document caching shared.
   Test two actual Emacs splits with a private expanded target policy,
   including late delivery, independent edits and buffer disable.
   The public behavior and native singleton remain unchanged.
2. **Window-scoped drawing sessions.** Give each session explicit
   ownership of its geometry, markers, timers and status callbacks.
   Provide targeted teardown and preserve the existing manual API's
   replacement semantics. Add a compatibility path for singleton
   backends while migrating them; never clear another session's surface.
3. **Independent native resources.** Extend native contracts to own
   opaque surface handles rather than mutable process-global drawing
   state, or a frame-level batch with an independently clipped entry
   for each window. Choose the representation per backend only after
   inspecting its ownership model. Keep pixel clipping, no activation,
   DPI tracking, input and compositing guarantees. Migrate NS, X11
   (binary and alpha), PGTK and Win32 with real GUI coverage.
4. **Enable multi-window policy.** Expose an opt-in window scope for
   visible managed splits in the focused frame. Preserve selected-only
   behavior by default. Each window uses its own point and semantic
   controller, reuses shared document results and owns its native
   recovery state. Define focus, minibuffer, hover, manual drawing and
   frame-deletion behavior explicitly. Bound per-window work and avoid
   idle provider requests for unchanged bindings.
5. **Validate and release.** Test two and three splits, same/different
   buffers, independent scrolling/resizing, closing/replacing splits,
   editing, focus and worker failure. Native GUI tests must show
   simultaneous arrows without spill across clips; a failed backend
   may fall back only in the affected window. Run the existing complete
   CI matrix, then prepare 0.5.0 metadata.

Multiple simultaneously focused top-level frames are a separate
extension. The first target is multiple ordinary windows in one
focused frame, not an uncontrolled expansion to every open frame.

### Drawing session milestone

The Lisp drawing registry and per-session redraw/geometry timers replace the
single drawing owner. The public manual draw still replaces all existing
arrows. Internal attachment is non-destructive and accepts concurrent
sessions only when their renderer descriptor provides an independent
instance factory. Existing native backends remain singleton descriptors
until individually migrated; selected-window policy is unchanged.

### Windows backend migration

The Win32 descriptor now creates a separate Lisp worker object and native
process for every drawing session. Process filters, sentinels, acknowledgements,
deadlines, diagnostics and cleanup are instance-local. The existing native
helper protocol and per-process ownership are unchanged. The GUI lab checks
two installed workers in disjoint clips of the same real frame at all three
existing scales, verifies both against the reference raster, clicks both
splits, changes one instance's style without updating the other, and clears
one without affecting its sibling. Public automatic activation remains
selected-window-only until the other backends and controller policy migrate.

### Linux X11 backend migration

The binary X11 module now owns resources through opaque per-session native
handles. The alpha factory owns a separate worker and binary child for each
session; a worker failure can only fall back to its own child. Root-sibling
tracking accepts a contiguous overlay group for the actual WM owner so
simultaneous helpers do not continuously restack one another. The X11 GUI
lab exercises binary, composited binary, alpha, and compositor-free alpha
fallback with two independent splits. The native module must be rebuilt and
Emacs restarted after updating from the old singleton ABI. Public automatic
activation still targets only the selected window.

The binary X11/Picom split test exposed a parent-composition defect that
conditional stacking and explicit parent damage did not reliably repair.
The composited path now shares the root-sibling helper in either binary
or alpha mode. The solid mode preserves the existing binary coverage
threshold, and a shaped child remains available without the helper or
compositor. This changes native placement, not the user's stroke mode.

### Native Wayland backend migration

PGTK now uses an opaque handle for each drawing. Each handle owns its
clip, cached curves, geometry generation, weak widget pointer and GTK
signal connections; callbacks receive their exact owning handle. Several
nonoverlapping clips may paint in the same EmacsFixed draw-after phase.
Explicit clear disconnects only that handle, and the GC backstop retires
abandoned state before scheduling GUI-thread cleanup. Existing Wayland
and mixed-DPI fixtures use instance inspection and still test independent
widget destruction and real binding loss. The single-output integration
suite additionally exercises simultaneous splits with pixel, physical
input, independent style, scroll and targeted-clear checks. Rebuild the
PGTK module and restart Emacs for the new private ABI. Public semantic
activation remains selected-window-only until the policy migration.

### macOS NS backend migration

Each drawing now owns a weak EmacsView reference, an independent clipped
CoreAnimation layer tree and its numeric path cache. The module exposes
opaque ARC-owned handles; explicit teardown removes only that handle's
layer tree, and abandoned layers are removed on the AppKit main queue.
The geometry watcher checks attachment, backing scale and native bounds.
The headless native test uses the production layer update code to verify
sibling ownership, clipping geometry, deduplication, independent style
changes, scale and layer replacement, weak references and teardown.
The batch module test exercises the real opaque handle ABI. The existing
macOS CI uses headless Emacs; the new `make ns-gui-smoke` is an interactive
real-NS test and must be run on a graphical Mac to verify actual pixels and
input. No claim of automated graphical validation is made. Rebuild and
restart Emacs for the new private ABI.

### Public activation policy

`quiver-window-scope` defaults to `selected`; set it globally to `visible`
to follow independent points in all managed ordinary windows of the
selected focused frame. GUI hover remains selected-window-only, and
combined mode follows point in the other windows. Automatic native
sessions obey the scope, while manual sessions remain pinned. A manual
`quiver-draw` replaces existing native surfaces and reserves the native
renderer until cleared; automatic controllers retain their accepted
results and highlight fallback, resuming without provider requests.
Native retry admission now checks the target slot and independence of
other automatic sessions rather than requiring an empty registry.
Changing scope, focus or minibuffer state retires only ineligible
controllers. `quiver-refresh` clears caches for the eligible window
scope. Unit tests exercise the public policy and independent recovery;
full native semantic integration and release validation follow.

### End-to-end public-scope verification

The existing real X11, PGTK and Windows simultaneous pixel fixtures now
acquire both surfaces through public `quiver-mode` and visible scope,
using a deterministic range provider, real idle timers, acknowledged
native rendering and public mode disable. The strict original pixel
comparisons remain. Native Windows termination and PGTK binding loss
additionally exercise fallback and recovery in an unselected split,
with the selected sibling continuously ready and the same accepted
result, without extra semantic queries. X11 alpha worker loss still
checks independent solid fallback, and X11 adds a same-document case
with separate bindings, scope switches, cache reuse and split deletion.
The graphical NS smoke uses the public scope and F8 for stage transitions
so the minibuffer does not suspend its controllers. Its real desktop
pixel/input validation remains a maintainer check. Full CI is required
before the release metadata is prepared.

### Input and focus reconciliation regression

The first end-to-end run exposed missing semantic scroll notifications;
the geometry could hide an arrow while the accepted binding stayed stale.
Scroll hooks now queue the same coalesced semantic observer as other
window changes. The next X11 run logged temporary focus-out notifications
on every physical press, with focus returning after release. Both semantic
controllers were being destroyed even though their points remained within
accepted bindings. Emacs documents that asynchronous focus events can
oscillate; on X11 the EWMH active-client WINDOW property now corroborates
the reported focus state during such transitions. An isolated local
Xvfb/Openbox input-grab experiment verified that the active client stays
unchanged across grab notifications but changes on real application
activation. If the property is unavailable or invalid, it cannot override
reported focus loss. A single coalesced recheck runs only while the two
signals disagree; it detects subsequent genuine focus loss and stops
when the state settles or mode is disabled. CI retains the original
physical click and ownership assertions and additionally switches to an
external X client and back, requiring complete native cleanup and cached
restoration without provider queries. The complete Emacs GUI regression passed in all four X11 scenarios.

The release CI subsequently failed in the alpha scenario: Emacs and the
WM both reported focus loss, but the two semantic controllers remained
registered. The conditional recheck could not help if no observation
occurred during the transition. A single 500 ms X11 activity watch now
runs only while the selected X11 frame displays a managed document, even
when that frame is unfocused. It compares effective activity with the
last semantic observation and performs no semantic work on unchanged
focused ticks. Focus hooks remain the immediate path, and the existing
EWMH corroboration still protects temporary input grabs. The watch stops
when the relevant frame/documents are no longer displayed or the last
managed buffer is disabled. The unit test simulates lost notifications
on both loss and return; the actual GUI focus and cached restoration
assertions remain required. Release CI must validate this correction.

### Release preparation

PR #27 completed the end-to-end public-scope validation. Its
[final CI run](https://github.com/vidjuheffex/quiver/actions/runs/49093752336)
passed all 17 jobs, including genuine X11 application switching and cached
restoration, background-split worker recovery at all three Windows scales,
and Wayland semantic split recovery including fractional output. Package
lint reported zero errors and zero warnings. The macOS native layer and
module ABI tests passed on both configured Emacs versions. Real NS desktop
smoke testing remains a maintainer release check. Version 0.5.0 preserves
the selected-window default and requires a rebuild/restart for updated
NS/X11/PGTK modules. The historical sections above describe intermediate
milestones, not current feature restrictions.
