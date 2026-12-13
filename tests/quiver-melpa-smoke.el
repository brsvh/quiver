;;; quiver-melpa-smoke.el --- Build and install MELPA recipe archives -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'package)
(package-initialize)
(require 'package-build)
(require 'lisp-mnt)
(require 'subr-x)

(defun quiver-test--git (&rest args)
  "Run Git with ARGS, returning output or failing."
  (with-temp-buffer
    (unless (equal 0 (apply #'call-process "git" nil t t args))
      (error "git %s failed: %s" (string-join args " ") (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-test--install-archive (archive home expected-version)
  "Install ARCHIVE in a fresh Emacs, using HOME and EXPECTED-VERSION."
  (let ((form
         `(progn
            (require 'package)
            (setq user-emacs-directory ,(file-name-as-directory home)
                  package-user-dir ,(expand-file-name "elpa" home)
                  package-archives nil
                  package-native-compile nil)
            (package-initialize)
            (package-install-file ,archive)
            (require 'quiver-build)
            (require 'quiver-eglot)
            (require 'quiver-elisp)
            (require 'quiver-lsp-mode)
            (unless (and
                     (equal (package-desc-version (cadr (assq 'quiver package-alist)))
                            (version-to-list ,expected-version))
                     (file-in-directory-p quiver--directory package-user-dir)
                     (quiver-build--script quiver--directory)
                     (file-exists-p (expand-file-name "LICENSE" quiver--directory))
                     (not (file-exists-p (expand-file-name "tests" quiver--directory)))
                     (not (file-exists-p (expand-file-name "README.md" quiver--directory)))
                     (not (file-exists-p (expand-file-name "examples" quiver--directory)))
                     (not (locate-library "quiver-mock"))
                     (not (locate-library "quiver-demos"))
                     (file-exists-p (expand-file-name "native/quiver.m" quiver--directory))
                     (file-exists-p (expand-file-name "native/quiver-x11.c" quiver--directory))
                     (file-exists-p (expand-file-name "native/quiver-x11-alpha.c" quiver--directory))
                     (file-exists-p (expand-file-name "native/quiver-pgtk.c" quiver--directory))
                                  (file-exists-p (expand-file-name "build-windows.ps1" quiver--directory))
                                  (file-exists-p (expand-file-name "native/quiver-win32.cpp" quiver--directory))
                                  (file-exists-p (expand-file-name "native/quiver-win32-surface.h" quiver--directory))
                                  (locate-library "quiver-win32")
                                  (not (featurep 'quiver-win32))
                                  (not (file-exists-p (expand-file-name "quiver-win32-helper.exe" quiver--directory)))
                     (locate-library "quiver-x11-alpha")
                     (not (file-exists-p (expand-file-name "quiver-x11-alpha-helper" quiver--directory)))
                     (not (file-exists-p (expand-file-name "dev" quiver--directory)))
                     (not (featurep 'quiver-x11-alpha))
                     (not (featurep 'quiver-native))
                     (not (featurep 'quiver-x11-native))
                     (not (featurep 'quiver-pgtk-native))
                     (not (featurep 'lsp-mode)))
              (error "Invalid package contents, version or dependencies"))
            (dolist (command '(quiver-demo quiver-demo-refresh quiver-demo-flip-y
                                quiver-demo-calibrate quiver-demo-diagnostics
                                quiver-semantic-demo quiver-routing-demo quiver-elisp-demo))
               (when (commandp command)
                 (error "Unexpected developer-only command: %S" command)))
            (message "Fresh archive installation passed"))))
    (with-temp-buffer
      (let ((status
             (call-process (expand-file-name invocation-name invocation-directory)
                           nil t t "-Q" "--batch" "--eval" (prin1-to-string form))))
        (princ (buffer-string))
        (unless (equal status 0) (error "Archive installation failed: %S" status))))))

(let* ((root (file-name-directory
              (directory-file-name (file-name-directory load-file-name))))
       (tmp (make-temp-file "quiver-melpa-" t))
       (clone (expand-file-name "candidate" tmp))
       (package-build-recipes-dir (expand-file-name "recipes/" tmp))
       (package-build-working-dir (expand-file-name "working/" tmp))
       (package-build-badge-data nil)
       ;; MELPA's timestamp-style snapshot is distinct from the stable tag.
       (package-build-snapshot-version-functions '(package-build-timestamp-version))
       (version (with-temp-buffer
                  (insert-file-contents (expand-file-name "quiver.el" root))
                  (lm-version)))
       (recipe (with-temp-buffer
                 (insert-file-contents (expand-file-name "packaging/melpa/quiver" root))
                 (read (current-buffer)))))
  (unwind-protect
      (progn
        (unless (and version (eq (car recipe) 'quiver)
                     (eq (plist-get (cdr recipe) :fetcher) 'github)
                     (equal (plist-get (cdr recipe) :repo) "vidjuheffex/quiver"))
          (error "Unexpected package metadata or recipe"))
        ;; CI checks out a detached PR merge commit.  Make an isolated clone
        ;; with its own branch and a local-only release tag.
        (quiver-test--git "clone" "--quiet" "--no-hardlinks" root clone)
        (quiver-test--git "-C" clone "checkout" "--quiet" "-B" "candidate"
                          (quiver-test--git "-C" root "rev-parse" "HEAD"))
        (quiver-test--git "-C" clone "tag" "-f" (concat "v" version))
        (make-directory package-build-recipes-dir t)
        ;; Keep the upstream recipe file list exactly; change only the
        ;; fetch location so the test uses this commit, not main.
        (with-temp-file (expand-file-name "quiver" package-build-recipes-dir)
          (prin1 (list 'quiver :fetcher 'git :url clone
                       :files (plist-get (cdr recipe) :files))
                 (current-buffer)))
        (dolist (release '(nil t))
          (let* ((package-build-releases release)
                 (package-build-archive-dir
                  (expand-file-name (if release "release/" "snapshot/") tmp)))
            (package-build-archive "quiver")
            (let* ((archives (directory-files package-build-archive-dir t "\\.tar\\'"))
                   (archive (and (= (length archives) 1) (car archives)))
                   (archive-version (and archive
                                         (substring (file-name-base archive)
                                                    (length "quiver-"))))
                   (home (make-temp-file (expand-file-name "install-" tmp) t)))
              (unless (and archive
                           (if release (version= archive-version version)
                             (not (version= archive-version version))))
                (error "Unexpected archive: %S (release %s)" archives release))
              (quiver-test--install-archive archive home archive-version)))))
    (delete-directory tmp t)))
