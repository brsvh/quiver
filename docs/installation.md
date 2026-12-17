# Installation

[Back to Quiver](../README.md)

Quiver requires Emacs 30.1 or later. The built-in Emacs Lisp provider
requires Emacs 31; the lsp-mode adapter requires lsp-mode 10 or later.
Eglot and lsp-mode use your existing language server.

The Lisp package works without any native build tools. Build the optional
renderer for graphical arrows; otherwise Quiver highlights bindings.

## Package managers

### Built-in package.el (Emacs 30+)

```elisp
(unless (package-installed-p 'quiver)
  (package-vc-install "https://github.com/vidjuheffex/quiver"))

(add-hook 'eglot-managed-mode-hook #'quiver-eglot-setup)
(add-hook 'emacs-lisp-mode-hook #'quiver-elisp-setup)
```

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

For lsp-mode, add `(lsp-managed-mode . quiver-lsp-mode-setup)` to the
`:hook` list or use:

```elisp
(add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode-setup)
```

See [providers](providers.md) for enabling and disabling the adapters.

## Native renderer

Install the build tools for your graphical Emacs:

- **macOS (NS):** Xcode command-line tools.
- **Linux (X11, Debian/Ubuntu):** `build-essential pkg-config libcairo2-dev libxcb1-dev libxcb-shape0-dev libxcb-damage0-dev libxcb-xfixes0-dev`.
- **Linux (Wayland/PGTK, Debian/Ubuntu):** `build-essential pkg-config libgtk-3-dev libcairo2-dev`.
- **Windows (native Windows 10/11 x64 Emacs):** Visual Studio Build Tools with the Desktop development with C++ workload.

On macOS and Linux, Emacs must support dynamic modules and have a matching
`emacs-module.h` available. If the header cannot be detected, set
`quiver-native-header-directory` to its directory.

Run `M-x quiver-build-native`. The build runs in a compilation buffer.
Once it succeeds, run `M-x quiver-refresh` for a first build, or restart
Emacs if an older module was already loaded.

The macOS and Linux build selects the architecture and ABI of your running
Emacs. Linux chooses X11 or PGTK using Emacs's compiled features, not your
shell's display variables. Wayland uses antialiased Cairo drawing; it does
not need an X11 helper or an alpha setting.

Windows builds a standalone `quiver-win32-helper.exe` beside the package
using PowerShell and the x64 compiler. It does not require dynamic-module
support, an Emacs module header, Bash, Python, or extra graphics libraries.

Quiver never starts a compiler automatically or installs dependencies.
Rebuild if a package upgrade removes the compiled module or helper. On
Windows, clear active arrows before rebuilding the helper; no Emacs restart
is necessary after rebuilding that executable.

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

## Upgrading

**Wayland users upgrading to 0.6.1** should run `M-x quiver-build-native`
and restart Emacs to pick up the fix for arrows disappearing after a
child frame opens.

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

## Manual checkout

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
