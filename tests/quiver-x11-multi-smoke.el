;;; quiver-x11-multi-smoke.el --- Real X11 split surface isolation -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'json)
(require 'cl-lib)

(defvar quiver-multi-output (or (getenv "QUIVER_PROBE_OUTPUT")
                                (make-temp-file "quiver-x11-multi-" t)))
(defvar quiver-multi-expected
  (if (equal (getenv "QUIVER_PROBE_EXPECT") "alpha") 'alpha 'binary))
(defvar quiver-multi-frame nil)
(defvar quiver-multi-entries nil)

(cl-defstruct quiver-multi-entry
  window buffer source target session original)

(defun quiver-multi-run (program &rest args)
  (with-temp-buffer
    (unless (eq 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-multi-log (format-string &rest args)
  (princ (concat (apply #'format format-string args) "\n")
         #'external-debugging-output))

(defun quiver-multi-shot (name)
  (quiver-multi-run "scrot" "-o"
                    (expand-file-name (concat name ".png") quiver-multi-output)))

(defun quiver-multi-await (predicate description)
  (let ((deadline (+ (float-time) 8)) value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil .05)
      (redisplay t))
    (or value (error "Timed out: %s" description))))

(defun quiver-multi-native (entry)
  (funcall (quiver--renderer-inspect
            (quiver--session-renderer (quiver-multi-entry-session entry)))))

(defun quiver-multi-drawn (entry mode)
  (let ((info (quiver-multi-native entry)))
    (when (and (plist-get info :mapped)
               (eq (plist-get info :opacity-mode) mode)
               (eq (plist-get info :placement)
                   (if (equal (getenv "QUIVER_COMPOSITOR") "1")
                       'sibling 'child))
               (= 0 (or (plist-get info :input-rectangles) -1))
               (> (or (plist-get info :window) 0) 0))
      info)))

(defun quiver-multi-same-owner (entry)
  (let ((original (quiver-multi-entry-original entry))
        (now (quiver-multi-drawn entry quiver-multi-expected)))
    (unless (and now
                 (equal (plist-get original :window) (plist-get now :window))
                 (equal (plist-get original :worker) (plist-get now :worker))
                 (equal (plist-get original :serial) (plist-get now :serial)))
      (error "Sibling surface changed: %S -> %S" original now))
    now))

(defun quiver-multi-window-exists-p (id)
  (eq 0 (call-process "xwininfo" nil nil nil "-id" (number-to-string id))))

(defun quiver-multi-prepare-buffer (window index)
  (let ((buffer (get-buffer-create (format "*Quiver X11 split %d*" index)))
        source target)
    (with-current-buffer buffer
      (erase-buffer)
      (setq-local mode-line-format nil)
      (setq-local cursor-type nil)
      (setq-local truncate-lines t)
      (setq-local quiver-line-width (if (= index 0) 3.0 2.5))
      (setq-local quiver-opacity (if (eq quiver-x11-rendering 'alpha) .65 1.0))
      (insert (format "Independent X11 surface %d\n\n" index)
              (if (= index 0) "    " "                   "))
      (setq source (cons (point) (+ (point) 5)))
      (insert (if (= index 0) "alpha" "gamma")
              "     definition\n       visible text underneath\n"
              (if (= index 0) "                   " "    "))
      (setq target (cons (point) (+ (point) 5)))
      (insert (if (= index 0) "bravo" "delta")
              "     reference\n\nEach split has its own native lifetime.\n")
      (goto-char (car source))
      (set-buffer-modified-p nil))
    (set-window-buffer window buffer)
    (set-window-start window 1)
    (set-window-point window (car source))
    (make-quiver-multi-entry :window window :buffer buffer
                             :source source :target target)))

(defun quiver-multi-click (entry)
  (let* ((window (quiver-multi-entry-window entry))
         (buffer (quiver-multi-entry-buffer entry))
         (edges (window-inside-pixel-edges window))
         (range (quiver--make-range (quiver-multi-entry-target entry) buffer)))
    (unwind-protect
        (let ((rect (quiver--range-rect range window
                                        (- (nth 2 edges) (nth 0 edges))
                                        (- (nth 3 edges) (nth 1 edges)))))
          (unless rect (error "Target glyph not visible"))
          (quiver-multi-run
           "xdotool" "mousemove" "--window"
           (format "%s" (frame-parameter quiver-multi-frame 'window-id))
           (number-to-string (+ (car edges) (floor (+ (car rect) 2))))
           (number-to-string (+ (cadr edges) (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))
           "click" "1"))
      (quiver--free-range range))))

(defun quiver-multi-check-click (entry)
  (let ((window (quiver-multi-entry-window entry))
        (target (quiver-multi-entry-target entry)))
    (unless (and (eq window (selected-window))
                 (<= (car target) (window-point window))
                 (< (window-point window) (cdr target)))
      (error "Physical click did not reach split %S: selected=%S point=%S target=%S"
             window (selected-window) (window-point window) target))))

(defun quiver-multi-record (entry)
  (let* ((session (quiver-multi-entry-session entry))
         (geometry (quiver--session-last-geometry session))
         (info (quiver-multi-entry-original entry))
         (curves (plist-get geometry :curves)))
    (unless (= (length curves) 1)
      (error "Expected one real cubic: %S" geometry))
    (list :window (plist-get info :window)
          :parent (string-to-number (frame-parameter quiver-multi-frame 'window-id))
          :root_x (plist-get info :root-x)
          :root_y (plist-get info :root-y)
          :clip (plist-get geometry :clip)
          :curve (car curves)
          :style (with-current-buffer (quiver-multi-entry-buffer entry)
                   (quiver--style quiver-multi-frame))
          :mode (symbol-name quiver-multi-expected)
          :placement (symbol-name (plist-get info :placement)))))

(defun quiver-multi-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (display-graphic-p) (eq window-system 'x))
           (error "Expected native X11 Emacs"))
         (make-directory quiver-multi-output t)
         (setq quiver-x11-rendering
               (if (equal (getenv "QUIVER_MULTI_RENDERER") "alpha") 'alpha 'binary)
               quiver-multi-frame (selected-frame))
         (modify-frame-parameters
          quiver-multi-frame
          '((name . "Quiver independent X11 splits")
            (menu-bar-lines . 0) (tool-bar-lines . 0)
            (tab-bar-lines . 0) (cursor-type . nil)
            (background-color . "#20242c") (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-multi-frame)
         (delete-other-windows)
         (set-frame-size quiver-multi-frame 90 32)
         (set-frame-position quiver-multi-frame 100 100)
         (run-at-time .5 nil #'quiver-multi-step 'setup))
        ('setup
         (let* ((a (selected-window)) (b (split-window-below)))
           (setq quiver-multi-entries
                 (list (quiver-multi-prepare-buffer a 0)
                       (quiver-multi-prepare-buffer b 1))))
         (redisplay t)
         (run-at-time .5 nil #'quiver-multi-step 'draw))
        ('draw
         (quiver-multi-run "xdotool" "mousemove" "10" "10")
         (quiver-multi-shot "before")
         (dolist (entry quiver-multi-entries)
           (setf (quiver-multi-entry-session entry)
                 (quiver--draw-session (quiver-multi-entry-window entry)
                                        (quiver-multi-entry-source entry)
                                        (list (quiver-multi-entry-target entry))))
           (quiver--refresh (quiver-multi-entry-session entry)))
         (run-at-time .5 nil #'quiver-multi-step 'both))
        ('both
         (dolist (entry quiver-multi-entries)
           (setf (quiver-multi-entry-original entry)
                 (quiver-multi-await
                  (lambda () (quiver-multi-drawn entry quiver-multi-expected))
                  "two independent mapped surfaces")))
         (let ((ids (mapcar (lambda (entry)
                              (plist-get (quiver-multi-entry-original entry) :window))
                            quiver-multi-entries)))
           (unless (= 2 (length (delete-dups ids)))
             (error "Both sessions used the same X11 surface")))
         (with-temp-file (expand-file-name "multi-geometry.json" quiver-multi-output)
           (insert (json-serialize (vconcat (mapcar #'quiver-multi-record
                                                    quiver-multi-entries)))))
         (quiver-multi-log "%s" (quiver-multi-run "python3"
                                                 "tests/quiver-x11-multi-pixels.py"
                                                 quiver-multi-output "--stack"))
         (quiver-multi-shot "overlay")
         (quiver-multi-click (car quiver-multi-entries))
         (run-at-time .35 nil #'quiver-multi-step 'clicked-a))
        ('clicked-a
         (quiver-multi-check-click (car quiver-multi-entries))
         (quiver-multi-click (cadr quiver-multi-entries))
         (run-at-time .35 nil #'quiver-multi-step 'clicked-b))
        ('clicked-b
         (quiver-multi-check-click (cadr quiver-multi-entries))
         (mapc #'quiver-multi-same-owner quiver-multi-entries)
         (quiver-multi-log "X11 simultaneous physical clicks passed")
         (quiver-multi-run "xdotool" "mousemove" "10" "10")
         (quiver-multi-shot "before-change")
         (let ((a (car quiver-multi-entries)))
           (with-current-buffer (quiver-multi-entry-buffer a)
             (setq-local quiver-line-width 1.5))
           (quiver--refresh (quiver-multi-entry-session a)))
         (run-at-time .5 nil #'quiver-multi-step 'narrowed))
        ('narrowed
         (let ((a (car quiver-multi-entries))
               (b (cadr quiver-multi-entries)))
           (quiver-multi-await (lambda () (quiver-multi-drawn a quiver-multi-expected))
                               "first split style update")
           (quiver-multi-same-owner b)
           (quiver-multi-shot "narrow")
           (with-current-buffer (quiver-multi-entry-buffer a)
             (setq-local quiver-line-width 3.0))
           (quiver--refresh (quiver-multi-entry-session a)))
         (run-at-time .5 nil #'quiver-multi-step 'restored))
        ('restored
         (let* ((a (car quiver-multi-entries))
                (b (cadr quiver-multi-entries))
                (now (quiver-multi-await
                      (lambda () (quiver-multi-drawn a quiver-multi-expected))
                      "restored stroke")))
           (quiver-multi-same-owner b)
           (quiver-multi-shot "restored")
           (if (eq quiver-multi-expected 'alpha)
               (let ((pid (plist-get now :worker))
                     (other (plist-get (quiver-multi-native b) :worker)))
                 (unless (and (integerp pid) (> pid 0) (not (= pid (emacs-pid)))
                              (integerp other) (/= pid other))
                   (error "Expected distinct owned alpha worker processes"))
                 (signal-process pid 'SIGTERM)
                 (run-at-time .5 nil #'quiver-multi-step 'fallback))
             (run-at-time .1 nil #'quiver-multi-step 'clear-first))))
        ('fallback
         (quiver-multi-await
          (lambda () (quiver-multi-drawn (car quiver-multi-entries) 'binary))
          "one terminated alpha worker falls back to a binary sibling")
         (quiver-multi-same-owner (cadr quiver-multi-entries))
         (let* ((a (car quiver-multi-entries))
                (info (quiver-multi-native a))
                (original (quiver-multi-entry-original a)))
           (unless (and (integerp (plist-get info :worker))
                        (> (plist-get info :worker) 0)
                        (not (equal (plist-get info :worker)
                                    (plist-get original :worker))))
             (error "Binary fallback did not own a new compositor worker: %S" info)))
         (quiver-multi-shot "fallback")
         (quiver-multi-log "X11 alpha worker loss isolated to first split")
         (run-at-time .1 nil #'quiver-multi-step 'clear-first))
        ('clear-first
         (let* ((a (car quiver-multi-entries))
                (id (plist-get (quiver-multi-native a) :window)))
           (quiver--clear-session (quiver-multi-entry-session a))
           (quiver-multi-await (lambda () (not (quiver-multi-window-exists-p id)))
                               "first native surface destruction")
           (quiver-multi-same-owner (cadr quiver-multi-entries)))
         (run-at-time .5 nil #'quiver-multi-step 'clear-second))
        ('clear-second
         (quiver-multi-shot "after-first")
         (let ((id (plist-get (quiver-multi-same-owner
                               (cadr quiver-multi-entries)) :window)))
           (quiver-clear)
           (quiver-multi-await (lambda () (not (quiver-multi-window-exists-p id)))
                               "last native surface destruction"))
         (unless (null quiver--sessions) (error "Native drawing registry not empty"))
         (run-at-time .5 nil #'quiver-multi-step 'finish))
        ('finish
         (quiver-multi-shot "after")
         (quiver-multi-log "%s" (quiver-multi-run "python3"
                                                 "tests/quiver-x11-multi-pixels.py"
                                                 quiver-multi-output))
         (quiver-multi-log "X11 simultaneous %s split surface isolation passed"
                           quiver-multi-expected)
         (kill-emacs 0))
        (_ (error "Unknown test stage %S" stage)))
    (error
     (quiver-multi-log "X11 multi-window failure at %S: %S" stage err)
     (dolist (entry quiver-multi-entries)
       (when (quiver-multi-entry-session entry)
         (quiver-multi-log "Native diagnostics: %S"
                           (ignore-errors (quiver-multi-native entry)))))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time .5 nil #'quiver-multi-step 'start)
