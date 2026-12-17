;;; quiver-pgtk-native-smoke.el --- Real native Wayland integration test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(require 'quiver-mode)
(require 'json)

(defvar quiver-pgtk-test-output
  (or (getenv "QUIVER_PROBE_OUTPUT") (make-temp-file "quiver-pgtk-" t)))
(defvar quiver-pgtk-test-frame nil)
(defvar quiver-pgtk-test-buffer nil)
(defvar quiver-pgtk-test-source nil)
(defvar quiver-pgtk-test-target nil)
(defvar quiver-pgtk-test-click nil)
(defvar quiver-pgtk-test-paints 0)
(defvar quiver-pgtk-test-left nil)
(defvar quiver-pgtk-test-right nil)
(defvar quiver-pgtk-test-scroll-start nil)
(defvar quiver-pgtk-test-scale
  (string-to-number (or (getenv "QUIVER_WAYLAND_SCALE") "1")))
(defvar quiver-pgtk-test-compositor
  (or (getenv "QUIVER_WAYLAND_COMPOSITOR") "weston"))
(defvar quiver-pgtk-test-second-frame nil)
(defvar quiver-pgtk-test-second-window nil)
(defvar quiver-pgtk-test-native-frame nil)
(defvar quiver-pgtk-test-frame-geometry nil)
(defvar quiver-pgtk-test-semantic-requests 0)
(defvar quiver-pgtk-test-recovery-state nil)
(defvar quiver-pgtk-test-recovery-session nil)
(defvar quiver-pgtk-test-recovery-result nil)
(defvar quiver-pgtk-test-recovery-deadline nil)
(defvar quiver-pgtk-test-instance nil)
(defvar quiver-pgtk-test-direct nil)
(defvar quiver-pgtk-test-splits nil)
(defvar quiver-pgtk-test-split-session-a nil)
(defvar quiver-pgtk-test-split-session-b nil)
(defvar quiver-pgtk-test-split-buffer-b nil)
(defvar quiver-pgtk-test-split-source-b nil)
(defvar quiver-pgtk-test-split-target-b nil)
(defvar quiver-pgtk-test-split-scroll-b nil)
(defvar quiver-pgtk-test-split-info nil)
(defvar quiver-pgtk-test-split-deadline nil)
(defvar quiver-pgtk-test-split-recovery-controller nil)
(defvar quiver-pgtk-test-split-recovery-result nil)

(defun quiver-pgtk-test-inspect ()
  "Inspect the current instance or the last retired test binding."
  (let* ((session (quiver--current-session))
         (instance (if session (quiver--session-renderer session)
                     (or quiver-pgtk-test-direct quiver-pgtk-test-instance))))
    (when session (setq quiver-pgtk-test-instance instance))
    (when instance (funcall (quiver--renderer-inspect instance)))))

(defun quiver-pgtk-test-detach ()
  "Deliberately detach the active test instance, retaining its Lisp session."
  (let ((instance (or (and (quiver--current-session)
                           (quiver--session-renderer (quiver--current-session)))
                      quiver-pgtk-test-direct)))
    (when instance (funcall (quiver--renderer-clear instance)))))

(defun quiver-pgtk-test-log (fmt &rest args)
  (princ (concat (apply #'format fmt args) "\n") #'external-debugging-output))

(defun quiver-pgtk-test-run (program &rest args)
  ;; ONLY the external capture/input tools connect to the outer X server.
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "DISPLAY" (getenv "QUIVER_CAPTURE_DISPLAY"))
    (with-temp-buffer
      (unless (eq 0 (apply #'call-process program nil t nil args))
        (error "%s failed: %s" program (buffer-string)))
      (string-trim (buffer-string)))))

(defun quiver-pgtk-test-shot (name)
  (quiver-pgtk-test-run "scrot" "-o"
                        (expand-file-name (concat name ".png") quiver-pgtk-test-output)))

(defun quiver-pgtk-test-geometry ()
  ;; In the nested single-output lab the fullscreen toplevel is at output
  ;; origin (0,0). Assert that geometry instead of assuming screen-global
  ;; Wayland coordinates exist in the production module.
  (quiver--pgtk-load quiver-pgtk-test-frame quiver--directory)
  (setq quiver-pgtk-test-direct (quiver--pgtk-instantiate quiver-pgtk-test-frame))
  (funcall (quiver--renderer-bind quiver-pgtk-test-direct) quiver-pgtk-test-frame)
  (unwind-protect
      (let* ((info (quiver-pgtk-test-inspect))
             (window (selected-window))
             (edges (window-inside-pixel-edges window))
             (range (quiver--make-range quiver-pgtk-test-target quiver-pgtk-test-buffer)))
        (unwind-protect
            (let ((rect (quiver--range-rect range window
                         (- (nth 2 edges) (nth 0 edges))
                         (- (nth 3 edges) (nth 1 edges)))))
              (quiver-pgtk-test-log "Wayland GTK geometry: %S" info)
              (unless (and (plist-get info :wayland)
                           (plist-get info :translated)
                           (= (plist-get info :scale) (ceiling quiver-pgtk-test-scale))
                           (= (plist-get info :top-width) 1440)
                           (= (plist-get info :top-height) 1000)
                           rect)
                (error "Expected fullscreen frame at requested scale: %S" info))
              (setq quiver-pgtk-test-click
                    (mapcar (lambda (p) (round (* p quiver-pgtk-test-scale)))
                            (list (+ (plist-get info :origin-x) (car edges) (floor (+ (car rect) 2)))
                                  (+ (plist-get info :origin-y) (cadr edges)
                                     (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2)))))))
          (quiver--free-range range)))
    (funcall (quiver--renderer-clear quiver-pgtk-test-direct))
    (setq quiver-pgtk-test-direct nil)))

(defun quiver-pgtk-test-move-pointer (x y)
  ;; xdotool mousemove uses XWarpPointer, which the nested Mutter backend
  ;; did not forward as Wayland motion. Use XTEST, like the button events.
  (quiver-pgtk-test-run "python3" "tests/quiver-pgtk-pointer.py"
                         (number-to-string x) (number-to-string y)))

(defun quiver-pgtk-test-click-target (next-stage)
  ;; Moving and pressing in one X request burst can race a nested
  ;; compositor's Wayland pointer focus update. Give the compositor and
  ;; Emacs separate event-loop turns before sending the physical button.
  (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
  (when-let* ((capture (getenv "QUIVER_CAPTURE_WINDOW")))
    (quiver-pgtk-test-run "xdotool" "windowfocus" "--sync" capture))
  (apply #'quiver-pgtk-test-move-pointer quiver-pgtk-test-click)
  (run-at-time 0.35 nil #'quiver-pgtk-test-step
               (list 'pointer-click next-stage)))

(defun quiver-pgtk-test-input-diagnostics (stage)
  (quiver-pgtk-test-log
   "%s: expected target=%S physical=%S point=%S focus=%S pointer=%S last-input=%S"
   stage quiver-pgtk-test-target quiver-pgtk-test-click
   (with-current-buffer quiver-pgtk-test-buffer (point))
   (frame-focus-state quiver-pgtk-test-frame) (mouse-pixel-position)
   last-input-event)
  (quiver-pgtk-test-log "Outer pointer: %s"
                        (quiver-pgtk-test-run "xdotool" "getmouselocation"))
  (quiver-pgtk-test-shot (format "%s" stage)))

(defun quiver-pgtk-test-park-pointer ()
  ;; The outer X capture can include the compositor's software cursor. Keep it at
  ;; the same position, away from the fixture and arrow, in all three
  ;; screenshots so mouse movement cannot masquerade as paint damage.
  (quiver-pgtk-test-move-pointer (round (* 1300 quiver-pgtk-test-scale))
                                 (round (* 900 quiver-pgtk-test-scale))))

(defun quiver-pgtk-test-hit-p ()
  (and (eq (selected-frame) quiver-pgtk-test-frame)
       (with-current-buffer quiver-pgtk-test-buffer
         (<= (car quiver-pgtk-test-target) (point) (cdr quiver-pgtk-test-target)))))

(defun quiver-pgtk-test-refresh ()
  (when-let* ((session (quiver--current-session)))
            (quiver--cancel-redraw session))
  (quiver--refresh)
  (unless (and (quiver--current-session) (not (quiver--session-last-error (quiver--current-session))))
    (error "Native PGTK draw failed: %S"
           (and (quiver--current-session) (quiver--session-last-error (quiver--current-session))))))

(defun quiver-pgtk-test-next (stage)
  ;; Redisplay delivers real window lifecycle hooks. Do not invoke the
  ;; Quiver refresh directly: its coalescing timer must do the work.
  (redisplay t)
  (run-at-time 0.75 nil #'quiver-pgtk-test-step stage))

(defun quiver-pgtk-test-assert-drawn (window)
  (let* ((info (quiver-pgtk-test-inspect))
         (geometry (and (quiver--current-session)
                        (quiver--session-last-geometry (quiver--current-session))))
         (edges (window-inside-pixel-edges window))
         (expected (quiver--float-vector
                    (nth 0 edges) (nth 1 edges)
                    (- (nth 2 edges) (nth 0 edges))
                    (- (nth 3 edges) (nth 1 edges)))))
    (unless (and (quiver--current-session)
                 (eq (quiver--session-window (quiver--current-session)) window)
                 (eq (quiver--renderer-name
                      (quiver--session-renderer (quiver--current-session))) 'pgtk)
                 (not (quiver--session-last-error (quiver--current-session)))
                 (plist-get info :bound)
                 (plist-get info :active)
                 (> (plist-get info :paints) 0)
                 (equal (plist-get geometry :clip) expected)
                 (= (length (plist-get geometry :curves)) 1))
      (error "Expected live drawing for %S: %S / %S" window info geometry))
    geometry))

(defun quiver-pgtk-test-assert-cleared ()
  (let ((info (quiver-pgtk-test-inspect)))
    (when (or (quiver--current-session) (plist-get info :bound) (plist-get info :active))
      (error "Retired window left native state: %S" info))))

(defun quiver-pgtk-test-session-info (session)
  "Read one SESSION's native state without selecting its window."
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-pgtk-test-split-drawn (session)
  "Require an independent SESSION to have painted its actual window clip."
  (let* ((info (quiver-pgtk-test-session-info session))
         (geometry (quiver--session-last-geometry session))
         (window (quiver--session-window session))
         (edges (window-inside-pixel-edges window))
         (expected (quiver--float-vector
                    (nth 0 edges) (nth 1 edges)
                    (- (nth 2 edges) (nth 0 edges))
                    (- (nth 3 edges) (nth 1 edges)))))
    (unless (and (quiver--session-owned-p session)
                 (not (quiver--session-last-error session))
                 (plist-get info :bound)
                 (plist-get info :active)
                 (> (plist-get info :paints) 0)
                 (equal (plist-get geometry :clip) expected)
                 (= 1 (length (plist-get geometry :curves))))
      (error "Split did not paint independently: %S %S" info geometry))
    (quiver-visible-test-assert session)
    info))

(defun quiver-pgtk-test-split-record (session)
  "Serialize the shared route and GTK geometry for a pixel comparison."
  (let* ((info (quiver-pgtk-test-split-drawn session))
         (geometry (quiver--session-last-geometry session)))
    (list :root_x (plist-get info :origin-x)
          :root_y (plist-get info :origin-y)
          :scale (plist-get info :scale)
          :output_scale quiver-pgtk-test-scale
          :clip (plist-get geometry :clip)
          :curve (car (plist-get geometry :curves))
          :style (with-current-buffer (quiver--session-buffer session)
                   (quiver--style quiver-pgtk-test-frame)))))

(defun quiver-pgtk-test-split-click (session range next-stage)
  "Click RANGE in SESSION's split without using its selection."
  (let* ((window (quiver--session-window session))
         (info (quiver-pgtk-test-session-info session))
         (edges (window-inside-pixel-edges window))
         (marker-range (quiver--make-range range (window-buffer window))))
    (unwind-protect
        (let ((rect (quiver--range-rect marker-range window
                                        (- (nth 2 edges) (nth 0 edges))
                                        (- (nth 3 edges) (nth 1 edges)))))
          (unless rect (error "Split endpoint not visible"))
          (setq quiver-pgtk-test-click
                (mapcar (lambda (p) (round (* p quiver-pgtk-test-scale)))
                        (list (+ (plist-get info :origin-x)
                                 (car edges) (floor (+ (car rect) 2)))
                              (+ (plist-get info :origin-y) (cadr edges)
                                 (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2)))))))
      (quiver--free-range marker-range)))
  (when-let* ((capture (getenv "QUIVER_CAPTURE_WINDOW")))
    (quiver-pgtk-test-run "xdotool" "windowfocus" "--sync" capture))
  (apply #'quiver-pgtk-test-move-pointer quiver-pgtk-test-click)
  (run-at-time .35 nil #'quiver-pgtk-test-step (list 'pointer-click next-stage)))

(defun quiver-pgtk-test-split-hit (session range)
  (let ((window (quiver--session-window session)))
    (unless (and (eq window (selected-window))
                 (<= (car range) (window-point window))
                 (< (window-point window) (cdr range)))
      (error "Physical split click missed: window=%S point=%S range=%S"
             (selected-window) (window-point window) range))))

(defun quiver-pgtk-test-prepare-splits ()
  "Prepare two compact, separately styled visible bindings."
  (select-frame-set-input-focus quiver-pgtk-test-frame)
  (select-window quiver-pgtk-test-left)
  (delete-other-windows)
  (let* ((a (selected-window))
         (b (split-window-right)))
    (setq quiver-pgtk-test-splits (list a b)
          quiver-pgtk-test-split-buffer-b (get-buffer-create "*Quiver PGTK second split*"))
    (set-window-buffer a quiver-pgtk-test-buffer)
    (set-window-start a 1)
    (set-window-point a (car quiver-pgtk-test-source))
    (with-current-buffer quiver-pgtk-test-split-buffer-b
      (erase-buffer)
      (setq-local mode-line-format nil cursor-type nil
                  quiver-line-width 2.5 quiver-opacity .65)
      (insert "Independent Wayland split\n\n                   ")
      (let ((start (point)))
        (insert "gamma")
        (setq quiver-pgtk-test-split-source-b (cons start (point))))
      (insert "   definition\n\n        text beneath the path\n\n    ")
      (let ((start (point)))
        (insert "delta")
        (setq quiver-pgtk-test-split-target-b (cons start (point))))
      (insert "   reference\n\n")
      (dotimes (i 160)
        (when (= i 80) (setq quiver-pgtk-test-split-scroll-b (point)))
        (insert (format "Scroll fixture %03d\n" i)))
      (goto-char (car quiver-pgtk-test-split-source-b))
      (set-buffer-modified-p nil))
    (set-window-buffer b quiver-pgtk-test-split-buffer-b)
    (set-window-start b 1)
    (set-window-point b (car quiver-pgtk-test-split-source-b)))
  (quiver-pgtk-test-park-pointer)
  (quiver-pgtk-test-next 'multi-baseline))

(defun quiver-pgtk-test-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (eq window-system 'pgtk) (display-graphic-p)
                      (not (getenv "DISPLAY"))
                      (getenv "WAYLAND_DISPLAY"))
           (error "Not a native Wayland PGTK process"))
         (quiver-pgtk-test-log "Testing native Wayland on %s, Emacs %s, scale %s"
                               quiver-pgtk-test-compositor emacs-version
                               quiver-pgtk-test-scale)
         (unless (and (eq (quiver--renderer-for-system 'pgtk) quiver--pgtk-renderer)
                      (not (featurep 'quiver-pgtk-native)))
           (error "Expected installed PGTK registry and lazy module loading"))
         (let ((directory (make-temp-file "quiver-pgtk-missing-" t)))
           (unwind-protect
               (unless (condition-case nil
                           (progn (quiver--pgtk-load (selected-frame) directory) nil)
                         (user-error t))
                 (error "Missing native PGTK module was not rejected"))
             (delete-directory directory t)))
         (make-directory quiver-pgtk-test-output t)
         (setq quiver-pgtk-test-frame (selected-frame)
               quiver-pgtk-test-buffer (get-buffer-create "*Quiver Wayland probe*")
               quiver-line-width 3.0 quiver-opacity 0.65)
         (modify-frame-parameters quiver-pgtk-test-frame
                                  '((name . "Quiver Wayland probe")
                                    (undecorated . t) (fullscreen . fullboth)
                                    (menu-bar-lines . 0) (tool-bar-lines . 0)
                                    (tab-bar-lines . 0) (cursor-type . nil)
                                    (background-color . "#20242c")
                                    (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-pgtk-test-frame)
         (switch-to-buffer quiver-pgtk-test-buffer)
         (delete-other-windows)
         (erase-buffer)
         (setq-local mode-line-format nil)
         (setq-local cursor-type nil)
         (insert "Native Wayland: PGTK draw-after probe\n\n    ")
         (let ((start (point)))
           (insert "alpha")
           (setq quiver-pgtk-test-source (cons start (point))))
         (insert "     [parent text must remain visible]\n\n"
                 "       this text sits underneath the arrow\n\n                   ")
         (let ((start (point)))
           (insert "beta")
           (setq quiver-pgtk-test-target (cons start (point))))
         (insert "     <-- physical click target\n\n"
                 "Cairo draws into GTK's final paint, not the backing store.")
         (goto-char (point-min))
         (set-buffer-modified-p nil)
         (redisplay t)
         (run-at-time 1 nil #'quiver-pgtk-test-step 'baseline))
        ('baseline
         (unless (eq (window-buffer (selected-window)) quiver-pgtk-test-buffer)
           (error "Fixture window is not displaying the test buffer"))
         (quiver-pgtk-test-geometry)
         (quiver-pgtk-test-click-target 'draw))
        (`(pointer-click ,next-stage)
         (quiver-pgtk-test-log "Pointer before click: %S focus=%S expected=%S"
                               (mouse-pixel-position)
                               (frame-focus-state quiver-pgtk-test-frame)
                               quiver-pgtk-test-click)
         (quiver-pgtk-test-run "xdotool" "mousedown" "1")
         (run-at-time 0.12 nil #'quiver-pgtk-test-step
                      (list 'pointer-release next-stage)))
        (`(pointer-release ,next-stage)
         (quiver-pgtk-test-run "xdotool" "mouseup" "1")
         (run-at-time 0.5 nil #'quiver-pgtk-test-step next-stage))
        ('draw
         (unless (quiver-pgtk-test-hit-p)
           (quiver-pgtk-test-input-diagnostics 'baseline-miss)
           (error "Baseline physical click missed; cannot validate passthrough"))
         (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
         (quiver-pgtk-test-park-pointer)
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'capture-baseline))
        ('capture-baseline
         (quiver-pgtk-test-shot "before")
         (quiver-draw (selected-window) quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-refresh)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'inspect))
        ('inspect
         (let* ((info (quiver-pgtk-test-inspect))
                (geometry (quiver--session-last-geometry (quiver--current-session)))
                (clip (plist-get geometry :clip))
                (curves (plist-get geometry :curves)))
           (unless (and (plist-get info :active) (> (plist-get info :paints) 0)
                        (= (length curves) 1))
             (error "GTK draw-after did not paint: %S / %S" info geometry))
           (setq quiver-pgtk-test-paints (plist-get info :paints))
           (unless (eq :unchanged
                       (quiver--paint clip curves (quiver--style quiver-pgtk-test-frame)
                                      quiver-flip-y))
             (error "Identical geometry was not deduplicated"))
           (quiver-pgtk-test-log "GTK surface %S" info)
           (with-temp-file (expand-file-name "geometry.json" quiver-pgtk-test-output)
             (insert (json-serialize
                      (list :root_x (plist-get info :origin-x)
                            :root_y (plist-get info :origin-y)
                            :scale (plist-get info :scale)
                            :output_scale quiver-pgtk-test-scale
                            :clip clip :curve (car curves)
                            :style (quiver--style quiver-pgtk-test-frame))))))
         (redraw-frame quiver-pgtk-test-frame)
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'repaint))
        ('repaint
         (unless (> (plist-get (quiver-pgtk-test-inspect) :paints)
                    quiver-pgtk-test-paints)
           (error "Overlay not reapplied on GTK redraw"))
         (quiver-pgtk-test-shot "overlay")
         (quiver-pgtk-test-click-target 'hide))
        ('hide
         (unless (quiver-pgtk-test-hit-p)
           (quiver-pgtk-test-input-diagnostics 'overlay-miss)
           (error "Overlay interfered with physical pointer input"))
         (quiver-pgtk-test-log "Physical click passed through native Wayland arrow")
         (quiver-pgtk-test-park-pointer)
         (quiver--hide-surface)
         (unless (not (plist-get (quiver-pgtk-test-inspect) :active))
           (error "Overlay did not hide"))
         (quiver-clear)
         (with-current-buffer quiver-pgtk-test-buffer (goto-char (point-min)))
         (redisplay t)
         (run-at-time 0.5 nil #'quiver-pgtk-test-step 'finish))
        ('finish
         (quiver-pgtk-test-shot "after")
         (when (plist-get (quiver-pgtk-test-inspect) :bound)
           (error "GTK widget not detached"))
         ;; Integer scales retain the exact existing Cairo comparison.
         ;; Fractional output resamples GTK's integer buffer, so use a
         ;; separately specified geometric/coverage and blend check.
         (quiver-pgtk-test-log "%s"
           (quiver-pgtk-test-run
            "python3"
            (if (= quiver-pgtk-test-scale (truncate quiver-pgtk-test-scale))
                "tests/quiver-x11-alpha-pixels.py"
              "tests/quiver-pgtk-fractional-pixels.py")
            quiver-pgtk-test-output))
         (quiver-pgtk-test-log "Native Wayland alpha and input checks passed")
         (setq quiver-pgtk-test-left (selected-window))
         (let ((child (make-frame `((parent-frame . ,quiver-pgtk-test-frame)
                                    (visibility . nil) (no-accept-focus . t)
                                    (minibuffer . nil) (width . 20) (height . 3)))))
           (quiver-pgtk-test-next (list 'bind-parent child nil))))
        (`(bind-parent ,child ,visible)
         (unless (and (eq (frame-parent child) quiver-pgtk-test-frame)
                      (eq (frame-visible-p child) visible))
           (error "Expected child frame visibility %S" visible))
         ;; Each draw must discover the parent widget from scratch.
         (quiver-draw quiver-pgtk-test-left quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next (list 'check-parent child visible)))
        (`(check-parent ,child ,visible)
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (quiver-clear)
         (if visible
             (progn
               (delete-frame child)
               (quiver-pgtk-test-log "Parent painted with hidden and visible child frames")
               (quiver-pgtk-test-next 'prepare-scroll))
           (make-frame-visible child)
           (quiver-pgtk-test-next (list 'bind-parent child t))))
        ('prepare-scroll
         ;; Keep the pixel fixture unchanged until after the comparison.
         ;; Add enough text to scroll both endpoints completely offscreen.
         (with-current-buffer quiver-pgtk-test-buffer
           (save-excursion
             (goto-char (point-max))
             (insert "\n\n")
             (dotimes (i 160)
               (when (= i 80)
                 (setq quiver-pgtk-test-scroll-start (point)))
               (insert (format "Scroll fixture line %03d\n" i))))
           (goto-char (point-min)))
         (set-window-start quiver-pgtk-test-left (point-min))
         (quiver-draw quiver-pgtk-test-left quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next 'scroll-away))
        ('scroll-away
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (set-window-point quiver-pgtk-test-left quiver-pgtk-test-scroll-start)
         (set-window-start quiver-pgtk-test-left quiver-pgtk-test-scroll-start)
         (quiver-pgtk-test-next 'scroll-hidden))
        ('scroll-hidden
         (let ((info (quiver-pgtk-test-inspect)))
           (unless (and (not (pos-visible-in-window-p
                              (car quiver-pgtk-test-source) quiver-pgtk-test-left))
                        (quiver--current-session)
                        (not (quiver--session-last-error (quiver--current-session)))
                        (plist-get info :bound)
                        (not (plist-get info :active)))
             (error "Scroll left stale arrows or lost binding: %S" info)))
         (set-window-point quiver-pgtk-test-left (point-min))
         (set-window-start quiver-pgtk-test-left (point-min))
         (quiver-pgtk-test-next 'scroll-restored))
        ('scroll-restored
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (quiver-pgtk-test-log "Scrolling hides and restores native arrows")
         (setq quiver-pgtk-test-right (split-window-right))
         (set-window-buffer quiver-pgtk-test-right quiver-pgtk-test-buffer)
         (set-window-point quiver-pgtk-test-right (point-min))
         (set-window-start quiver-pgtk-test-right (point-min))
         (quiver-pgtk-test-next 'split))
        ('split
         (let ((geometry (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)))
           (unless (< (aref (plist-get geometry :clip) 2) 1440)
             (error "Split did not narrow the drawing clip")))
         (select-window quiver-pgtk-test-right)
         (quiver-pgtk-test-next 'pinned))
        ('pinned
         ;; Manual sessions deliberately stay in their original window.
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (quiver-draw quiver-pgtk-test-right quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next 'right))
        ('right
         (let ((geometry (quiver-pgtk-test-assert-drawn quiver-pgtk-test-right)))
           (unless (> (aref (plist-get geometry :clip) 0) 0)
             (error "Right split did not have a nonzero clip origin")))
         (quiver-pgtk-test-shot "right-split")
         (quiver-pgtk-test-log "Split resizing, pinned ownership and rebinding passed")
         (delete-window quiver-pgtk-test-right)
         (quiver-pgtk-test-next 'deleted))
        ('deleted
         (quiver-pgtk-test-assert-cleared)
         (quiver-draw quiver-pgtk-test-left quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next 'replace-buffer))
        ('replace-buffer
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (set-window-buffer quiver-pgtk-test-left
                            (get-buffer-create "*Quiver replacement*"))
         (quiver-pgtk-test-next 'replaced))
        ('replaced
         (quiver-pgtk-test-assert-cleared)
         (quiver-pgtk-test-log "Window deletion and buffer replacement release native state")
         (set-window-buffer quiver-pgtk-test-left quiver-pgtk-test-buffer)
         (set-window-point quiver-pgtk-test-left (point-min))
         (set-window-start quiver-pgtk-test-left (point-min))
         (quiver-draw quiver-pgtk-test-left quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next 'frame-create))
        ('frame-create
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (setq quiver-pgtk-test-second-frame
               (make-frame '((name . "Quiver second frame")
                             (title . "Quiver second frame")
                             (undecorated . t) (fullscreen . fullboth)
                             (menu-bar-lines . 0) (tool-bar-lines . 0)
                             (tab-bar-lines . 0) (cursor-type . nil))))
         (quiver-pgtk-test-next 'frame-bind))
        ('frame-bind
         (unless (eq t (frame-visible-p quiver-pgtk-test-second-frame))
           (error "Second PGTK frame did not map"))
         (select-frame-set-input-focus quiver-pgtk-test-second-frame)
         (setq quiver-pgtk-test-second-window
               (frame-selected-window quiver-pgtk-test-second-frame))
         (set-window-buffer quiver-pgtk-test-second-window quiver-pgtk-test-buffer)
         (set-window-point quiver-pgtk-test-second-window (point-min))
         (set-window-start quiver-pgtk-test-second-window (point-min))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-pgtk-test-second-frame)
         (quiver-draw quiver-pgtk-test-second-window quiver-pgtk-test-source
                      (list quiver-pgtk-test-target))
         (quiver-pgtk-test-next 'frame-drawn))
        ('frame-drawn
         (setq quiver-pgtk-test-frame-geometry
               (quiver-pgtk-test-assert-drawn quiver-pgtk-test-second-window))
         (unless (equal (frame-parameter quiver-pgtk-test-second-frame 'title)
                        "Quiver second frame")
           (error "Temporary renderer title was not restored"))
         (make-frame-invisible quiver-pgtk-test-second-frame)
         (quiver-pgtk-test-next 'frame-hidden))
        ('frame-hidden
         (let ((info (quiver-pgtk-test-inspect)))
           (unless (and (quiver--current-session)
                        (not (frame-visible-p quiver-pgtk-test-second-frame))
                        (plist-get info :bound)
                        (not (plist-get info :active)))
             (error "Hidden frame left active geometry: %S" info)))
         (make-frame-visible quiver-pgtk-test-second-frame)
         (select-frame-set-input-focus quiver-pgtk-test-second-frame)
         (quiver-pgtk-test-next 'frame-shown))
        ('frame-shown
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-second-window)
         (quiver-pgtk-test-log "Frame rebinding, title restoration and hide/show passed")
         (delete-frame quiver-pgtk-test-second-frame)
         (quiver-pgtk-test-next 'frame-deleted))
        ('frame-deleted
         (quiver-pgtk-test-assert-cleared)
         ;; Deliberately bypass the Lisp session and its deletion hook:
         ;; verify that native GtkWidget destruction detaches independently.
         (setq quiver-pgtk-test-native-frame
               (make-frame '((name . "Quiver native lifetime")
                             (undecorated . t) (fullscreen . fullboth)
                             (menu-bar-lines . 0) (tool-bar-lines . 0)
                             (tab-bar-lines . 0))))
         (quiver-pgtk-test-next 'native-bind))
        ('native-bind
         (setq quiver-pgtk-test-direct
               (quiver--pgtk-instantiate quiver-pgtk-test-native-frame))
         (funcall (quiver--renderer-bind quiver-pgtk-test-direct)
                  quiver-pgtk-test-native-frame)
         (let ((g quiver-pgtk-test-frame-geometry))
           (funcall (quiver--renderer-update quiver-pgtk-test-direct)
                    (plist-get g :clip)
                    (vconcat (plist-get g :curves))
                    (quiver--style quiver-pgtk-test-native-frame)
                    quiver-flip-y))
         (quiver-pgtk-test-next 'native-bound))
        ('native-bound
         (let ((info (quiver-pgtk-test-inspect)))
           (unless (and (not (quiver--current-session))
                        (plist-get info :bound) (plist-get info :active)
                        (> (plist-get info :paints) 0))
             (error "Expected independent native binding: %S" info)))
         (delete-frame quiver-pgtk-test-native-frame)
         (quiver-pgtk-test-next 'native-destroyed))
        ('native-destroyed
         (quiver-pgtk-test-assert-cleared)
         (quiver-pgtk-test-log "Frame deletion and independent native widget destruction passed")
         (funcall (quiver--renderer-clear quiver-pgtk-test-direct))
         (setq quiver-pgtk-test-direct nil)
         (select-frame-set-input-focus quiver-pgtk-test-frame)
         (select-window quiver-pgtk-test-left)
         (set-window-buffer quiver-pgtk-test-left quiver-pgtk-test-buffer)
         (set-window-start quiver-pgtk-test-left (point-min))
         (goto-char (car quiver-pgtk-test-source))
         (setq-local quiver-provider-function
                     (lambda (_query deliver)
                       (cl-incf quiver-pgtk-test-semantic-requests)
                       (funcall deliver
                                (make-quiver-result
                                 :definition quiver-pgtk-test-source
                                 :references (list quiver-pgtk-test-target)))
                       nil))
         (setq quiver-backend 'auto quiver-highlight-references nil)
         (quiver-mode 1)
         (quiver-pgtk-test-next 'semantic-request))
        ('semantic-request
         (quiver--observe)
         (when (and (quiver--controller-for-window) (not (quiver--controller-result (quiver--controller-for-window))))
           (when (timerp (quiver--controller-timer (quiver--controller-for-window)))
             (cancel-timer (quiver--controller-timer (quiver--controller-for-window))))
           (quiver--request (quiver--controller-for-window)))
         (quiver-pgtk-test-next 'semantic-drawn))
        ('semantic-drawn
         (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
         (unless (and (quiver--session-automatic (quiver--current-session))
                      (quiver--controller-for-window)
                      (eq (quiver--controller-renderer (quiver--controller-for-window)) (quiver--current-session)))
           (error "Semantic auto backend did not own the native drawing"))
         (unless (and (quiver--controller-native-ready (quiver--controller-for-window))
                      (not (quiver--controller-overlays (quiver--controller-for-window))))
           (error "Native rendering did not retire the temporary highlights"))
         (setq quiver-pgtk-test-recovery-state (quiver--controller-for-window)
               quiver-pgtk-test-recovery-session (quiver--current-session)
               quiver-pgtk-test-recovery-result (quiver--controller-result (quiver--controller-for-window))
               quiver-pgtk-test-recovery-deadline (+ (float-time) 10))
         ;; Remove the real native binding underneath the live Lisp session.
         ;; The geometry watcher must detect this without a new provider query
         ;; or a manually invoked refresh.
         (quiver-pgtk-test-detach)
         (run-at-time .05 nil #'quiver-pgtk-test-step 'semantic-fallback))
        ('semantic-fallback
         (unless (eq (quiver--controller-for-window) quiver-pgtk-test-recovery-state)
           (error "Native loss retired the semantic result"))
         (if (and (not (quiver--current-session))
                  (quiver--controller-render-error (quiver--controller-for-window))
                  (= 2 (length (quiver--controller-overlays (quiver--controller-for-window))))
                  (timerp (quiver--controller-retry-timer (quiver--controller-for-window))))
             (progn
               (quiver-pgtk-test-log "Real native binding loss fell back to highlights")
               (run-at-time .1 nil #'quiver-pgtk-test-step 'semantic-recovered))
           (if (< (float-time) quiver-pgtk-test-recovery-deadline)
               (run-at-time .05 nil #'quiver-pgtk-test-step 'semantic-fallback)
             (error "Native failure did not activate highlights: %S"
                    (quiver-pgtk-test-inspect)))))
        ('semantic-recovered
         (unless (eq (quiver--controller-for-window) quiver-pgtk-test-recovery-state)
           (error "Recovery replaced the semantic controller"))
         (if (and (quiver--current-session)
                  (not (eq (quiver--current-session) quiver-pgtk-test-recovery-session))
                  (quiver--controller-native-ready (quiver--controller-for-window))
                  (plist-get (quiver-pgtk-test-inspect) :active)
                  (> (plist-get (quiver-pgtk-test-inspect) :paints) 0))
             (progn
               (quiver-pgtk-test-assert-drawn quiver-pgtk-test-left)
               (unless (and (eq quiver-pgtk-test-recovery-result
                                (quiver--controller-result (quiver--controller-for-window)))
                            (= 1 quiver-pgtk-test-semantic-requests)
                            (not (quiver--controller-overlays (quiver--controller-for-window)))
                            (not (quiver--controller-render-error (quiver--controller-for-window)))
                            (not (quiver--controller-retry-timer (quiver--controller-for-window))))
                 (error "Recovery did not preserve the accepted result or cleanup"))
               (quiver-pgtk-test-log "Native renderer recovered without a provider request")
               (quiver-mode -1)
               (quiver-pgtk-test-next 'semantic-cleared))
           (if (< (float-time) quiver-pgtk-test-recovery-deadline)
               (run-at-time .1 nil #'quiver-pgtk-test-step 'semantic-recovered)
             (error "Native retry did not restore rendering: %S"
                    (quiver-pgtk-test-inspect)))))
        ('semantic-cleared
         (quiver-pgtk-test-assert-cleared)
         (quiver-pgtk-test-log "Installed auto semantic renderer and mode cleanup passed")
         (quiver-pgtk-test-prepare-splits))
        ('multi-baseline
         (quiver-pgtk-test-shot "multi-before")
         (quiver-visible-test-enable
          (list (list (car quiver-pgtk-test-splits)
                      quiver-pgtk-test-source quiver-pgtk-test-target)
                (list (cadr quiver-pgtk-test-splits)
                      quiver-pgtk-test-split-source-b quiver-pgtk-test-split-target-b)))
         (setq quiver-pgtk-test-split-deadline (+ (float-time) 10))
         (quiver-pgtk-test-next 'multi-await))
        ('multi-await
         (let ((a (quiver-visible-test-ready (car quiver-pgtk-test-splits)))
               (b (quiver-visible-test-ready (cadr quiver-pgtk-test-splits))))
           (cond
            ((and a b)
             (setq quiver-pgtk-test-split-session-a a
                   quiver-pgtk-test-split-session-b b)
             (quiver-visible-test-assert a 1)
             (quiver-visible-test-assert b 1)
             (quiver-pgtk-test-log "Public visible scope acquired two semantic PGTK drawings")
             (quiver-pgtk-test-next 'multi-drawn))
            ((< (float-time) quiver-pgtk-test-split-deadline)
             (quiver-pgtk-test-next 'multi-await))
            (t (error "Public semantic activation timed out: %S" quiver--controllers)))))
        ('multi-drawn
         (let* ((a quiver-pgtk-test-split-session-a)
                (b quiver-pgtk-test-split-session-b))
           (when (eq (quiver--session-renderer a) (quiver--session-renderer b))
             (error "Splits shared renderer instance"))
           (setq quiver-pgtk-test-split-info
                 (list (quiver-pgtk-test-split-record a)
                       (quiver-pgtk-test-split-record b)))
           (with-temp-file (expand-file-name "multi-geometry.json"
                                             quiver-pgtk-test-output)
             (insert (json-serialize (vconcat quiver-pgtk-test-split-info))))
           (quiver-pgtk-test-shot "multi-overlay")
           (quiver-pgtk-test-split-click a quiver-pgtk-test-target 'multi-click-a)))
        ('multi-click-a
         (quiver-pgtk-test-split-hit quiver-pgtk-test-split-session-a
                                     quiver-pgtk-test-target)
         (quiver-pgtk-test-split-click quiver-pgtk-test-split-session-b
                                     quiver-pgtk-test-split-target-b 'multi-click-b))
        ('multi-click-b
         (quiver-pgtk-test-split-hit quiver-pgtk-test-split-session-b
                                     quiver-pgtk-test-split-target-b)
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-a)
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-b)
         (quiver-visible-test-assert quiver-pgtk-test-split-session-a 1)
         (quiver-visible-test-assert quiver-pgtk-test-split-session-b 1)
         (quiver-pgtk-test-log "Two simultaneous PGTK physical clicks passed without requerying")
         (quiver-pgtk-test-park-pointer)
         (quiver-pgtk-test-next 'multi-selected))
        ('multi-selected
         (quiver-pgtk-test-shot "multi-selected")
         (with-current-buffer quiver-pgtk-test-buffer
           (setq-local quiver-line-width 1.5))
         (quiver--refresh quiver-pgtk-test-split-session-a)
         (quiver-pgtk-test-next 'multi-narrow))
        ('multi-narrow
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-a)
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-b)
         (quiver-pgtk-test-shot "multi-narrow")
         (with-current-buffer quiver-pgtk-test-buffer
           (setq-local quiver-line-width 3.0))
         (quiver--refresh quiver-pgtk-test-split-session-a)
         (quiver-pgtk-test-next 'multi-restored))
        ('multi-restored
         (quiver-pgtk-test-shot "multi-restored")
         (let ((window (cadr quiver-pgtk-test-splits)))
           (set-window-point window quiver-pgtk-test-split-scroll-b)
           (set-window-start window quiver-pgtk-test-split-scroll-b))
         (setq quiver-pgtk-test-split-deadline (+ (float-time) 10))
         (quiver-pgtk-test-next 'multi-scrolled))
        ('multi-scrolled
         ;; Moving point to unrelated text while scrolling retires that
         ;; binding, rather than just hiding a pinned manual drawing.
         (quiver-visible-test-assert quiver-pgtk-test-split-session-a 1)
         (let* ((window (cadr quiver-pgtk-test-splits))
                (state (quiver--controller-for-window window))
                (info (quiver-pgtk-test-session-info quiver-pgtk-test-split-session-b)))
           (cond
            ((and state (quiver--controller-completed state)
                  (not (quiver--controller-result state))
                  (not (quiver--session-for-window window))
                  (not (plist-get info :bound)))
             (quiver-pgtk-test-shot "multi-scrolled")
             (set-window-point window (car quiver-pgtk-test-split-source-b))
             (set-window-start window 1)
             (setq quiver-pgtk-test-split-deadline (+ (float-time) 10))
             (quiver-pgtk-test-next 'multi-scroll-restored))
            ((< (float-time) quiver-pgtk-test-split-deadline)
             (quiver-pgtk-test-next 'multi-scrolled))
            (t (error "Scrolling did not retire just one semantic binding: point=%S query=%S requests=%S observer=%S native=%S"
                      (window-point window)
                      (and state (quiver--controller-query state))
                      (with-current-buffer (window-buffer window) quiver--requests)
                      quiver--observe-timer info)))))
        ('multi-scroll-restored
         (quiver-visible-test-assert quiver-pgtk-test-split-session-a 1)
         (let ((new (quiver-visible-test-ready (cadr quiver-pgtk-test-splits))))
           (cond
            (new
             (when (eq new quiver-pgtk-test-split-session-b)
               (error "Restored split reused its retired session"))
             (setq quiver-pgtk-test-split-session-b new)
             (quiver-visible-test-assert new 2)
             (quiver-pgtk-test-split-drawn new)
             (quiver-pgtk-test-shot "multi-scroll-restored")
             ;; Detach A's real native widget binding while B is selected.
             ;; Its automatic retry must leave B and the accepted result intact.
             (unless (eq (selected-window) (cadr quiver-pgtk-test-splits))
               (error "Expected the other split to remain selected"))
             (setq quiver-pgtk-test-split-recovery-controller
                   (quiver--controller-for-window (car quiver-pgtk-test-splits))
                   quiver-pgtk-test-split-recovery-result
                   (quiver--controller-result quiver-pgtk-test-split-recovery-controller)
                   quiver-pgtk-test-split-deadline (+ (float-time) 10))
             (funcall (quiver--renderer-clear
                       (quiver--session-renderer quiver-pgtk-test-split-session-a)))
             (run-at-time .05 nil #'quiver-pgtk-test-step 'multi-fallback))
            ((< (float-time) quiver-pgtk-test-split-deadline)
             (quiver-pgtk-test-next 'multi-scroll-restored))
            (t (error "Cached binding did not restore after scroll")))))
        ('multi-fallback
         (quiver-visible-test-assert quiver-pgtk-test-split-session-b 2)
         (let ((state (quiver--controller-for-window (car quiver-pgtk-test-splits))))
           (unless (eq state quiver-pgtk-test-split-recovery-controller)
             (error "Native loss changed the accepted controller"))
           (cond
            ((and (not (quiver--controller-native-ready state))
                  (quiver--controller-render-error state)
                  (= 2 (length (quiver--controller-overlays state))))
             (with-current-buffer quiver-pgtk-test-buffer
               (unless (= quiver--requests 1) (error "Fallback requeried the provider")))
             (quiver-pgtk-test-log "Unselected PGTK split entered semantic highlight fallback")
             (run-at-time .1 nil #'quiver-pgtk-test-step 'multi-recovered))
            ((< (float-time) quiver-pgtk-test-split-deadline)
             (run-at-time .05 nil #'quiver-pgtk-test-step 'multi-fallback))
            (t (error "Unselected PGTK split did not enter fallback")))))
        ('multi-recovered
         (quiver-visible-test-assert quiver-pgtk-test-split-session-b 2)
         (let* ((window (car quiver-pgtk-test-splits))
                (state (quiver--controller-for-window window))
                (new (quiver-visible-test-ready window)))
           (unless (and (eq state quiver-pgtk-test-split-recovery-controller)
                        (eq (quiver--controller-result state)
                            quiver-pgtk-test-split-recovery-result))
             (error "Native retry replaced accepted semantic state"))
           (cond
            ((and new (not (eq new quiver-pgtk-test-split-session-a)))
             (setq quiver-pgtk-test-split-session-a new)
             (quiver-visible-test-assert new 1)
             (quiver-pgtk-test-next 'multi-recovery-capture))
            ((< (float-time) quiver-pgtk-test-split-deadline)
             (run-at-time .1 nil #'quiver-pgtk-test-step 'multi-recovered))
            (t (error "Unselected PGTK split did not recover")))))
        ('multi-recovery-capture
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-a)
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-b)
         (quiver-pgtk-test-shot "multi-recovered")
         (quiver-pgtk-test-log "Unselected PGTK split recovered without requerying")
         (quiver-visible-test-disable quiver-pgtk-test-buffer)
         (quiver-pgtk-test-next 'multi-first-cleared))
        ('multi-first-cleared
         (let ((info (quiver-pgtk-test-session-info quiver-pgtk-test-split-session-a)))
           (when (or (quiver--session-owned-p quiver-pgtk-test-split-session-a)
                     (plist-get info :bound) (plist-get info :active))
             (error "First split's native signals were not disconnected: %S" info)))
         (quiver-pgtk-test-split-drawn quiver-pgtk-test-split-session-b)
         (quiver-pgtk-test-shot "multi-after-first")
         (quiver-visible-test-disable quiver-pgtk-test-split-buffer-b)
         (quiver-pgtk-test-next 'multi-finished))
        ('multi-finished
         (let ((info (quiver-pgtk-test-session-info quiver-pgtk-test-split-session-b)))
           (when (or quiver--sessions quiver--controllers
                     (plist-get info :bound) (plist-get info :active))
             (error "Last split retained its semantic or native binding: %S" info)))
         (quiver-pgtk-test-shot "multi-after")
         (quiver-pgtk-test-log "%s"
           (quiver-pgtk-test-run "python3" "tests/quiver-pgtk-multi-pixels.py"
                                  quiver-pgtk-test-output))
         (quiver-pgtk-test-log "Native Wayland PGTK simultaneous split isolation passed")
         (quiver-pgtk-test-log "Native Wayland PGTK integration passed (%s, Emacs %s, scale %s)"
                               quiver-pgtk-test-compositor emacs-version quiver-pgtk-test-scale)
         (kill-emacs 0)))
    (error
     (quiver-pgtk-test-log "Wayland probe failed: %S" err)
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time 1 nil #'quiver-pgtk-test-step 'start)
