# Changelog

## 0.6.1

- Fix [#44](https://github.com/vidjuheffex/quiver/issues/44). On Wayland,
  arrows continue to draw in the parent frame when a completion popup
  or another child frame is visible or hidden. Run `M-x quiver-build-native`
  and restart Emacs to pick up the PGTK fix.
- `M-x quiver-renderer-diagnostics` reports the selected window's automatic
  rendering error when no arrow session could be created.

## 0.6.0

### Connections across windows and files

- Opt in with `(setq quiver-connection-scope 'frame)`. Connect visible
  endpoints in ordinary windows of one top-level frame, including
  different compatible open source files. Local placement and arrow
  budgets retain priority; scrolling and resizing reuse semantic results.
- Eglot and lsp-mode preserve Location, LocationLink and reference
  identities and validate each destination's revision, URI, connection
  and position encoding. Frame scope can request workspace references.
  Existing cons-range providers remain compatible; qualified locations
  are available through `quiver-document-snapshot` and
  `make-quiver-location`.
- No automatic file opening, spelling-based binding guesses, offscreen
  endpoints, cross-OS-window curves or changes to the manual drawing API.
  Unavailable or unverified destinations retain local highlight fallback.

### Optional obstacle-aware routing

- Set `quiver-routing` to `obstacle-aware` for bounded cubic alternatives
  scored against sampled displayed glyphs, window edges, endpoints and
  other paths. Adaptive remains the default, and classic is unchanged.
- Deterministic budgets, measured-geometry route reuse, and diagnostics
  for candidate evaluations, glyph probes and route-cache hits.
- The integrated geometry fixtures reduced one blocked route from
  112.5 to 64 logical pixels with zero remaining obstacle hits, and a
  dense five-reference fixture from two crossings to zero. This is
  best-effort sampled avoidance, not a guarantee of clear paths.
  Initial dense optimization is more expensive than adaptive routing;
  identical measured geometry avoids rescoring.

### Independent top-level frames

- Set `quiver-frame-scope` to `visible` to retain independent drawings
  in visible ordinary frames on the selected graphical terminal while
  Emacs has application focus. Window scope applies inside each frame.
  Background combined-mode windows follow point, not hover.
- Frame-local ownership, native clips and recovery, including the same
  semantic binding displayed in different frames. One shared focus
  observer preserves owners through asynchronous handoffs. Hidden or
  deleted frames retire independently; confirmed application focus
  loss retires automatic drawings and cached bindings can resume.
- Minibuffer activity in visible-frame scope suspends the originating
  frame and minibuffer host. Separate graphical terminals and text
  terminals are not pooled. The selected-frame policy remains default.

### macOS stability

- Correct a native-state timer crash involving an invalid Objective-C
  autorelease-pool token during Emacs event processing. The NS module
  uses the host pool lifetime and snapshots native state before building
  Lisp results. Native ABI and rendering behavior remain unchanged.
- Regression tests exercise host pool rotation and Lisp reentry.

### Upgrading

Emacs 30.1 remains the minimum version. Existing provider hooks,
selected-frame/window defaults and NS/X11/PGTK native interfaces are
unchanged from 0.5.x. On macOS rebuild the module and restart Emacs for
the stability correction. Windows visible-frame mode requires the version 2
helper; clear active arrows and run `M-x quiver-build-native`. The old
version 1 helper remains usable with selected-frame scope. Native
compilation is never automatic.

### Validation and limits

The integrated milestones passed [all 19 CI jobs](https://github.com/vidjuheffex/quiver/actions/runs/49168809717),
including native split-spanning, obstacle-aware X11 drawing, independent
top-level frame lifecycle on Linux and Windows, physical input, real
Windows 100/125/150% scaling, the existing live DPI probes, ERT,
real lsp-mode cross-file transport and source-only archive installation.
Package-lint reported zero errors and warnings. The [release preparation
run](https://github.com/vidjuheffex/quiver/actions/runs/49171584181)
passed all 19 jobs. The subsequent [NS stability fix](https://github.com/vidjuheffex/quiver/pull/40)
passed both macOS lanes, including the pool-rotation regression.
The maintainer reported successful graphical NS and cross-file smoke
checks and confirmed the corrected cross-file demo worked.
See [release validation](docs/releasing.md).

Picom 12.5 XRender incremental-damage spanning can corrupt final
scrollbar composition while both native source buffers are correct.
XRender full repaint and GLX incremental paths retain strict pixel
coverage. See the [X11 lab](docs/linux-development.md) for reproduction
and workaround. Simultaneous multi-frame mixed-monitor moves, every
physical desktop configuration and cross-frame arrows are outside the
validated feature set.

## 0.5.0

### Multiple visible windows

- Opt in with `(setq quiver-window-scope 'visible)` to annotate the
  independent editing points of managed ordinary splits in the selected,
  focused frame, including two views of the same document.
- Selected-window scope remains the default. GUI hover remains limited
  to the selected window; combined activation follows point in the
  other splits. Terminal frames use point and highlighting.
- Window-scoped semantic controllers, markers, highlights, drawing
  sessions, timers and cancellation, with a shared document cache.
  Independent native recovery reuses the accepted semantic result
  without querying the provider again or retiring sibling drawings.
- Manual drawing retains its replace-all behavior and takes precedence
  over automatic native drawing. Automatic annotations retain fallback
  highlights and can resume after the manual drawing clears.
- Programmatic scrolling reconciles semantic bindings. X11 focus handling
  distinguishes transient input grabs from genuine application switches.
  A single scoped activity watch reconciles missed focus notifications
  without querying providers during unchanged focused ticks.

### Native rendering

- Independent clipped CoreAnimation layer trees on macOS NS, XCB child
  surfaces and compositor workers on Linux X11, GTK draw-after bindings
  on native Wayland/PGTK, and persistent workers on Windows.
- On composited X11, solid binary strokes use the independent root-sibling
  helper when available, avoiding the shaped-child repaint corruption
  observed under Picom. Binary coverage and the compositor-free shaped
  child remain available. Alpha worker failure can fall back to a solid
  sibling without disturbing the other drawing.
- NS native state inspection detects lost attachment and changed backing
  geometry. Native module cleanup is scoped to the owning handle.

### Upgrading

The private macOS NS, X11 and PGTK module interfaces have changed.
Update the Lisp package, run `M-x quiver-build-native`, wait for successful
compilation, and restart Emacs. Rebuild the optional X11 compositor
helper as part of the same build. On Windows clear active arrows before
rebuilding the helper; its wire protocol is unchanged. No compiler runs
automatically. An unavailable or incompatible native renderer continues
to use semantic highlights. Existing provider interfaces and the Emacs
30.1 minimum version are unchanged.

### Validation and limits

The integrated feature passed [all 17 CI jobs](https://github.com/vidjuheffex/quiver/actions/runs/49093752336)
before release preparation. The real X11 GUI lab covers uncomposited
binary, composited binary, alpha and compositor-free fallback, including
same-document split ownership, physical clicks, scope switches, genuine
application focus loss/return, cache reuse and window deletion.
The Wayland matrix exercises simultaneous semantic drawings on Weston,
Mutter and KWin, integer and fractional scaling, scrolling, native
binding loss and independent recovery; the existing live mixed-DPI test
also passes. The Windows semantic split suite passes at real 100%, 125%
and 150% scaling, including termination and recovery of an unselected
split's worker while its sibling retains the same native window and
acknowledged drawing.

macOS CI exercises the production CoreAnimation layer updater and opaque
module handle ABI in headless tests. Real graphical NS attachment, pixels
and input still require the desktop smoke in `make ns-gui-smoke`.
The Linux desktop labs use nested or virtual software-rendered displays;
Windows uses native Emacs 30.2 x64 on Windows Server 2025. These checks
do not establish coverage of every physical desktop, compositor or DPI
configuration. Visible-window scope is limited to one selected frame;
cross-document arrows, arrows spanning split boundaries and simultaneous
top-level frames remain outside this release.

## 0.4.0

- Native Windows arrows using a standalone Win32 layered-window helper,
  with GDI+ antialiasing, physical DPI mapping and click-through input.
- Persistent numbered draw/hide protocol, acknowledged asynchronous
  updates, and semantic fallback/recovery on helper failure.
- Explicit PowerShell/MSVC build path and source-only package recipes.
  Windows does not require an Emacs dynamic module, module header,
  Bash, Python runtime, or additional graphics libraries.
- Real Windows GUI checks cover transparency, physical click-through,
  frame tracking and occlusion, minimize/restore, resize invalidation,
  frame destruction and owner-process cleanup.
- Real 100%, 125%, and 150% desktop scaling checks, including live
  150% to 125% to 150% reattachment on the same Emacs frame in the
  direct native probe. The installed renderer is tested at all three
  scales, including persistent worker updates and recovery after
  deliberate worker termination without another semantic query.

All seventeen CI jobs passed for the integrated renderer, including
macOS, Linux X11, Wayland, semantic providers and source-only package
installation. Native Windows GUI validation uses official GNU Emacs
30.2 x64 on a Windows Server 2025 hosted desktop. Physical mixed-monitor
moves, the complete lifecycle suite at high DPI, automatic recovery
during live DPI changes through the installed controller, and native
ARM64 remain outside the validated matrix. Other Windows and Emacs
versions have not yet been exercised by the Windows GUI lab.
Emacs 30.1 remains the minimum supported package version. Terminals,
unsupported frames and unavailable native renderers use highlights.

## 0.3.1

- Refresh native PGTK geometry when GTK's backing scale changes even if
  the Emacs window's logical dimensions do not. The session-scoped
  geometry watcher also handles native invalidation and is cancelled
  during cleanup.
- Semantic auto mode now falls back to highlights after native update
  or geometry inspection failures and retries attachment with bounded
  backoff. Successful recovery reuses the current semantic result
  without an additional provider query.
- Nested Wayland coverage includes Mutter and KWin, real KWin 150%
  output scaling and live Mutter mixed-DPI frame moves.
- Real native binding-loss and recovery tests verify that highlights
  remain available and arrows return without another semantic query.

All fourteen CI jobs passed for the recovery implementation, including
the existing macOS, X11, semantic-provider and packaging tests.
Wayland coverage is based on nested software-rendered compositor
sessions; full desktop shells, physical GPU/display hardware,
non-fullscreen frame moves and combined fractional/integer monitor
layouts remain outside the validated matrix. Recovery handles
recoverable native operation errors, not process crashes.

## 0.3.0

- Native Wayland/PGTK arrows with Cairo antialiasing and opacity in GTK's
  existing paint context, without a separate input window or patched Emacs.
- Explicit PGTK builds using GTK 3 and Cairo; automatic renderer selection
  and the existing semantic highlighting fallback.
- Real native Wayland GUI tests on Emacs 30.1 and 31.1 at scales 1 and 2,
  including scrolling, split/frame lifecycle, pixel blending and input.
- Package recipes include the native PGTK source; the GUI tests exercise
  the same renderer and explicit build path as installed packages.
- X11 alpha helper revalidates inconsistent tracking snapshots before
  retiring an overlay.

Wayland support is validated on Weston with Emacs 30.1 and 31.1 at integer
scales 1 and 2. Other compositors, fractional scaling and ordinary
non-fullscreen frame resizing remain unverified. The minimum supported
Emacs version remains 30.1; native rendering remains optional.

## 0.2.0

- Shared platform renderer interface; unchanged macOS module ABI.
- Linux X11 graphical arrows with Cairo, X Shape click-through regions and a compositor-compatible shaped-window backend.
- Optional smooth, translucent ARGB arrows using a separate native C/Cairo helper, with automatic shaped-window fallback.
- Explicit Linux native builds via `quiver-build-native`, optional alpha build dependencies, and updated package recipes.
- Graphical Linux Docker lab and pixel-level tests for input passthrough, blending, movement, stacking, occlusion and cleanup.
- Emacs 30.1+ remains supported. Wayland/PGTK and Windows continue to use highlighting.

The default X11 backend is binary. Select `quiver-x11-rendering` as `alpha`
to enable the smooth renderer. Native composited testing currently covers
Xvfb/Openbox/Picom, not every Linux desktop.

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
