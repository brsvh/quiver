;;; quiver-package-smoke.el --- Isolated package-vc installation smoke test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'package-vc)

(let* ((checkout (file-name-directory
                  (directory-file-name
                   (file-name-directory load-file-name))))
       (home (make-temp-file "quiver-package-smoke-" t))
       (user-emacs-directory (file-name-as-directory home))
       (package-user-dir (expand-file-name "elpa" home))
       (package-archives nil)
       (package-native-compile nil)
       (package-vc-allow-build-commands nil)
       (package-selected-packages nil)
       (package-alist nil)
       (package-activated-list nil))
  (unwind-protect
      (progn
        (make-directory package-user-dir t)
        (package-vc-install-from-checkout checkout "quiver")
        (unless (and (autoloadp (symbol-function 'quiver-mode))
                     (autoloadp (symbol-function 'quiver-eglot-setup))
                     (autoloadp (symbol-function 'quiver-build-native)))
          (error "Quiver package autoloads not installed"))
        (require 'quiver-build)
        (quiver-build--script quiver--directory)
        (require 'quiver-eglot)
        (unless (and (featurep 'quiver-mode)
                     (not (featurep 'quiver-native)))
          (error "Optional native renderer loaded unexpectedly"))
        (message "Quiver package-vc smoke test passed"))
    ;; Delete the temporary package directory, not the symlinked checkout.
    (delete-directory home t)))
