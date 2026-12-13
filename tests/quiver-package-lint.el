;;; quiver-package-lint.el --- Release quality checks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'package)
(package-initialize)
(require 'package-lint)
(require 'checkdoc)
(require 'cl-lib)

(let* ((root (file-name-directory
              (directory-file-name (file-name-directory load-file-name))))
       (package-lint-main-file (expand-file-name "quiver.el" root))
       (files (mapcar (lambda (name) (expand-file-name name root))
                      '("quiver.el" "quiver-renderer.el" "quiver-x11-alpha.el" "quiver-win32.el" "quiver-mode.el" "quiver-build.el"
                        "quiver-eglot.el" "quiver-elisp.el" "quiver-lsp.el"
                        "quiver-lsp-mode.el")))
       (errors 0) (warnings 0))
  (dolist (file files)
    (with-temp-buffer
      (insert-file-contents file t)
      (emacs-lisp-mode)
      (dolist (issue (package-lint-buffer))
        (cl-destructuring-bind (line column type message) issue
          (princ (format "%s:%d:%d: %s: %s\n"
                         (file-name-nondirectory file) line column type message))
          (if (eq type 'error) (cl-incf errors) (cl-incf warnings))))))
  (message "package-lint: %d errors, %d warnings" errors warnings)
  ;; Documentation style is advisory; never rewrite source in CI.
  (let ((checkdoc-autofix-flag 'never)
        (checkdoc-spellcheck-documentation-flag nil))
    (dolist (file files) (checkdoc-file file))
    (when-let* ((buffer (get-buffer "*warn*")))
      (princ (with-current-buffer buffer (buffer-string)))))
  (kill-emacs (if (= errors 0) 0 1)))
