;;; quiver-cross-file-demo.el --- Two-file Eglot release smoke -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Development only: use the deterministic stdio LSP fixture, not a
;; synthetic Quiver provider.  Run in a fresh graphical Emacs with -Q.
(require 'quiver-eglot)
(require 'project)

(defconst quiver-cross-file-demo-server
  (expand-file-name "../tests/lsp-fixture.py"
                    (file-name-directory load-file-name)))
(defvar quiver-cross-file-demo-root nil)
(defvar quiver-cross-file-demo-buffers nil)
(defvar quiver-cross-file-demo-deadline nil)

(define-derived-mode quiver-cross-file-demo-mode prog-mode "Quiver-fixture"
  "Major mode for the deterministic two-file LSP smoke fixture.")

(defun quiver-cross-file-demo-range (buffer)
  "Return the fixture's sole binding occurrence in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (unless (re-search-forward "\\_<linked\\_>" nil t)
        (error "Missing fixture binding in %s" (buffer-name)))
      (cons (match-beginning 0) (match-end 0)))))

(defun quiver-cross-file-demo-check ()
  "Check the actual qualified native drawing at point, without a minibuffer."
  (interactive)
  (let* ((state (quiver--controller-for-window (selected-window)))
         (session (and state (quiver--controller-renderer state)))
         (definition (car quiver-cross-file-demo-buffers))
         (reference (cadr quiver-cross-file-demo-buffers))
         (source (and session (quiver--session-source session)))
         (targets (and session (quiver--session-targets session)))
         (target (car targets))
         (geometry (and session (quiver--session-last-geometry session))))
    (unless (and state session
                 (quiver--session-owned-p session)
                 (quiver--session-automatic session)
                 (quiver--session-spanning session)
                 (quiver--controller-native-ready state)
                 (not (quiver--controller-render-error state))
                 (not (quiver--controller-overlays state))
                 (eq definition (quiver--range-buffer source))
                 (equal (quiver-cross-file-demo-range definition)
                        (quiver--range-positions source))
                 (= (length targets) 1)
                 (eq reference (quiver--range-buffer target))
                 (equal (quiver-cross-file-demo-range reference)
                        (quiver--range-positions target))
                 (= (length (plist-get geometry :curves)) 1)
                 (equal (plist-get geometry :clip)
                        (quiver--edges-to-clip
                         (quiver--bounding-edges
                          (mapcar #'window-inside-pixel-edges
                                  (window-list (selected-frame) 'never))))))
      (user-error "No acknowledged cross-file drawing; put point on linked. Native status: %S"
                  (and state (quiver--controller-render-error state))))
    (message "PASS: actual Eglot cross-file native arrow; check that it points at the reference")
    (princ "PASS: actual Eglot cross-file native arrow\n" #'external-debugging-output)))

(defun quiver-cross-file-demo-connect ()
  "Enable Quiver only after both documents are managed by the same server."
  (let* ((buffers quiver-cross-file-demo-buffers)
         (contexts (mapcar (lambda (buffer)
                            (with-current-buffer buffer
                              (quiver-eglot--context)))
                          buffers)))
    (cond
     ((and (car contexts) (eq (car contexts) (cadr contexts)))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (setq-local quiver-idle-delay .08
                      quiver-highlight-references nil)
          (quiver-eglot-enable)))
      (quiver-refresh)
      (message "Click linked in either file, then F8 checks the actual cross-file drawing"))
     ((< (float-time) quiver-cross-file-demo-deadline)
      (run-at-time .15 nil #'quiver-cross-file-demo-connect))
     (t (error "The fixture's Eglot connection did not manage both files")))))

(defun quiver-cross-file-demo ()
  "Open two real visiting buffers and connect Eglot to the fixture."
  (interactive)
  (unless (display-graphic-p)
    (user-error "Use a graphical Emacs"))
  (when quiver-cross-file-demo-root
    (user-error "This demo expects a fresh Emacs process"))
  (let* ((python (or (executable-find "python3") (user-error "Install Python 3")))
         (git (or (executable-find "git") (user-error "Install Git")))
         (root (make-temp-file "quiver-cross-file-" t))
         (definition (expand-file-name "definition.qv" root))
         (reference (expand-file-name "reference.qv" root)))
    (setq quiver-cross-file-demo-root root)
    (unless (zerop (call-process git nil nil nil "init" "-q" root))
      (error "Could not create fixture project"))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file definition
        (insert "# Definition document\n\n    linked  # definition\n"))
      (with-temp-file reference
        (insert "# Reference document\n\n\n\n           😀 linked  # reference\n")))
    (setq quiver-cross-file-demo-buffers
          (mapcar #'find-file-noselect (list definition reference))
          quiver-frame-scope 'selected
          quiver-window-scope 'selected
          quiver-connection-scope 'frame
          quiver-activation 'point
          quiver-routing 'adaptive
          quiver-backend 'auto
          eglot-autoshutdown t)
    (add-to-list 'eglot-server-programs
                 (cons 'quiver-cross-file-demo-mode
                       (list python quiver-cross-file-demo-server)))
    (dolist (buffer quiver-cross-file-demo-buffers)
      (with-current-buffer buffer
        (quiver-cross-file-demo-mode)
        (setq-local truncate-lines t
                    quiver-line-width 3.0
                    quiver-opacity .85)
        (local-set-key [f8] #'quiver-cross-file-demo-check)))
    (delete-other-windows)
    (set-frame-size (selected-frame) 100 28)
    (let* ((left (selected-window))
           (right (split-window-right)))
      (cl-mapc
       (lambda (window buffer)
         (set-window-buffer window buffer)
         (set-window-start window 1)
         (set-window-point window (car (quiver-cross-file-demo-range buffer))))
       (list left right) quiver-cross-file-demo-buffers)
      (select-window left))
    ;; Connect once.  Eglot discovers the other visiting buffer in the
    ;; same project and sends both didOpen notifications itself.
    (let ((eglot-sync-connect t))
      (eglot '(quiver-cross-file-demo-mode) (project-current t)
             'eglot-lsp-server (list python quiver-cross-file-demo-server)
             '("quiver-fixture")))
    (setq quiver-cross-file-demo-deadline (+ (float-time) 20))
    (run-at-time .15 nil #'quiver-cross-file-demo-connect)))

(run-at-time .5 nil #'quiver-cross-file-demo)
;;; quiver-cross-file-demo.el ends here
