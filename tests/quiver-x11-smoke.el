;;; quiver-x11-smoke.el --- Graphical X11 geometry and dispatch smoke test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)

(defun quiver-test--x11-smoke ()
  (condition-case err
    (progn
      (unless (and (display-graphic-p) (eq window-system 'x))
        (error "Expected a real X11 Emacs GUI, got %S" window-system))
      (when (featurep 'quiver-x11-native)
        (error "Geometry-only smoke test must not load a native renderer"))
      (switch-to-buffer (get-buffer-create "*quiver-x11-smoke*"))
      (delete-other-windows)
      (erase-buffer)
      (insert "foo foo\n")
      (goto-char (point-min))
      (let* ((window (selected-window))
             (events nil)
             (geometry nil)
             ;; A fake surface, but a real Emacs X11 frame, real visible glyph
             ;; coordinates, real renderer session and real routing.
             (renderer
              (quiver--renderer-create
               :name 'x11-test
               :load (lambda (&rest _) (push 'load events))
               :bind (lambda (_) (push 'bind events))
               :update (lambda (clip curves style flip-y)
                         (setq geometry (list clip curves style flip-y))
                         (push 'update events)
                         t)
               :hide (lambda () (push 'hide events))
               :clear (lambda () (push 'clear events))
               :inspect (lambda () 'fake)))
             (quiver--renderers (cons (cons 'x renderer) quiver--renderers)))
        (unwind-protect
            (progn
              (redisplay t)
              (sit-for 0.1)
              (quiver-draw window '(1 . 4) '((5 . 8)))
              (when-let* ((session (quiver--current-session)))
            (quiver--cancel-redraw session))
              (quiver--refresh)
              (unless (and geometry
                           (> (length (nth 1 geometry)) 0)
                           (not (quiver--session-last-error (quiver--current-session))))
                (error "No visible X11 arrow geometry: %S"
                       (quiver--session-last-geometry (quiver--current-session))))
              (quiver--hide-surface)
              (quiver-clear)
              (unless (equal (reverse events) '(load bind update hide clear))
                (error "Unexpected X11 lifecycle: %S" events))
              (princ (format "X11 geometry and renderer dispatch passed (Emacs %s)\n"
                             emacs-version)
                     #'external-debugging-output))
          (quiver-clear))))
  (error
   (princ (format "X11 smoke test failed: %S\n" err) #'external-debugging-output)
   (kill-emacs 1)))
(kill-emacs 0))

(run-at-time 0.5 nil #'quiver-test--x11-smoke)
