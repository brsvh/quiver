# Changelog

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
