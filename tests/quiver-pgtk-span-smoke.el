;;; quiver-pgtk-span-smoke.el --- Real spanning GTK draw-after integration -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'json)
(require 'cl-lib)

(defvar quiver-pgtk-span-base (or (getenv "QUIVER_PROBE_OUTPUT")
                            (make-temp-file "quiver-pgtk-span-" t)))
(defvar quiver-pgtk-span-scale
  (string-to-number (or (getenv "QUIVER_WAYLAND_SCALE") "1")))
(defvar quiver-pgtk-span-directions '(right below))
(defvar quiver-pgtk-span-output nil)
(defvar quiver-pgtk-span-frame nil)
(defvar quiver-pgtk-span-owner nil)
(defvar quiver-pgtk-span-other nil)
(defvar quiver-pgtk-span-third nil)
(defvar quiver-pgtk-span-buffer nil)
(defvar quiver-pgtk-span-source nil)
(defvar quiver-pgtk-span-target nil)
(defvar quiver-pgtk-span-local-start nil)
(defvar quiver-pgtk-span-owner-start nil)
(defvar quiver-pgtk-span-other-start nil)
(defvar quiver-pgtk-span-hidden-start nil)
(defvar quiver-pgtk-span-session nil)
(defvar quiver-pgtk-span-sibling nil)
(defvar quiver-pgtk-span-sibling-info nil)
(defvar quiver-pgtk-span-original nil)
(defvar quiver-pgtk-span-original-info nil)
(defvar quiver-pgtk-span-renderer nil)
(defvar quiver-pgtk-span-sibling-renderer nil)
(defvar quiver-pgtk-span-sibling-geometry nil)
(defvar quiver-pgtk-span-paints 0)
(defvar quiver-pgtk-span-deadline nil)

(defun quiver-pgtk-span-log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun quiver-pgtk-span-run (program &rest args)
  ;; Only the external input and capture clients see the outer X display.
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "DISPLAY" (getenv "QUIVER_CAPTURE_DISPLAY"))
    (with-temp-buffer
      (unless (eq 0 (apply #'call-process program nil t nil args))
        (error "%s failed: %s" program (buffer-string)))
      (string-trim (buffer-string)))))

(defun quiver-pgtk-span-park-pointer ()
  (quiver-pgtk-span-run "python3" "tests/quiver-pgtk-pointer.py"
                        (number-to-string (round (* 1300 quiver-pgtk-span-scale)))
                        (number-to-string (round (* 900 quiver-pgtk-span-scale)))))

(defun quiver-pgtk-span-shot (path)
  (quiver-pgtk-span-run "scrot" "-o"
                   (expand-file-name (concat path ".png") quiver-pgtk-span-output)))

(defun quiver-pgtk-span-next (stage &optional delay)
  (setq quiver-pgtk-span-deadline (+ (float-time) 8))
  (run-at-time (or delay .75) nil #'quiver-pgtk-span-step stage))

(defun quiver-pgtk-span-retry (stage)
  (if (< (float-time) quiver-pgtk-span-deadline)
      (run-at-time .1 nil #'quiver-pgtk-span-step stage)
    (error "Native state did not settle at %S: %S / %S" stage
           (and quiver-pgtk-span-session (quiver--session-last-geometry quiver-pgtk-span-session))
           (and quiver-pgtk-span-session (quiver-pgtk-span-info quiver-pgtk-span-session)))))

(defun quiver-pgtk-span-info (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-pgtk-span-ready (session clip &optional previous-paints)
  "Check actual GTK attachment, scale, clipping and completed paint."
  (when (quiver--session-last-error session)
    (error "Native spanning update failed: %S" (quiver--session-last-error session)))
  (let ((info (quiver-pgtk-span-info session))
        (geometry (quiver--session-last-geometry session)))
    (and (quiver--session-owned-p session)
         (eq 'pgtk (quiver--renderer-name (quiver--session-renderer session)))
         (plist-get info :bound)
         (plist-get info :mapped)
         (plist-get info :active)
         (plist-get info :wayland)
         (plist-get info :translated)
         (= (plist-get info :top-width) 1440)
         (= (plist-get info :top-height) 1000)
         (= (plist-get info :scale) (ceiling quiver-pgtk-span-scale))
         (> (plist-get info :paints) (or previous-paints 0))
         (equal (plist-get geometry :clip) clip)
         (<= (+ (aref clip 0) (aref clip 2)) (plist-get info :width))
         (<= (+ (aref clip 1) (aref clip 3)) (plist-get info :height))
         (= 1 (length (plist-get geometry :curves)))
         info)))

(defun quiver-pgtk-span-check-sibling ()
  "A sibling may repaint with GTK, but must retain its own geometry and binding."
  (let ((now (quiver-pgtk-span-ready quiver-pgtk-span-sibling
                                     (quiver--edges-to-clip
                                      (window-inside-pixel-edges quiver-pgtk-span-third)))))
    (unless (and now
                 (eq quiver-pgtk-span-sibling-renderer
                     (quiver--session-renderer quiver-pgtk-span-sibling))
                 (equal quiver-pgtk-span-sibling-geometry
                        (quiver--session-last-geometry quiver-pgtk-span-sibling))
                 (= (plist-get now :geometry-generation)
                    (plist-get quiver-pgtk-span-sibling-info :geometry-generation))
                 (>= (plist-get now :paints)
                     (plist-get quiver-pgtk-span-sibling-info :paints)))
      (error "Independent GTK binding changed: %S -> %S"
             quiver-pgtk-span-sibling-info now))))

(defun quiver-pgtk-span-cleared-p (session)
  (let ((info (quiver-pgtk-span-info session)))
    (and (not (quiver--session-owned-p session))
         (not (plist-get info :bound))
         (not (plist-get info :active)))))

(defun quiver-pgtk-span-clip (spanning)
  (quiver--edges-to-clip
   (if spanning
       (quiver--bounding-edges
        (mapcar #'window-inside-pixel-edges (list quiver-pgtk-span-owner quiver-pgtk-span-other)))
     (window-inside-pixel-edges quiver-pgtk-span-owner))))

(defun quiver-pgtk-span-line (line)
  (with-current-buffer quiver-pgtk-span-buffer
    (save-excursion (goto-char (point-min)) (forward-line line) (point))))

(defun quiver-pgtk-span-view (window start position)
  (set-window-point window position)
  (set-window-start window start)
  (set-window-hscroll window 0)
  (set-window-vscroll window 0))

(defun quiver-pgtk-span-layout (kind)
  (quiver-pgtk-span-view quiver-pgtk-span-owner
                    (if (eq kind 'local) quiver-pgtk-span-local-start quiver-pgtk-span-owner-start)
                    (car quiver-pgtk-span-source))
  (if (eq kind 'hidden)
      (quiver-pgtk-span-view quiver-pgtk-span-other quiver-pgtk-span-hidden-start quiver-pgtk-span-hidden-start)
    (quiver-pgtk-span-view quiver-pgtk-span-other quiver-pgtk-span-other-start (car quiver-pgtk-span-target)))
  (redisplay t))

(defun quiver-pgtk-span-visible-p (range window)
  (let ((marker-range (quiver--make-range range quiver-pgtk-span-buffer))
        (edges (window-inside-pixel-edges window)))
    (unwind-protect
        (quiver--range-rect marker-range window (quiver--edge-width edges)
                            (quiver--edge-height edges))
      (quiver--free-range marker-range))))

(defun quiver-pgtk-span-check-layout (kind)
  (unless (and (quiver-pgtk-span-visible-p quiver-pgtk-span-source quiver-pgtk-span-owner)
               (not (quiver-pgtk-span-visible-p quiver-pgtk-span-source quiver-pgtk-span-other))
               (eq (and (quiver-pgtk-span-visible-p quiver-pgtk-span-target quiver-pgtk-span-owner) t)
                   (eq kind 'local))
               (eq (and (quiver-pgtk-span-visible-p quiver-pgtk-span-target quiver-pgtk-span-other) t)
                   (not (eq kind 'hidden))))
    (error "Fixture has incorrect endpoint visibility for %S" kind)))

(defun quiver-pgtk-span-style-buffer ()
  (setq-local mode-line-format nil cursor-type nil truncate-lines t
              quiver-line-width 3.0
              quiver-opacity .65))

(defun quiver-pgtk-span-record (session directory info)
  (let* ((geometry (quiver--session-last-geometry session))
         (record (list :root_x (plist-get info :origin-x)
                       :root_y (plist-get info :origin-y)
                       :scale (plist-get info :scale)
                       :output_scale quiver-pgtk-span-scale
                       :clip (plist-get geometry :clip)
                       :curve (car (plist-get geometry :curves))
                       :remote_clip (quiver--edges-to-clip
                                     (window-inside-pixel-edges quiver-pgtk-span-other))
                       :style (with-current-buffer (quiver--session-buffer session)
                                (quiver--style quiver-pgtk-span-frame)))))
    (with-temp-file (expand-file-name (concat directory "/geometry.json")
                                     quiver-pgtk-span-output)
      (insert (json-serialize record)))
    (quiver-pgtk-span-log "GTK %s: %S" directory info)))

(defun quiver-pgtk-span-set-up ()
  (delete-other-windows)
  (let* ((side (pop quiver-pgtk-span-directions))
         (owner (selected-window))
         (third (split-window owner nil (if (eq side 'right) 'below 'right)))
         (other (split-window owner nil side))
         (buffer (get-buffer-create "*Quiver spanning document*"))
         (sibling-buffer (get-buffer-create "*Quiver independent document*")))
    (setq quiver-pgtk-span-output (expand-file-name (symbol-name side) quiver-pgtk-span-base)
          quiver-pgtk-span-owner owner quiver-pgtk-span-other other quiver-pgtk-span-third third
          quiver-pgtk-span-buffer buffer quiver-pgtk-span-session nil quiver-pgtk-span-sibling nil
          quiver-pgtk-span-paints 0
          quiver-pgtk-span-renderer nil
          quiver-pgtk-span-sibling-renderer nil
          quiver-pgtk-span-original-info nil)
    (dolist (directory '("sibling" "expanded" "local" "hidden"))
      (make-directory (expand-file-name directory quiver-pgtk-span-output) t))
    (with-current-buffer buffer
      (erase-buffer)
      (quiver-pgtk-span-style-buffer)
      (dotimes (i 100)
        (pcase i
          (40 (insert "    ")
              (setq quiver-pgtk-span-source (cons (point) (+ (point) 5)))
              (insert "alpha       definition\n"))
          (46 (insert "                 ")
              (setq quiver-pgtk-span-target (cons (point) (+ (point) 5)))
              (insert "bravo       reference\n"))
          (_ (insert (format "    native glyphs %03d    text\n" i)))))
      (set-buffer-modified-p nil))
    (with-current-buffer sibling-buffer
      (erase-buffer)
      (quiver-pgtk-span-style-buffer)
      (insert "Independent third split\n\n    gamma     definition\n\n"
              "      text underneath\n\n                delta     reference\n"
              "More independent text\n")
      (set-buffer-modified-p nil))
    (set-window-buffer owner buffer)
    (set-window-buffer other buffer)
    (set-window-buffer third sibling-buffer)
    (select-window owner)
    (redisplay t)
    (let ((height (window-body-height owner)))
      (unless (>= height 12) (error "Fixture split too short: %s" height))
      (setq quiver-pgtk-span-owner-start (quiver-pgtk-span-line (max 0 (- 43 height)))
            quiver-pgtk-span-local-start (quiver-pgtk-span-line 38)
            quiver-pgtk-span-other-start (quiver-pgtk-span-line 44)
            quiver-pgtk-span-hidden-start (quiver-pgtk-span-line 65)))
    (quiver-pgtk-span-view third 1 1)
    (quiver-pgtk-span-layout 'expanded)
    (quiver-pgtk-span-park-pointer)
    ;; The first physical click dismisses Emacs' startup echo-area
    ;; message. Remove it before the baseline, and suppress subsequent
    ;; transient messages in this disposable test process. Diagnostics
    ;; use external-debugging-output, not the echo area. Keep the entire
    ;; output in the pixel comparisons, including the minibuffer.
    (let ((inhibit-message nil))
      (message nil))
    (setq inhibit-message t)
    (redisplay t)
    (quiver-pgtk-span-next 'sibling-baseline)))

(defun quiver-pgtk-span-draw-sibling ()
  (let* ((window quiver-pgtk-span-third)
         (ranges (with-current-buffer (window-buffer window)
                   (save-excursion
                     (goto-char (point-min))
                     (search-forward "gamma")
                     (let ((source (cons (- (point) 5) (point))))
                       (search-forward "delta")
                       (list source (cons (- (point) 5) (point))))))))
    (setq quiver-pgtk-span-sibling (quiver--draw-session window (car ranges)
                                                   (list (cadr ranges))))))

(defun quiver-pgtk-span-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (eq window-system 'pgtk) (display-graphic-p)
                      (not (getenv "DISPLAY")) (getenv "WAYLAND_DISPLAY"))
           (error "Expected native Wayland PGTK"))
         (setq quiver-pgtk-span-frame (selected-frame))
         (modify-frame-parameters
          quiver-pgtk-span-frame
          '((name . "Quiver Wayland spanning smoke") (undecorated . t)
            (fullscreen . fullboth) (menu-bar-lines . 0)
            (tool-bar-lines . 0) (tab-bar-lines . 0) (cursor-type . nil)
            (background-color . "#20242c") (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-pgtk-span-frame)
         (when-let* ((capture (getenv "QUIVER_CAPTURE_WINDOW")))
           (quiver-pgtk-span-run "xdotool" "windowfocus" "--sync" capture))
         (quiver-pgtk-span-park-pointer)
         (quiver-pgtk-span-next 'setup 1))
        ('setup (quiver-pgtk-span-set-up))
        ('sibling-baseline
         (quiver-pgtk-span-check-layout 'expanded)
         (quiver-pgtk-span-shot "sibling/before")
         (quiver-pgtk-span-draw-sibling)
         (quiver-pgtk-span-next 'expanded-baseline))
        ('expanded-baseline
         (let ((info (quiver-pgtk-span-ready quiver-pgtk-span-sibling
                                       (quiver--edges-to-clip
                                        (window-inside-pixel-edges quiver-pgtk-span-third)))))
           (if (not info) (quiver-pgtk-span-retry stage)
             (setq quiver-pgtk-span-sibling-info info
                   quiver-pgtk-span-sibling-renderer
                   (quiver--session-renderer quiver-pgtk-span-sibling)
                   quiver-pgtk-span-sibling-geometry
                   (quiver--session-last-geometry quiver-pgtk-span-sibling))
             (quiver-pgtk-span-record quiver-pgtk-span-sibling "sibling" info)
             (quiver-pgtk-span-shot "sibling/overlay")
             (quiver-pgtk-span-shot "expanded/before")
             (quiver-pgtk-span-layout 'local)
             (quiver-pgtk-span-next 'local-baseline))))
        ('local-baseline
         (quiver-pgtk-span-check-layout 'local)
         (quiver-pgtk-span-check-sibling)
         (quiver-pgtk-span-shot "local/before")
         (quiver-pgtk-span-layout 'hidden)
         (quiver-pgtk-span-next 'hidden-baseline))
        ('hidden-baseline
         (quiver-pgtk-span-check-layout 'hidden)
         (quiver-pgtk-span-check-sibling)
         (quiver-pgtk-span-shot "hidden/before")
         (quiver-pgtk-span-layout 'expanded)
         (quiver-pgtk-span-next 'draw))
        ('draw
         (quiver-pgtk-span-check-layout 'expanded)
         (setq quiver-pgtk-span-session
               (quiver--draw-session quiver-pgtk-span-owner quiver-pgtk-span-source
                                     (list quiver-pgtk-span-target) nil t)
               quiver-pgtk-span-renderer (quiver--session-renderer quiver-pgtk-span-session))
         (quiver-pgtk-span-next 'expanded))
        ('expanded
         (let ((info (quiver-pgtk-span-ready quiver-pgtk-span-session (quiver-pgtk-span-clip t))))
           (if (not info) (quiver-pgtk-span-retry stage)
             (quiver-pgtk-span-check-sibling)
             (setq quiver-pgtk-span-original (quiver--session-last-geometry quiver-pgtk-span-session)
                   quiver-pgtk-span-original-info info)
             (quiver-pgtk-span-record quiver-pgtk-span-session "expanded" info)
             (quiver-pgtk-span-shot "expanded/overlay")
             (let ((xy (split-string
                        (quiver-pgtk-span-run "python3" "tests/quiver-pgtk-span-pixels.py"
                                         quiver-pgtk-span-output "--hit" "expanded"))))
               (apply #'quiver-pgtk-span-run "python3" "tests/quiver-pgtk-pointer.py" xy))
             (quiver-pgtk-span-next 'press .35))))
        ('press
         (quiver-pgtk-span-run "xdotool" "mousedown" "1")
         (quiver-pgtk-span-next 'release .12))
        ('release
         (quiver-pgtk-span-run "xdotool" "mouseup" "1")
         (quiver-pgtk-span-next 'clicked))
        ('clicked
         (unless (eq (selected-window) quiver-pgtk-span-other)
           (error "Click on spanning stroke did not select its underlying split"))
         (quiver-pgtk-span-check-sibling)
         (select-window quiver-pgtk-span-owner)
         (quiver-pgtk-span-park-pointer)
         ;; Actual scroll/layout hooks must update the same native session.
         (setq quiver-pgtk-span-paints
               (plist-get (quiver-pgtk-span-info quiver-pgtk-span-session) :paints))
         (quiver-pgtk-span-layout 'local)
         (quiver-pgtk-span-next 'local))
        ('local
         (let ((info (quiver-pgtk-span-ready quiver-pgtk-span-session
                                             (quiver-pgtk-span-clip nil)
                                             quiver-pgtk-span-paints)))
           (if (not info) (quiver-pgtk-span-retry stage)
             (quiver-pgtk-span-check-layout 'local)
             (quiver-pgtk-span-check-sibling)
             (unless (and (eq quiver-pgtk-span-renderer
                              (quiver--session-renderer quiver-pgtk-span-session))
                          (= (plist-get info :geometry-generation)
                             (plist-get quiver-pgtk-span-original-info :geometry-generation)))
               (error "Live clip shrink replaced the GTK binding"))
             (quiver-pgtk-span-record quiver-pgtk-span-session "local" info)
             (quiver-pgtk-span-shot "local/overlay")
             (quiver-pgtk-span-layout 'hidden)
             (quiver-pgtk-span-next 'hidden))))
        ('hidden
         (let ((info (quiver-pgtk-span-info quiver-pgtk-span-session)))
           (if (or (not (quiver--session-owned-p quiver-pgtk-span-session))
                   (plist-get (quiver--session-last-geometry quiver-pgtk-span-session) :curves)
                   (not (plist-get info :bound))
                   (plist-get info :active))
               (quiver-pgtk-span-retry stage)
             (quiver-pgtk-span-check-layout 'hidden)
             (quiver-pgtk-span-check-sibling)
             (quiver-pgtk-span-shot "hidden/overlay")
             (setq quiver-pgtk-span-paints (plist-get info :paints))
             (quiver-pgtk-span-layout 'expanded)
             (quiver-pgtk-span-next 'restored))))
        ('restored
         (let ((info (quiver-pgtk-span-ready quiver-pgtk-span-session
                                             (quiver-pgtk-span-clip t)
                                             quiver-pgtk-span-paints)))
           (if (not info) (quiver-pgtk-span-retry stage)
             (unless (equal quiver-pgtk-span-original
                            (quiver--session-last-geometry quiver-pgtk-span-session))
               (error "Restoring the viewport changed spanning geometry"))
             (quiver-pgtk-span-check-sibling)
             (unless (eq quiver-pgtk-span-renderer
                         (quiver--session-renderer quiver-pgtk-span-session))
               (error "Restored span replaced its GTK binding"))
             (quiver-pgtk-span-shot "expanded/restored")
             (quiver--clear-session quiver-pgtk-span-session)
             (quiver-pgtk-span-next 'expanded-cleared))))
        ('expanded-cleared
         (if (not (quiver-pgtk-span-cleared-p quiver-pgtk-span-session))
             (quiver-pgtk-span-retry stage)
           (quiver-pgtk-span-check-sibling)
           (quiver-pgtk-span-shot "expanded/after")
           (quiver-pgtk-span-layout 'local)
           (quiver-pgtk-span-next 'local-cleared)))
        ('local-cleared
         (quiver-pgtk-span-check-layout 'local)
         (quiver-pgtk-span-check-sibling)
         (quiver-pgtk-span-shot "local/after")
         ;; Restore the original viewport before the sibling baseline pair.
         (quiver-pgtk-span-layout 'expanded)
         (quiver-pgtk-span-next 'sibling-clear))
        ('sibling-clear
         (quiver-pgtk-span-check-layout 'expanded)
         (quiver-pgtk-span-check-sibling)
         (quiver--clear-session quiver-pgtk-span-sibling)
         (quiver-pgtk-span-next 'finish))
        ('finish
         (when quiver--sessions (error "Drawing owners leaked after clear"))
         (if (not (quiver-pgtk-span-cleared-p quiver-pgtk-span-sibling))
             (quiver-pgtk-span-retry stage)
           (quiver-pgtk-span-shot "sibling/after")
           (quiver-pgtk-span-log "%s" (quiver-pgtk-span-run "python3" "tests/quiver-pgtk-span-pixels.py"
                                                 quiver-pgtk-span-output))
           (if quiver-pgtk-span-directions (quiver-pgtk-span-next 'setup)
             (kill-emacs 0))))
        (_ (error "Unexpected spanning smoke stage: %S" stage)))
    (error
     (quiver-pgtk-span-log "Wayland spanning failure (%S / %S): %S" quiver-pgtk-span-output stage err)
     (quiver-pgtk-span-log "Native diagnostics: %S"
                      (ignore-errors (quiver-pgtk-span-info quiver-pgtk-span-session)))
     (quiver-pgtk-span-log "Sibling diagnostics: %S"
                      (ignore-errors (quiver-pgtk-span-info quiver-pgtk-span-sibling)))
     (ignore-errors (quiver-pgtk-span-shot "failure"))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time .5 nil #'quiver-pgtk-span-step 'start)
;;; quiver-pgtk-span-smoke.el ends here
