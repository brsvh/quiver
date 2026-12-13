;;; quiver-pgtk-mixed-smoke.el --- Move an active overlay between real outputs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'subr-x)

(defvar quiver-mixed-output
  (or (getenv "QUIVER_PROBE_OUTPUT") (make-temp-file "quiver-mixed-" t)))
(defvar quiver-mixed-frame nil)
(defvar quiver-mixed-window nil)
(defvar quiver-mixed-buffer nil)
(defvar quiver-mixed-source nil)
(defvar quiver-mixed-target nil)
(defvar quiver-mixed-session nil)
(defvar quiver-mixed-paints 0)
(defvar quiver-mixed-deadline nil)
(defvar quiver-mixed-direct nil)

(defun quiver-mixed-inspect ()
  "Inspect the actual bound instance rather than a singleton backend."
  (let ((instance (if quiver-mixed-session
                      (quiver--session-renderer quiver-mixed-session)
                    quiver-mixed-direct)))
    (when instance (funcall (quiver--renderer-inspect instance)))))

(defun quiver-mixed-log (format-string &rest args)
  (princ (concat (apply #'format format-string args) "\n") #'external-debugging-output))

(defun quiver-mixed-run (program &rest args)
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "DISPLAY" (getenv "QUIVER_CAPTURE_DISPLAY"))
    (with-temp-buffer
      (unless (eq 0 (apply #'call-process program nil t nil args))
        (error "%s failed: %s" program (buffer-string)))
      (string-trim (buffer-string)))))

(defun quiver-mixed-shot (name)
  (quiver-mixed-run "scrot" "-o" (expand-file-name (concat name ".png") quiver-mixed-output)))

(defun quiver-mixed-move (direction)
  ;; Invoke the actual compositor's move-to-monitor shortcut. Do not
  ;; simulate GTK scale notifications or call Quiver refresh after a move.
  (quiver-mixed-run "xdotool" "key" "--clearmodifiers"
                    (concat "Super_L+Shift_L+" direction)))

(defun quiver-mixed-ready (scale)
  (let* ((info (quiver-mixed-inspect))
         (geometry (and (quiver--current-session) (quiver--session-last-geometry (quiver--current-session))))
         (edges (window-inside-pixel-edges quiver-mixed-window))
         (expected (quiver--float-vector
                    (nth 0 edges) (nth 1 edges)
                    (- (nth 2 edges) (nth 0 edges))
                    (- (nth 3 edges) (nth 1 edges)))))
    (and (eq (quiver--current-session) quiver-mixed-session)
         (quiver--current-session)
         (not (quiver--session-last-error (quiver--current-session)))
         (eq 'pgtk (quiver--renderer-name
                    (quiver--session-renderer (quiver--current-session))))
         (plist-get info :bound)
         (plist-get info :active)
         (= scale (plist-get info :scale))
         (> (plist-get info :paints) quiver-mixed-paints)
         (equal expected (plist-get geometry :clip))
         (= 1 (length (plist-get geometry :curves))))))

(defun quiver-mixed-await (stage)
  (setq quiver-mixed-deadline (+ (float-time) 10))
  (run-at-time .25 nil #'quiver-mixed-step stage))

(defun quiver-mixed-retry (stage)
  (if (< (float-time) quiver-mixed-deadline)
      (run-at-time .25 nil #'quiver-mixed-step stage)
    (error "Timed out at %S: %S, monitors=%S, geometry=%S"
           stage (quiver-mixed-inspect) (display-monitor-attributes-list)
           (and (quiver--current-session) (quiver--session-last-geometry (quiver--current-session))))))

(defun quiver-mixed-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (eq window-system 'pgtk)
                      (not (getenv "DISPLAY"))
                      (equal (getenv "QUIVER_WAYLAND_COMPOSITOR") "mutter"))
           (error "Expected native PGTK under the mixed-DPI Mutter lab"))
         (make-directory quiver-mixed-output t)
         (setq quiver-mixed-frame (selected-frame)
               quiver-mixed-window (selected-window)
               quiver-mixed-buffer (get-buffer-create "*Quiver mixed DPI*")
               quiver-line-width 3.0 quiver-opacity .65)
         (modify-frame-parameters quiver-mixed-frame
                                  '((name . "Quiver mixed DPI")
                                    (undecorated . t) (fullscreen . fullboth)
                                    (menu-bar-lines . 0) (tool-bar-lines . 0)
                                    (tab-bar-lines . 0) (cursor-type . nil)
                                    (background-color . "#20242c")
                                    (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-mixed-frame)
         (switch-to-buffer quiver-mixed-buffer)
         (delete-other-windows)
         (setq quiver-mixed-window (selected-window))
         (erase-buffer)
         (setq-local mode-line-format nil cursor-type nil)
         (insert "Native mixed DPI: one live drawing session\n\n    ")
         (let ((begin (point)))
           (insert "alpha")
           (setq quiver-mixed-source (cons begin (point))))
         (insert "\n\n       text under the arrow\n\n                   ")
         (let ((begin (point)))
           (insert "beta")
           (setq quiver-mixed-target (cons begin (point))))
         (goto-char (point-min))
         (set-buffer-modified-p nil)
         (redisplay t)
         (run-at-time 1 nil #'quiver-mixed-step 'mapped))
        ('mapped
         (quiver-mixed-log "Real monitor topology: %S" (display-monitor-attributes-list))
         (unless (= 2 (length (display-monitor-attributes-list)))
           (error "Expected two compositor outputs"))
         (quiver--pgtk-load quiver-mixed-frame quiver--directory)
         (setq quiver-mixed-direct (quiver--pgtk-instantiate quiver-mixed-frame))
         (funcall (quiver--renderer-bind quiver-mixed-direct) quiver-mixed-frame)
         (if (= 2 (plist-get (quiver-mixed-inspect) :scale))
             (progn (quiver-mixed-move "Left") (quiver-mixed-await 'left-ready))
           (quiver-mixed-await 'left-ready)))
        ('left-ready
         (if (not (= 1 (plist-get (quiver-mixed-inspect) :scale)))
             (quiver-mixed-retry stage)
           (funcall (quiver--renderer-clear quiver-mixed-direct))
           (setq quiver-mixed-direct nil)
           (setq quiver-mixed-session
                 (quiver-draw quiver-mixed-window quiver-mixed-source
                              (list quiver-mixed-target)))
           (quiver-mixed-await 'left-drawn)))
        ('left-drawn
         (if (not (quiver-mixed-ready 1)) (quiver-mixed-retry stage)
           (run-at-time .75 nil #'quiver-mixed-step 'left-capture)))
        ('left-capture
         (unless (quiver-mixed-ready 1) (error "Left overlay became invalid"))
         (quiver-mixed-shot "scale1")
         (quiver-mixed-log "First output: %S" (quiver-mixed-inspect))
         (setq quiver-mixed-paints (plist-get (quiver-mixed-inspect) :paints))
         (quiver-mixed-move "Right")
         (quiver-mixed-await 'right-drawn))
        ('right-drawn
         (if (not (quiver-mixed-ready 2)) (quiver-mixed-retry stage)
           (run-at-time .75 nil #'quiver-mixed-step 'right-capture)))
        ('right-capture
         (unless (quiver-mixed-ready 2) (error "Right overlay became invalid"))
         (quiver-mixed-shot "scale2")
         (quiver-mixed-log "Second output: %S" (quiver-mixed-inspect))
         (setq quiver-mixed-paints (plist-get (quiver-mixed-inspect) :paints))
         (quiver-mixed-move "Left")
         (quiver-mixed-await 'returned-drawn))
        ('returned-drawn
         (if (not (quiver-mixed-ready 1)) (quiver-mixed-retry stage)
           (run-at-time .75 nil #'quiver-mixed-step 'returned-capture)))
        ('returned-capture
         (unless (quiver-mixed-ready 1) (error "Returned overlay became invalid"))
         (quiver-mixed-shot "returned")
         (quiver-mixed-log "Returned output: %S" (quiver-mixed-inspect))
         (quiver-clear)
         (run-at-time .75 nil #'quiver-mixed-step 'cleared))
        ('cleared
         (quiver-mixed-shot "cleared")
         (when (or (quiver--current-session) (plist-get (quiver-mixed-inspect) :bound))
           (error "Mixed-DPI drawing session was not released"))
         (quiver-mixed-log "%s"
           (quiver-mixed-run "python3" "tests/quiver-pgtk-mixed-pixels.py" quiver-mixed-output))
         (quiver-mixed-log "Native mixed-DPI move 1x -> 2x -> 1x passed without rebinding")
         (kill-emacs 0)))
    (error
     (quiver-mixed-log "Mixed-DPI failure at %S: %S" stage err)
     (ignore-errors (quiver-mixed-shot "failure"))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time 1 nil #'quiver-mixed-step 'start)
