;;; quiver-x11-native-smoke.el --- Native X11 pixel and input checks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(require 'json)

(defvar quiver-test-x11-output (or (getenv "QUIVER_PROBE_OUTPUT")
                                  (make-temp-file "quiver-x11-" t)))
(defvar quiver-test-x11-expect 'binary)
(defvar quiver-test-x11-parent nil)
(defvar quiver-test-x11-buffer nil)
(defvar quiver-test-x11-source nil)
(defvar quiver-test-x11-target nil)
(defvar quiver-test-x11-click nil)
(defvar quiver-test-x11-window-id nil)
(defvar quiver-test-x11-instance nil)

(defun quiver-test-x11-log (format-string &rest args)
  (princ (concat (apply #'format format-string args) "\n") #'external-debugging-output))

(defun quiver-test-x11-run (program &rest args)
  (with-temp-buffer
    (unless (eq 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-test-x11-shot (name)
  (quiver-test-x11-run "scrot" "-o"
                       (expand-file-name (concat name ".png") quiver-test-x11-output)))

(defun quiver-test-x11-geometry ()
  (with-selected-frame quiver-test-x11-parent
    (let* ((window (selected-window))
           (edges (window-inside-pixel-edges window))
           (width (- (nth 2 edges) (nth 0 edges)))
           (height (- (nth 3 edges) (nth 1 edges)))
           (range (quiver--make-range quiver-test-x11-target quiver-test-x11-buffer)))
      (unwind-protect
          (let ((rect (quiver--range-rect range window width height)))
            (unless rect (error "Target glyphs not visible"))
            (setq quiver-test-x11-click
                  (list (+ (car edges) (floor (+ (car rect) 2)))
                        (+ (cadr edges) (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))))
        (quiver--free-range range)))))

(defun quiver-test-x11-click ()
  (with-current-buffer quiver-test-x11-buffer (goto-char (point-min)))
  (apply #'quiver-test-x11-run "xdotool" "mousemove" "--window"
         (format "%s" (frame-parameter quiver-test-x11-parent 'window-id))
         (append (mapcar #'number-to-string quiver-test-x11-click) '("click" "1"))))

(defun quiver-test-x11-hit-p ()
  (and (eq (selected-frame) quiver-test-x11-parent)
       (with-current-buffer quiver-test-x11-buffer
         (<= (car quiver-test-x11-target) (point) (cdr quiver-test-x11-target)))))

(defun quiver-test-x11-refresh ()
  (when-let* ((session (quiver--current-session)))
            (quiver--cancel-redraw session))
  (quiver--refresh)
  (unless (and (quiver--current-session) (not (quiver--session-last-error (quiver--current-session))))
    (error "Native draw failed: %S"
           (and (quiver--current-session) (quiver--session-last-error (quiver--current-session))))))

(defun quiver-test-x11-inspect ()
  (if (quiver--current-session)
      (funcall (quiver--renderer-inspect
                (quiver--session-renderer (quiver--current-session))))
    (funcall (quiver--renderer-inspect quiver-test-x11-instance))))

(defun quiver-test-x11-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (display-graphic-p) (eq window-system 'x))
           (error "Expected graphical X11 Emacs"))
         (make-directory quiver-test-x11-output t)
         (setq quiver-test-x11-parent (selected-frame)
               quiver-test-x11-buffer (get-buffer-create "*Quiver X11 native smoke*")
               quiver-line-width 3.0
               quiver-opacity (if (eq quiver-test-x11-expect 'alpha) 0.65 1.0))
         (modify-frame-parameters quiver-test-x11-parent
                                  '((name . "Quiver X11 native smoke")
                                    (menu-bar-lines . 0) (tool-bar-lines . 0)
                                    (tab-bar-lines . 0) (cursor-type . nil)
                                    (background-color . "#20242c")
                                    (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-test-x11-parent)
         (switch-to-buffer quiver-test-x11-buffer)
         (delete-other-windows)
         (erase-buffer)
         (setq-local mode-line-format nil)
         (setq-local cursor-type nil)
         (insert "Native X11: ordinary text must remain visible\n\n    ")
         (let ((start (point)))
           (insert "alpha")
           (setq quiver-test-x11-source (cons start (point))))
         (insert "     [parent text remains visible]\n\n"
                 "       this text sits underneath the overlay\n\n                   ")
         (let ((start (point)))
           (insert "beta")
           (setq quiver-test-x11-target (cons start (point))))
         (insert "     <-- click-through target\n\n"
                 "Cairo paths with an empty X Shape input region.")
         (goto-char (point-min))
         (set-buffer-modified-p nil)
         (set-frame-size quiver-test-x11-parent 90 24)
         (set-frame-position quiver-test-x11-parent 100 100)
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-test-x11-step 'baseline))
        ('baseline
         (quiver-test-x11-geometry)
         (quiver-test-x11-shot "before")
         (quiver-test-x11-click)
         (run-at-time 0.5 nil #'quiver-test-x11-step 'draw))
        ('draw
         (unless (quiver-test-x11-hit-p)
           (error "Baseline physical click missed the parent"))
         (with-current-buffer quiver-test-x11-buffer (goto-char (point-min)))
         (quiver-draw (selected-window) quiver-test-x11-source
                      (list quiver-test-x11-target))
         (setq quiver-test-x11-instance
               (quiver--session-renderer (quiver--current-session)))
         (quiver-test-x11-refresh)
         (run-at-time 0.5 nil #'quiver-test-x11-step 'inspect))
        ('inspect
         (let* ((info (quiver-test-x11-inspect))
                (geometry (quiver--session-last-geometry (quiver--current-session)))
                (clip (plist-get geometry :clip))
                (curves (plist-get geometry :curves)))
           (unless (and (plist-get info :mapped)
                        (eq (plist-get info :opacity-mode) quiver-test-x11-expect)
                        (eq (plist-get info :placement)
                            (if (equal (getenv "QUIVER_COMPOSITOR") "1")
                                'sibling 'child))
                        (or (eq (plist-get info :placement) 'sibling)
                            (> (plist-get info :rectangles) 0))
                        (= (plist-get info :input-rectangles) 0)
                        (= (length curves) 1))
             (error "Unexpected native surface: %S / %S" info geometry))
           (when (and (eq (plist-get info :placement) 'child)
                      (= (or (plist-get info :parent-depth) 0) 32)
                      (not (and (plist-get info :damage-repaint)
                                (> (plist-get info :repaint-count) 0))))
             (error "ARGB parent did not receive repaint notification: %S" info))
           (setq quiver-test-x11-window-id (plist-get info :window))
           (unless (eq :unchanged
                       (quiver--paint clip curves (quiver--style quiver-test-x11-parent)
                                      quiver-flip-y))
             (error "Identical geometry was not deduplicated"))
           (quiver-test-x11-log "Native surface %S" info)
           (with-temp-file (expand-file-name "geometry.json" quiver-test-x11-output)
             (insert (json-serialize
                      (list :root_x (plist-get info :root-x)
                            :root_y (plist-get info :root-y)
                            :clip clip :curve (car curves)
                            :style (quiver--style quiver-test-x11-parent))))))
         (quiver-test-x11-shot "overlay")
         (when (eq (plist-get (quiver-test-x11-inspect) :placement) 'sibling)
           ;; Synchronous external test: either compositor mode must track actual
           ;; Emacs WM movement/restacks even without new Lisp paint calls.
           (quiver-test-x11-log "%s"
             (quiver-test-x11-run "python3" "tests/quiver-x11-alpha-lifecycle.py"
               (format "%s" (frame-parameter quiver-test-x11-parent 'window-id))
               (number-to-string quiver-test-x11-window-id)
               quiver-test-x11-output)))
         (quiver-test-x11-click)
         (run-at-time 0.5 nil #'quiver-test-x11-step 'hide))
        ('hide
         (unless (quiver-test-x11-hit-p)
           (error "Native overlay intercepted a physical click"))
         (quiver-test-x11-log "Physical click passed through native overlay")
         (quiver--hide-surface)
         (unless (not (plist-get (quiver-test-x11-inspect) :mapped))
           (error "Native overlay failed to hide"))
         (when-let* ((session (quiver--current-session)))
            (quiver--cancel-redraw session))
         (quiver-clear)
         (with-current-buffer quiver-test-x11-buffer (goto-char (point-min)))
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-test-x11-step 'finish))
        ('finish
         (quiver-test-x11-shot "after")
         (unless (= 0 (plist-get (quiver-test-x11-inspect) :window))
           (error "Native surface not released"))
         (with-temp-buffer
           (when (eq 0 (call-process "xwininfo" nil t nil "-id"
                                      (number-to-string quiver-test-x11-window-id)))
             (error "Destroyed child window still exists")))
         (quiver-test-x11-log "%s"
                              (quiver-test-x11-run "python3"
                               (if (eq quiver-test-x11-expect 'alpha)
                                   "tests/quiver-x11-alpha-pixels.py"
                                 "tests/quiver-x11-pixels.py")
                               quiver-test-x11-output))
         (quiver-test-x11-log "Native X11 %s GUI checks passed (Emacs %s)"
                              quiver-test-x11-expect emacs-version)
         (kill-emacs 0)))
    (error
     (quiver-test-x11-log "Native X11 smoke failed: %S" err)
     (when-let* ((stderr (get-buffer " *Quiver ARGB stderr*")))
       (quiver-test-x11-log "ARGB helper stderr: %s"
                           (with-current-buffer stderr (buffer-string))))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time 0.5 nil #'quiver-test-x11-step 'start)
