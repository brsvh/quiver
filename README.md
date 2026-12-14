# Quiver

DrRacket-style binding arrows for Emacs.

Quiver draws arrows between a definition and its references as you move point
through your code. It uses semantic information rather than matching names, so
two variables called `x` in different scopes stay separate.

![Quiver in action in a Scheme buffer](docs/quiver-demo.gif)

*Scheme, using Eglot and the [Ocotillo language server](https://github.com/vidjuheffex/ocotillo).*

Quiver works with Eglot and lsp-mode, and with Emacs Lisp directly on Emacs 31
or later. Native arrows work on macOS (NS), Linux (X11 and Wayland/PGTK),
and Windows. In a terminal, or without a native renderer, Quiver highlights
bindings instead. No patched Emacs needed.

## Installation

Requires Emacs 30.1 or later (31 for built-in Emacs Lisp analysis).

```elisp
(unless (package-installed-p 'quiver)
  (package-vc-install "https://github.com/vidjuheffex/quiver"))

(add-hook 'eglot-managed-mode-hook #'quiver-eglot-setup)
(add-hook 'emacs-lisp-mode-hook #'quiver-elisp-setup)
```

If you use lsp-mode 10 or later instead of Eglot:

```elisp
(add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode-setup)
```

For graphical arrows, install the [build prerequisites](docs/installation.md#native-renderer)
for your platform, then run `M-x quiver-build-native`. After a successful
first build, run `M-x quiver-refresh`. Restart Emacs if you rebuilt a
loaded native module.

See [installation](docs/installation.md) for straight.el, manual setup, and upgrades.

## Usage

Open a buffer managed by your language server (or an Emacs Lisp buffer on
Emacs 31+) and move point onto a definition or reference. For an already-managed
buffer, run `M-x quiver-eglot-enable`, `M-x quiver-lsp-mode-enable`, or
`M-x quiver-elisp-enable`, as appropriate. Use `M-x quiver-mode` to toggle
annotations.

By default, Quiver draws in the selected window. To enable mouse hover,
arrows across splits and files, independent drawings in visible frames,
and routing that tries to avoid text:

```elisp
(setq quiver-activation 'both
      quiver-frame-scope 'visible
      quiver-window-scope 'visible
      quiver-connection-scope 'frame
      quiver-routing 'obstacle-aware)
```

Each option is independent. Use `M-x customize-group RET quiver RET` to
explore the settings, including arrow colors, width, and opacity.

## Documentation

- [Installation and native builds](docs/installation.md)
- [Configuration and troubleshooting](docs/configuration.md)
- [Semantic providers and drawing API](docs/providers.md)
- [Development and testing](docs/development.md)
- [Changelog](CHANGELOG.md)

## License

[GPL-3.0-or-later](LICENSE).
