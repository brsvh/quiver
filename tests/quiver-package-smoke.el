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
        ;; Installing can itself load Lisp during byte compilation.  Check
        ;; activation in a fresh process, without the source tree on load-path.
        (with-temp-buffer
          (let* ((form
                  `(progn
                     (require 'package)
                     (setq user-emacs-directory ,user-emacs-directory
                           package-user-dir ,package-user-dir
                           package-archives nil
                           package-native-compile nil)
                     (package-initialize)
                     (dolist (command '(quiver-mode quiver-eglot-setup
                                       quiver-build-native quiver-elisp-enable
                                       quiver-elisp-setup quiver-renderer-diagnostics
                                       quiver-lsp-mode-setup quiver-lsp-mode-enable))
                       (unless (autoloadp (symbol-function command))
                         (error "Missing autoload: %S" command)))
                     (require 'quiver-build)
                     (quiver-build--script quiver--directory)
                     (require 'quiver-eglot)
                     (require 'quiver-elisp)
                     (require 'quiver-lsp-mode)
                     (when (featurep 'lsp-mode)
                       (error "Optional lsp-mode dependency loaded unexpectedly"))
                     (unless (and (featurep 'quiver-mode)
                                  (not (featurep 'quiver-native))
                                  (not (featurep 'quiver-x11-native))
                                  (not (featurep 'quiver-pgtk-native))
                                  (file-exists-p (expand-file-name "native/quiver-pgtk.c" quiver--directory))
                                  (file-exists-p (expand-file-name "build-windows.ps1" quiver--directory))
                                  (file-exists-p (expand-file-name "native/quiver-win32.cpp" quiver--directory))
                                  (file-exists-p (expand-file-name "native/quiver-win32-surface.h" quiver--directory))
                                  (locate-library "quiver-win32")
                                  (not (featurep 'quiver-win32))
                                  (not (file-exists-p (expand-file-name "quiver-win32-helper.exe" quiver--directory)))
                                  (not (featurep 'quiver-x11-alpha))
                                  (locate-library "quiver-x11-alpha"))
                       (error "Optional native renderer loaded unexpectedly"))
                     (dolist (command '(quiver-demo quiver-demo-refresh quiver-demo-flip-y
                                         quiver-demo-calibrate quiver-demo-diagnostics
                                         quiver-semantic-demo quiver-routing-demo quiver-elisp-demo))
                        (when (commandp command)
                          (error "Unexpected developer-only command: %S" command)))
                     (message "Quiver package-vc smoke test passed")))
                 (status
                  (call-process
                   (expand-file-name invocation-name invocation-directory)
                   nil t t "-Q" "--batch" "--eval" (prin1-to-string form))))
            (princ (buffer-string))
            (unless (equal status 0)
              (error "Fresh package activation failed: %S" status)))))
    ;; Delete the temporary package directory, not the symlinked checkout.
    (delete-directory home t)))
