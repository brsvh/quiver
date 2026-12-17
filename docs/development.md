# Development and testing

[Back to Quiver](../README.md)

The core is Emacs Lisp, with optional native renderers for macOS NS, Linux
X11, Wayland/PGTK, and Windows. Start with the source checkout and
[build instructions](installation.md).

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
CoreAnimation layer trees and module registration on macOS. The separate NS
GUI lane installs a graphical GNU Emacs and exercises actual WindowServer
screenshots, split and spanning arrows, viewport changes and independent
frame lifecycle. See the [macOS GUI lab](#macos-gui-lab). The interactive
`make ns-gui-smoke` remains available for physical mouse and desktop checks.

## Platform notes and limitations

See [GitHub Actions](https://github.com/vidjuheffex/quiver/actions) for current
automated test results. The GUI labs exercise split-spanning and multi-frame
drawings on Linux, Windows and macOS. The interactive graphical NS smoke and
two-file Eglot demo remain useful desktop maintainer checks.

- Automatic annotations default to the selected frame and window, with independent opt-in visible-frame and visible-window scopes. Opt-in frame connection scope can span compatible open documents; no cross-frame arrows. Automatic annotations clear on known graphical application focus loss or when their frame is suspended by minibuffer activation. Manual drawings stay pinned to their target window until cleared or that window stops displaying its buffer.
- Visible, single-row endpoints and adaptive Bézier routing. Opt-in obstacle-aware routing samples displayed text and other routes within a bounded budget; avoidance is not guaranteed.
- On macOS, each drawing owns its own clipped CoreAnimation layer tree and weak view reference. Initial binding uses temporary frame-title matching. X11 binds by the inner window ID.
- Eglot's existing highlighting is unchanged, so it can issue redundant document-highlight requests. Emacs 30's Eglot piggybacks highlighting on hover, while 31 has a separate ElDoc function. Neither inspected version offers a shared snapshot-identified result; Quiver deliberately avoids intercepting those private request paths.
- Stale replies are discarded. Eglot cancellation is logical only; lsp-mode requests additionally use cancellation tokens.
- lsp-mode currently requires version 10's position codecs and one ordinary workspace. It honors explicit UTF-8/16/32 and the protocol's UTF-16 default for Quiver queries, without changing the client's own settings or document synchronization. If a client sends incorrect incremental updates, Quiver cannot repair them.
- Linux X11 uses Cairo and an empty X Shape input region. X Shape 1.1 and TrueColor are required. The default binary renderer uses solid strokes at nonzero opacity. With a compositor and the helper installed, both modes use independent root-level siblings tracked by separate processes. Alpha failure attempts a binary sibling before falling back to the shaped child. The child-only path can still exhibit repaint artifacts on some composited ARGB parents if the helper is unavailable. Picom 12.5's XRender incremental-damage spanning configuration has a documented scrollbar-composition artifact despite correct native source pixels; try GLX or disable incremental damage. See [the X11 development lab](linux-development.md). Very short transient restacking races and other compositors are not covered by the current CI.
- Windows uses an owned, click-through layered window with GDI+ antialiasing and a persistent helper for the active drawing session. GUI CI validates native Emacs 30.2 x64 on Windows Server 2025 at 100%, 125%, and 150% scaling, including installed-renderer input, worker reuse, and automatic recovery after worker termination. The direct probe also passes window lifecycle checks at 100% and live scale changes on one display. Actual mixed-monitor moves, simultaneous multi-frame mixed-DPI transitions, installed-controller recovery during live DPI transitions, native ARM64, and other Windows/Emacs GUI configurations remain unverified. See the [Windows development lab](windows-development.md).
- Native Wayland uses GTK 3 and a uniquely identified EmacsFixed widget. Nested CI validates Weston on Emacs 30.1 and 31.1 at scales 1 and 2, Mutter and KWin on Emacs 30.1, KWin at 150%, and live Mutter 1x/2x frame moves. Parent frames can host child frames. Quiver rejects direct drawing in child frames, non-Wayland PGTK displays and ambiguous widget hierarchies. Semantic mode falls back to highlights when attachment or updates fail. Full desktop shells, hardware rendering, simultaneous multi-frame mixed-monitor transitions and mixed fractional/integer monitor layouts remain outside the validated matrix.

For GUI lifecycle testing, use visible-window scope and open the same
source buffer in two splits at different bindings. Switch selection,
replace one split with a different buffer, and delete a split while a
semantic request is pending. The eligible sibling should retain its
drawing. Switch to another GUI frame, focus another application, enter
and leave the minibuffer, and close the frame showing arrows. With visible-frame scope, verify independent drawings persist while switching between Emacs frames; hidden/deleted frames and genuine app focus loss should retire only the affected owners. Eligible cached bindings should resume.
Batch tests cover controller transitions; the X11 GUI lab also verifies
real application focus changes, and the Linux/Windows labs exercise
physical input and independent native lifecycle. The NS GUI lab exercises
real native presentation and frame lifecycle; physical mouse input and
external application focus remain manual NS checks.

See the implementation for the renderer, controller, provider and native module contracts. Quiver is language-agnostic when using either LSP adapter: the accuracy of arrows depends on the server's definition and occurrence responses.

## macOS GUI lab

Run on an unlocked graphical macOS desktop with an unpatched NS Emacs app,
Xcode command line tools, Python 3, and screen capture permission for the
launching terminal (the hosted runner supplies its own permissions):

```sh
bash dev/macos/run-gui.sh /Applications/Emacs.app /tmp/quiver-ns
```

The lab builds the installed native module, captures actual WindowServer
window pixels (not a drawing reconstructed from Lisp), checks cyan stroke
coverage against the computed curves and clips, checks clearing/restoring
and sibling isolation, and runs the common graphical frame lifecycle fixture.
The PNGs, geometry JSON and logs are retained on failure. The current CI lane
checks the runner’s actual backing scale; it does not establish coverage of
both 1x and 2x displays or mixed-monitor moves. Screen capture or GUI setup
failure is a hard failure, never a skipped or simulated visual test.

## Linux renderer development

The graphical renderer contract is in `quiver-renderer.el`; native NS, X11 and PGTK modules now use independent drawing handles. Rebuild these modules and restart Emacs when updating from the old singleton ABI. The Linux X11 adapter binds by native window ID, uses a separate checked XCB connection for the child, and can use a compositor-owned ARGB sibling through the optional C helper. See [Linux GUI development](linux-development.md) for the isolated Docker desktop and graphical tests.

The [Wayland/PGTK lab](wayland-development.md) builds the installed native GTK renderer and runs graphical integration checks on Emacs 30 and 31.

## Package development

The proposed MELPA recipe is in [`packaging/melpa/quiver`](../packaging/melpa/quiver). It includes the native source and build script but no binaries, tests, or development documentation. MELPA availability is not implied by this recipe. `make package-lint` requires package-lint; `make melpa-smoke` requires package-build and tests the recipe's file list and both snapshot and tagged package builds in an isolated temporary checkout. See [release checklist](releasing.md) for the remaining publication and upstream submission steps.

See also [multi-window development](multi-window-development.md).
