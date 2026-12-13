;;; quiver-build-test.el --- Installation and build helpers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'quiver-build)

(ert-deftest quiver-build-finds-packaged-source ()
  (should (equal (quiver-build--script quiver--directory)
                 (expand-file-name (if (eq system-type 'windows-nt)
                                       "build-windows.ps1" "build.sh")
                                   quiver--directory))))

(ert-deftest quiver-build-selects-compiled-window-system ()
  (should (equal "native/quiver-pgtk.c"
                 (quiver-build--source 'gnu/linux "GTK3 PGTK MODULES")))
  (should (equal "native/quiver-x11.c"
                 (quiver-build--source 'gnu/linux "GTK3 X11 MODULES")))
  (should (equal "native/quiver.m"
                 (quiver-build--source 'darwin "NS MODULES")))
  (should (equal "native/quiver-win32.cpp"
                 (quiver-build--source 'windows-nt "W32"))))

(ert-deftest quiver-build-rejects-missing-source ()
  (let ((directory (make-temp-file "quiver-missing-source-" t)))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name "build.sh" directory))
          (should-error (quiver-build--script directory) :type 'user-error))
      (delete-directory directory t))))

(ert-deftest quiver-build-quotes-command-paths ()
  (let ((bash "/a space/bin/bash")
        (script "/another space/it's a script.sh"))
    (should (equal (quiver-build--command bash script)
                   (concat (shell-quote-argument bash) " "
                           (shell-quote-argument script))))))

(ert-deftest quiver-build-selects-running-emacs ()
  (should (equal (quiver-build--emacs-executable)
                 (expand-file-name invocation-name invocation-directory)))
  (should (file-executable-p (quiver-build--emacs-executable))))
