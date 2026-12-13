;;; quiver-x11-span-smoke.el --- Real spanning X11 drawing -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'json)
(require 'cl-lib)

(defvar quiver-span-base (or (getenv "QUIVER_PROBE_OUTPUT")
                            (make-temp-file "quiver-x11-span-" t)))
(defvar quiver-span-expected
  (if (equal (getenv "QUIVER_PROBE_EXPECT") "alpha") 'alpha 'binary))
(defvar quiver-span-directions '(right below))
(defvar quiver-span-output nil)
(defvar quiver-span-frame nil)
(defvar quiver-span-owner nil)
(defvar quiver-span-other nil)
(defvar quiver-span-third nil)
(defvar quiver-span-buffer nil)
(defvar quiver-span-source nil)
(defvar quiver-span-target nil)
(defvar quiver-span-local-start nil)
(defvar quiver-span-owner-start nil)
(defvar quiver-span-other-start nil)
(defvar quiver-span-hidden-start nil)
(defvar quiver-span-session nil)
(defvar quiver-span-sibling nil)
(defvar quiver-span-sibling-info nil)
(defvar quiver-span-original nil)
(defvar quiver-span-original-info nil)
(defvar quiver-span-restore-count 0)
(defvar quiver-span-ids nil)
(defvar quiver-span-deadline nil)

(defun quiver-span-log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun quiver-span-run (program &rest args)
  (with-temp-buffer
    (unless (eq 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-span-shot (path)
  (quiver-span-run "scrot" "-o"
                   (expand-file-name (concat path ".png") quiver-span-output)))

(defun quiver-span-next (stage &optional delay)
  (setq quiver-span-deadline (+ (float-time) 8))
  (run-at-time (or delay .4) nil #'quiver-span-step stage))

(defun quiver-span-retry (stage)
  (if (< (float-time) quiver-span-deadline)
      (run-at-time .1 nil #'quiver-span-step stage)
    (error "Native state did not settle at %S: %S / %S" stage
           (and quiver-span-session (quiver--session-last-geometry quiver-span-session))
           (and quiver-span-session (quiver-span-info quiver-span-session)))))

(defun quiver-span-info (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-span-ready (session clip)
  (when (quiver--session-last-error session)
    (error "Native spanning update failed: %S" (quiver--session-last-error session)))
  (let ((info (quiver-span-info session))
        (geometry (quiver--session-last-geometry session)))
    (and (quiver--session-owned-p session)
         (plist-get info :mapped)
         (eq (plist-get info :opacity-mode) quiver-span-expected)
         (eq (plist-get info :placement)
             (if (equal (getenv "QUIVER_COMPOSITOR") "1") 'sibling 'child))
         (= 0 (or (plist-get info :input-rectangles) -1))
         (> (or (plist-get info :window) 0) 0)
         (equal (plist-get geometry :clip) clip)
         (= 1 (length (plist-get geometry :curves)))
         info)))

(defun quiver-span-check-sibling ()
  (let ((now (quiver-span-ready quiver-span-sibling
                                (quiver--edges-to-clip
                                 (window-inside-pixel-edges quiver-span-third)))))
    (unless (and now (cl-every (lambda (key)
                                (equal (plist-get now key)
                                       (plist-get quiver-span-sibling-info key)))
                              '(:window :worker :serial)))
      (error "Independent sibling changed: %S -> %S" quiver-span-sibling-info now))))

(defun quiver-span-clip (spanning)
  (quiver--edges-to-clip
   (if spanning
       (quiver--bounding-edges
        (mapcar #'window-inside-pixel-edges (list quiver-span-owner quiver-span-other)))
     (window-inside-pixel-edges quiver-span-owner))))

(defun quiver-span-line (line)
  (with-current-buffer quiver-span-buffer
    (save-excursion (goto-char (point-min)) (forward-line line) (point))))

(defun quiver-span-view (window start position)
  (set-window-point window position)
  (set-window-start window start)
  (set-window-hscroll window 0)
  (set-window-vscroll window 0))

(defun quiver-span-layout (kind)
  (quiver-span-view quiver-span-owner
                    (if (eq kind 'local) quiver-span-local-start quiver-span-owner-start)
                    (car quiver-span-source))
  (if (eq kind 'hidden)
      (quiver-span-view quiver-span-other quiver-span-hidden-start quiver-span-hidden-start)
    (quiver-span-view quiver-span-other quiver-span-other-start (car quiver-span-target)))
  (redisplay t))

(defun quiver-span-visible-p (range window)
  (let ((marker-range (quiver--make-range range quiver-span-buffer))
        (edges (window-inside-pixel-edges window)))
    (unwind-protect
        (quiver--range-rect marker-range window (quiver--edge-width edges)
                            (quiver--edge-height edges))
      (quiver--free-range marker-range))))

(defun quiver-span-check-layout (kind)
  (unless (and (quiver-span-visible-p quiver-span-source quiver-span-owner)
               (not (quiver-span-visible-p quiver-span-source quiver-span-other))
               (eq (and (quiver-span-visible-p quiver-span-target quiver-span-owner) t)
                   (eq kind 'local))
               (eq (and (quiver-span-visible-p quiver-span-target quiver-span-other) t)
                   (not (eq kind 'hidden))))
    (error "Fixture has incorrect endpoint visibility for %S" kind)))

(defun quiver-span-style-buffer ()
  (setq-local mode-line-format nil cursor-type nil truncate-lines t
              quiver-line-width 3.0
              quiver-opacity (if (eq quiver-span-expected 'alpha) .65 1.0)))

(defun quiver-span-record (session directory info)
  (let* ((geometry (quiver--session-last-geometry session))
         (record (list :window (plist-get info :window)
                       :parent (string-to-number
                                (frame-parameter quiver-span-frame 'window-id))
                       :root_x (plist-get info :root-x) :root_y (plist-get info :root-y)
                       :mode (symbol-name quiver-span-expected)
                       :placement (symbol-name (plist-get info :placement))
                       :clip (plist-get geometry :clip)
                       :curve (car (plist-get geometry :curves))
                       :remote_clip (quiver--edges-to-clip
                                     (window-inside-pixel-edges quiver-span-other))
                       :style (with-current-buffer (quiver--session-buffer session)
                                (quiver--style quiver-span-frame)))))
    (with-temp-file (expand-file-name (concat directory "/geometry.json")
                                     quiver-span-output)
      (insert (json-serialize record)))
    (quiver-span-run "python3" "tests/quiver-x11-span-pixels.py"
                     quiver-span-output "--bounds" directory)))

(defun quiver-span-set-up ()
  (delete-other-windows)
  (let* ((side (pop quiver-span-directions))
         (owner (selected-window))
         (third (split-window owner nil (if (eq side 'right) 'below 'right)))
         (other (split-window owner nil side))
         (buffer (get-buffer-create "*Quiver spanning document*"))
         (sibling-buffer (get-buffer-create "*Quiver independent document*")))
    (setq quiver-span-output (expand-file-name (symbol-name side) quiver-span-base)
          quiver-span-owner owner quiver-span-other other quiver-span-third third
          quiver-span-buffer buffer quiver-span-session nil quiver-span-sibling nil
          quiver-span-ids nil
          quiver-span-restore-count 0)
    (dolist (directory '("sibling" "expanded" "local" "hidden"))
      (make-directory (expand-file-name directory quiver-span-output) t))
    (with-current-buffer buffer
      (erase-buffer)
      (quiver-span-style-buffer)
      (dotimes (i 100)
        (pcase i
          (40 (insert "    ")
              (setq quiver-span-source (cons (point) (+ (point) 5)))
              (insert "alpha       definition\n"))
          (46 (insert "                 ")
              (setq quiver-span-target (cons (point) (+ (point) 5)))
              (insert "bravo       reference\n"))
          (_ (insert (format "    native glyphs %03d    text\n" i)))))
      (set-buffer-modified-p nil))
    (with-current-buffer sibling-buffer
      (erase-buffer)
      (quiver-span-style-buffer)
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
      (setq quiver-span-owner-start (quiver-span-line (max 0 (- 43 height)))
            quiver-span-local-start (quiver-span-line 38)
            quiver-span-other-start (quiver-span-line 44)
            quiver-span-hidden-start (quiver-span-line 65)))
    (quiver-span-view third 1 1)
    (quiver-span-layout 'expanded)
    (quiver-span-next 'sibling-baseline)))

(defun quiver-span-draw-sibling ()
  (let* ((window quiver-span-third)
         (ranges (with-current-buffer (window-buffer window)
                   (save-excursion
                     (goto-char (point-min))
                     (search-forward "gamma")
                     (let ((source (cons (- (point) 5) (point))))
                       (search-forward "delta")
                       (list source (cons (- (point) 5) (point))))))))
    (setq quiver-span-sibling (quiver--draw-session window (car ranges)
                                                   (list (cadr ranges))))))

(defun quiver-span-window-exists-p (id)
  (eq 0 (call-process "xwininfo" nil nil nil "-id" (number-to-string id))))

(defun quiver-span-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (display-graphic-p) (eq window-system 'x))
           (error "Expected graphical X11 Emacs"))
         (setq quiver-span-frame (selected-frame)
               quiver-routing (if (equal (getenv "QUIVER_PROBE_ROUTING") "obstacle-aware")
                                  'obstacle-aware 'adaptive)
               quiver-x11-rendering
               (if (equal (getenv "QUIVER_MULTI_RENDERER") "alpha") 'alpha 'binary))
         (modify-frame-parameters
          quiver-span-frame
          '((name . "Quiver X11 spanning smoke") (menu-bar-lines . 0)
            (tool-bar-lines . 0) (tab-bar-lines . 0) (cursor-type . nil)
            (background-color . "#20242c") (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-span-frame)
         (delete-other-windows)
         (set-frame-size quiver-span-frame 110 40)
         (set-frame-position quiver-span-frame 100 80)
         (quiver-span-run "xdotool" "windowactivate" "--sync"
                           (format "%s" (frame-parameter quiver-span-frame 'outer-window-id)))
         (quiver-span-run "xdotool" "mousemove" "10" "10")
         (quiver-span-next 'setup .6))
        ('setup (quiver-span-set-up))
        ('sibling-baseline
         (quiver-span-check-layout 'expanded)
         (quiver-span-shot "sibling/before")
         (quiver-span-draw-sibling)
         (quiver-span-next 'expanded-baseline))
        ('expanded-baseline
         (let ((info (quiver-span-ready quiver-span-sibling
                                       (quiver--edges-to-clip
                                        (window-inside-pixel-edges quiver-span-third)))))
           (if (not info) (quiver-span-retry stage)
             (setq quiver-span-sibling-info info)
             (quiver-span-record quiver-span-sibling "sibling" info)
             (quiver-span-shot "sibling/overlay")
             (quiver-span-shot "expanded/before")
             (quiver-span-layout 'local)
             (quiver-span-next 'local-baseline))))
        ('local-baseline
         (quiver-span-check-layout 'local)
         (quiver-span-check-sibling)
         (quiver-span-shot "local/before")
         (quiver-span-layout 'hidden)
         (quiver-span-next 'hidden-baseline))
        ('hidden-baseline
         (quiver-span-check-layout 'hidden)
         (quiver-span-check-sibling)
         (quiver-span-shot "hidden/before")
         (quiver-span-layout 'expanded)
         (quiver-span-next 'draw))
        ('draw
         (quiver-span-check-layout 'expanded)
         (setq quiver-span-session
               (quiver--draw-session quiver-span-owner quiver-span-source
                                     (list quiver-span-target) nil t))
         (quiver-span-next 'expanded))
        ('expanded
         (let ((info (quiver-span-ready quiver-span-session (quiver-span-clip t))))
           (if (not info) (quiver-span-retry stage)
             (quiver-span-check-sibling)
             (setq quiver-span-original (quiver--session-last-geometry quiver-span-session)
                   quiver-span-original-info info)
             (push (plist-get info :window) quiver-span-ids)
             (quiver-span-record quiver-span-session "expanded" info)
             (quiver-span-shot "expanded/overlay")
             (let ((xy (split-string
                        (quiver-span-run "python3" "tests/quiver-x11-span-pixels.py"
                                         quiver-span-output "--hit" "expanded"))))
               (apply #'quiver-span-run "xdotool" "mousemove" xy))
             (quiver-span-next 'press .2))))
        ('press
         (quiver-span-run "xdotool" "mousedown" "1")
         (quiver-span-next 'release .12))
        ('release
         (quiver-span-run "xdotool" "mouseup" "1")
         (quiver-span-next 'clicked))
        ('clicked
         (unless (eq (selected-window) quiver-span-other)
           (error "Click on spanning stroke did not select its underlying split"))
         (quiver-span-check-sibling)
         (select-window quiver-span-owner)
         (quiver-span-run "xdotool" "mousemove" "10" "10")
         ;; Actual scroll/layout hooks must update the same native session.
         (quiver-span-layout 'local)
         (quiver-span-next 'local))
        ('local
         (let ((info (quiver-span-ready quiver-span-session (quiver-span-clip nil))))
           (if (not info) (quiver-span-retry stage)
             (quiver-span-check-layout 'local)
             (quiver-span-check-sibling)
             ;; Resizing an existing mapped surface must not replace the
             ;; helper or its X window. Hide may still retire that window.
             (dolist (key '(:window :worker))
               (unless (equal (plist-get info key)
                              (plist-get quiver-span-original-info key))
                 (error "Live clip shrink replaced native ownership: %S -> %S"
                        quiver-span-original-info info)))
             (push (plist-get info :window) quiver-span-ids)
             (quiver-span-record quiver-span-session "local" info)
             (quiver-span-shot "local/overlay")
             (quiver-span-layout 'hidden)
             (quiver-span-next 'hidden))))
        ('hidden
         (let ((info (quiver-span-info quiver-span-session)))
           (if (or (not (quiver--session-owned-p quiver-span-session))
                   (plist-get (quiver--session-last-geometry quiver-span-session) :curves)
                   (plist-get info :mapped)
                   (memq (plist-get info :alpha-status) '(pending hiding)))
               (quiver-span-retry stage)
             (quiver-span-check-layout 'hidden)
             (quiver-span-check-sibling)
             ;; The stable renderer may unmap or destroy its native window
             ;; on hide. In either case no old surface may remain viewable.
             (quiver-span-run "python3" "tests/quiver-x11-span-pixels.py"
                              quiver-span-output "--hidden"
                              (number-to-string (car quiver-span-ids)))
             (quiver-span-shot (format "hidden/overlay-%d"
                                       (1+ quiver-span-restore-count)))
             (quiver-span-layout 'expanded)
             (quiver-span-next 'restored))))
        ('restored
         (let ((info (quiver-span-ready quiver-span-session (quiver-span-clip t))))
           (if (not info) (quiver-span-retry stage)
             (unless (equal quiver-span-original
                            (quiver--session-last-geometry quiver-span-session))
               (error "Restoring the viewport changed spanning geometry"))
             (quiver-span-check-sibling)
             ;; A compositor helper may recreate its window after hiding.
             ;; It must retain the same worker, session and geometry.
             (unless (equal (plist-get info :worker)
                            (plist-get quiver-span-original-info :worker))
               (error "Hide/restore replaced native worker: %S -> %S"
                      quiver-span-original-info info))
             (push (plist-get info :window) quiver-span-ids)
             (cl-incf quiver-span-restore-count)
             (quiver-span-shot (format "expanded/restored-%d" quiver-span-restore-count))
             ;; Capture independent X server/pixmap evidence while the
             ;; failed presentation still exists, without triggering a
             ;; repair or changing the pixel assertions.
             (quiver-span-log "%s"
               (quiver-span-run "python3" "tests/quiver-x11-span-pixels.py"
                                quiver-span-output "--restore-evidence"
                                (number-to-string quiver-span-restore-count)
                                (number-to-string (plist-get info :window))))
             (if (< quiver-span-restore-count 3)
                 (progn
                   (quiver-span-layout 'hidden)
                   (quiver-span-next 'hidden))
               (quiver--clear-session quiver-span-session)
               (quiver-span-next 'expanded-cleared)))))
        ('expanded-cleared
         (if (cl-some #'quiver-span-window-exists-p quiver-span-ids)
             (quiver-span-retry stage)
           (quiver-span-check-sibling)
           (quiver-span-shot "expanded/after")
           (quiver-span-layout 'local)
           (quiver-span-next 'local-cleared)))
        ('local-cleared
         (quiver-span-check-layout 'local)
         (quiver-span-check-sibling)
         (quiver-span-shot "local/after")
         (quiver--clear-session quiver-span-sibling)
         (quiver-span-next 'finish))
        ('finish
         (when quiver--sessions (error "Drawing owners leaked after clear"))
         (if (quiver-span-window-exists-p (plist-get quiver-span-sibling-info :window))
             (quiver-span-retry stage)
           (quiver-span-shot "sibling/after")
           (quiver-span-log "%s" (quiver-span-run "python3" "tests/quiver-x11-span-pixels.py"
                                                 quiver-span-output))
           (when (eq quiver-routing 'obstacle-aware)
             (unless (and (> quiver--routing-evaluations 0)
                          (> quiver--routing-glyph-probes 0)
                          (> quiver--routing-cache-hits 0))
               (error "Expected actual sampled glyph routing and cache reuse"))
             (quiver-span-log "Obstacle-aware real glyph probes=%d candidate scores=%d route-cache hits=%d"
                              quiver--routing-glyph-probes quiver--routing-evaluations
                              quiver--routing-cache-hits))
           (if quiver-span-directions (quiver-span-next 'setup)
             (kill-emacs 0))))
        (_ (error "Unexpected spanning smoke stage: %S" stage)))
    (error
     (quiver-span-log "X11 spanning failure (%S / %S): %S" quiver-span-output stage err)
     (quiver-span-log "Native diagnostics: %S"
                      (ignore-errors (quiver-span-info quiver-span-session)))
     (quiver-span-log "Sibling diagnostics: %S"
                      (ignore-errors (quiver-span-info quiver-span-sibling)))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time .5 nil #'quiver-span-step 'start)
;;; quiver-x11-span-smoke.el ends here
