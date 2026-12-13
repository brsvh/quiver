;;; quiver-ns-gui-smoke.el --- Real NS split-window smoke -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(require 'cl-lib)

(defvar quiver-ns-smoke-sessions nil)
(defvar quiver-ns-smoke-buffers nil)
(defvar quiver-ns-smoke-stage nil)
(defvar quiver-ns-smoke-windows nil)
(defvar quiver-ns-smoke-deadline nil)
(defvar quiver-ns-smoke-targets nil)

(defun quiver-ns-smoke-state (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-ns-smoke-check (session)
  (let* ((state (quiver-ns-smoke-state session))
         (geometry (quiver--session-last-geometry session))
         (clip (plist-get geometry :clip))
         (expected-x (+ (plist-get state :origin-x) (aref clip 0)))
         (expected-y (+ (plist-get state :origin-y)
                        (if (plist-get state :flipped) (aref clip 1)
                          (- (plist-get state :height)
                             (aref clip 1) (aref clip 3)))))
         (expected-width (with-current-buffer (quiver--session-buffer session)
                           quiver-line-width)))
    (unless (and (quiver--session-owned-p session)
                 (not (quiver--session-last-error session))
                 (plist-get state :bound) (plist-get state :attached)
                 (= 1 (plist-get state :curves))
                 (= expected-x (plist-get state :x))
                 (= expected-y (plist-get state :y))
                 (= expected-width (plist-get state :stroke-width))
                 (= (aref clip 2) (plist-get state :clip-width))
                 (= (aref clip 3) (plist-get state :clip-height))
                 (= (plist-get state :scale) (plist-get state :layer-scale)))
      (error "Expected attached drawing: %S / %S" state geometry))
    (quiver-visible-test-assert session 1)
    state))

(defun quiver-ns-smoke-refresh ()
  (dolist (session quiver-ns-smoke-sessions)
    (when (quiver--session-owned-p session)
      (quiver--refresh session))))

(defun quiver-ns-smoke-run ()
  "Prepare two real NS splits and verify independent layer attachment.
Press F8 in the fixture buffers after visually checking each stage."
  (interactive)
  (unless (and (display-graphic-p) (eq window-system 'ns))
    (user-error "Run this in a graphical macOS NS Emacs"))
  (mapc #'quiver-visible-test-disable quiver-ns-smoke-buffers)
  (quiver-clear)
  (delete-other-windows)
  (set-frame-size (selected-frame) 100 30)
  (let* ((a (selected-window)) (b (split-window-right))
         (windows (list a b)))
    (setq quiver-ns-smoke-sessions nil
          quiver-ns-smoke-buffers nil
          quiver-ns-smoke-targets nil
          quiver-ns-smoke-windows windows)
    (cl-loop for window in windows for index from 0 do
             (let ((buffer (get-buffer-create (format "*Quiver NS split %d*" index)))
                   source target)
               (push buffer quiver-ns-smoke-buffers)
               (with-current-buffer buffer
                 (erase-buffer)
                 ;; A local key avoids the minibuffer, which deliberately
                 ;; suspends all automatic semantic annotations.
                 (use-local-map (make-sparse-keymap))
                 (local-set-key [f8] #'quiver-ns-smoke-next)
                 (setq-local mode-line-format nil cursor-type nil
                             quiver-line-width (if (= index 0) 3.0 2.5)
                             quiver-opacity .65)
                 (insert "Independent NS drawing\n\n"
                         (if (= index 0) "    " "                    "))
                 (let ((start (point)))
                   (insert (if (= index 0) "alpha" "gamma"))
                   (setq source (cons start (point))))
                 (insert "   definition\n\n      visible text\n\n"
                         (if (= index 0) "                    " "    "))
                 (let ((start (point)))
                   (insert (if (= index 0) "bravo" "delta"))
                   (setq target (cons start (point))))
                 (insert "   reference\n\n")
                 (dotimes (i 80) (insert (format "Scroll fixture %d\n" i)))
                 (goto-char (car source))
                 (set-buffer-modified-p nil))
               (set-window-buffer window buffer)
               (set-window-start window 1)
               (set-window-point window (car source))
               (push target quiver-ns-smoke-targets)
               (push (list window source target) quiver-ns-smoke-sessions))))
  (setq quiver-ns-smoke-targets (nreverse quiver-ns-smoke-targets))
  (redisplay t)
  (quiver-visible-test-enable (nreverse quiver-ns-smoke-sessions))
  (setq quiver-ns-smoke-sessions nil
        quiver-ns-smoke-stage 'starting
        quiver-ns-smoke-deadline (+ (float-time) 10))
  (run-at-time .25 nil #'quiver-ns-smoke-await))

(defun quiver-ns-smoke-await ()
  "Wait through real editor event-loop turns for public semantic activation."
  (let ((sessions (mapcar #'quiver-visible-test-ready quiver-ns-smoke-windows)))
    (cond
     ((cl-every #'identity sessions)
      (setq quiver-ns-smoke-sessions sessions)
      (mapc #'quiver-ns-smoke-check sessions)
      (setq quiver-ns-smoke-stage 'both)
      (message "NS smoke: click bravo in the left split and delta in the right; then press F8"))
     ((< (float-time) quiver-ns-smoke-deadline)
      (run-at-time .25 nil #'quiver-ns-smoke-await))
     (t (error "NS public semantic activation timed out: %S" quiver--controllers)))))

(defun quiver-ns-smoke-next ()
  "Advance the interactive graphical smoke test by one verified stage."
  (interactive)
  (let ((a (car quiver-ns-smoke-sessions))
        (b (cadr quiver-ns-smoke-sessions)))
    (pcase quiver-ns-smoke-stage
      ('both
       (quiver-ns-smoke-refresh)
       (mapc #'quiver-ns-smoke-check (list a b))
       (cl-mapc
        (lambda (window target)
          (unless (quiver--contains-p target (window-point window))
            (user-error "Click both reference glyphs before pressing F8")))
        quiver-ns-smoke-windows quiver-ns-smoke-targets)
       (with-current-buffer (quiver--session-buffer a)
         (setq-local quiver-line-width 1.5))
       (quiver--refresh a)
       (quiver-ns-smoke-check a)
       (quiver-ns-smoke-check b)
       (setq quiver-ns-smoke-stage 'narrow)
       (message "Verify only the first arrow narrowed; then press F8"))
      ('narrow
       (with-current-buffer (quiver--session-buffer a)
         (setq-local quiver-line-width 3.0))
       (quiver--refresh a)
       (quiver--hide-surface b)
       (unless (and (plist-get (quiver-ns-smoke-state a) :attached)
                    (plist-get (quiver-ns-smoke-state b) :bound)
                    (not (plist-get (quiver-ns-smoke-state b) :attached)))
         (error "Targeted hide was not isolated"))
       ;; The regular redraw hooks may restore a manually hidden surface;
       ;; targeted clear below is the durable visible teardown.
       (quiver-visible-test-disable (quiver--session-buffer a))
       (quiver--refresh b)
       (quiver-ns-smoke-check b)
       (unless (not (plist-get (quiver-ns-smoke-state a) :bound))
         (error "First drawing retained native binding"))
       (setq quiver-ns-smoke-stage 'one)
       (message "Verify only the second arrow remains; then press F8"))
      ('one
       (quiver-ns-smoke-check b)
       (quiver-visible-test-disable (quiver--session-buffer b))
       (unless (and (null quiver--sessions) (null quiver--controllers)
                    (not (plist-get (quiver-ns-smoke-state b) :bound)))
         (error "Final teardown failed"))
       (setq quiver-ns-smoke-stage nil)
       (message "NS local smoke passed; starting public spanning checks")
       (load (expand-file-name "tests/quiver-ns-span-smoke.el" quiver--directory) nil t))
      (_ (user-error "Start with M-x quiver-ns-smoke-run")))))

(run-at-time 1 nil #'quiver-ns-smoke-run)
