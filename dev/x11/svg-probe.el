;;; svg-probe.el --- Development-only SVG child-frame feasibility probe -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Assisted-by: ChatGPT:GPT-6.2
;;; Commentary:
;; This is deliberately not a registered or installed Quiver renderer.
;; Exercise the real shared routing against a transparent child frame,
;; then compare ordinary physical pointer events with and without it.
;;; Code:
(require 'quiver)
(require 'svg)
(require 'dom)
(require 'cl-lib)

(defvar quiver-probe-parent nil)
(defvar quiver-probe-child nil)
(defvar quiver-probe-buffer nil)
(defvar quiver-probe-surface nil)
(defvar quiver-probe-clip nil)
(defvar quiver-probe-curves nil)
(defvar quiver-probe-target nil)
(defvar quiver-probe-click nil)
(defvar quiver-probe-baseline nil)
(defvar quiver-probe-output (getenv "QUIVER_PROBE_OUTPUT"))

(defun quiver-probe-log (format-string &rest args)
  (let ((line (apply #'format format-string args)))
    (message "%s" line)
    (princ (concat line "\n") #'external-debugging-output)))

(defun quiver-probe-process (program &rest args)
  (with-temp-buffer
    (unless (eq 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-probe-capture (name)
  (when quiver-probe-output
    (make-directory quiver-probe-output t)
    (quiver-probe-process "scrot" "-o"
                          (expand-file-name (concat name ".png")
                                            quiver-probe-output))))

(defun quiver-probe-svg (width height curves)
  "Draw Quiver's existing cubic CURVES into a transparent SVG."
  (let ((svg (svg-create width height)))
    (dolist (curve curves)
      (cl-destructuring-bind (x0 y0 x1 y1 x2 y2 x3 y3) (append curve nil)
        (dom-append-child
         svg (dom-node 'path
                       (list (cons 'd (format "M %f %f C %f %f %f %f %f %f"
                                              x0 y0 x1 y1 x2 y2 x3 y3))
                             '(fill . "none") '(stroke . "#00ffff")
                             '(stroke-width . 3) '(stroke-linecap . "round"))))
        (let* ((dx (- x3 x2)) (dy (- y3 y2))
               (norm (sqrt (+ (* dx dx) (* dy dy)))))
          (when (> norm 0.001)
            (let* ((ux (/ dx norm)) (uy (/ dy norm))
                   (bx (- x3 (* 9 ux))) (by (- y3 (* 9 uy))))
              (svg-polygon svg
                           (list (list x3 y3)
                                 (list (- bx (* 4 uy)) (+ by (* 4 ux)))
                                 (list (+ bx (* 4 uy)) (- by (* 4 ux))))
                           :fill "#00ffff"))))))
    svg))

(defun quiver-probe-prepare ()
  (unless (and (eq window-system 'x) (image-type-available-p 'svg))
    (error "Need graphical X11 Emacs with SVG support"))
  (setq quiver-probe-parent (selected-frame)
        quiver-probe-buffer (get-buffer-create "*Quiver SVG feasibility*"))
  (modify-frame-parameters quiver-probe-parent
                           '((name . "Quiver SVG parent")
                             (menu-bar-lines . 0) (tool-bar-lines . 0)
                             (tab-bar-lines . 0) (cursor-type . nil)
                             (background-color . "#20242c")
                             (foreground-color . "#eeeeee")))
  (switch-to-buffer quiver-probe-buffer)
  (delete-other-windows)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (setq-local mode-line-format nil)
    (setq-local truncate-lines t)
    (insert "Quiver: SVG child-frame feasibility probe\n\n")
    (let ((start (point)))
      (insert "    alpha")
      (setq quiver-probe-target (cons (+ start 4) (point))))
    (insert "     [parent content must remain visible]\n\n"
            "       this text sits underneath the overlay\n\n"
            "                   ")
    (let ((start (point)))
      (insert "beta")
      (setq quiver-probe-click (cons start (point))))
    (insert "     <-- click beta with and without the child frame\n\n"
            "F8 toggles the overlay.  F9 reports diagnostics."))
  (goto-char (point-min))
  (set-buffer-modified-p nil)
  (local-set-key [f8] #'quiver-probe-toggle)
  (local-set-key [f9] #'quiver-probe-inspect)
  (set-frame-size quiver-probe-parent 90 24)
  (set-frame-position quiver-probe-parent 100 100)
  (redisplay t)
  (quiver-probe-log "Parent prepared; Emacs %s; SVG support available" emacs-version))

(defun quiver-probe-geometry ()
  (with-selected-frame quiver-probe-parent
    (let* ((window (selected-window))
           (edges (window-inside-pixel-edges window))
           ;; Only cover the upper part of the text area, leaving the
           ;; manual controls and minibuffer accessible.
           (width (min 650 (- (nth 2 edges) (nth 0 edges))))
           (height (min 250 (- (nth 3 edges) (nth 1 edges))))
           (source (quiver--range-rect
                    (quiver--make-range quiver-probe-target quiver-probe-buffer)
                    window width height))
           (target (quiver--range-rect
                    (quiver--make-range quiver-probe-click quiver-probe-buffer)
                    window width height)))
      (unless (and source target) (error "Fixture glyphs not visible"))
      (setq quiver-probe-clip (list (car edges) (cadr edges) width height)
            quiver-probe-curves (quiver--route-curves source (list target) width height 20))
      (unless quiver-probe-curves (error "No routed arrow"))
      (quiver-probe-log "Clip %S; curve %S; target rect %S"
                        quiver-probe-clip quiver-probe-curves target)
      target)))

(defun quiver-probe-show ()
  (unless (frame-live-p quiver-probe-parent) (error "Parent frame gone"))
  (cl-destructuring-bind (x y width height) quiver-probe-clip
    (setq quiver-probe-surface (get-buffer-create " *Quiver SVG surface*"))
    (with-current-buffer quiver-probe-surface
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq-local mode-line-format nil)
        (setq-local header-line-format nil)
        (setq-local cursor-type nil)
        (setq-local truncate-lines t)
        (insert-image (svg-image (quiver-probe-svg width height quiver-probe-curves)
                                 :ascent 100 :margin 0 :scale 1.0))
        (goto-char (point-min))
        (setq buffer-read-only t)))
    ;; No custom X calls or event forwarding: test stock Emacs parameters.
    (save-selected-window
      (setq quiver-probe-child
            (make-frame
             `((parent-frame . ,quiver-probe-parent)
               (name . "Quiver SVG overlay") (visibility . nil)
               (minibuffer . nil) (undecorated . t) (no-accept-focus . t)
               (no-focus-on-map . t) (no-other-frame . t)
               (skip-taskbar . t) (unspittable . t) (cursor-type . nil)
               (no-special-glyphs . t) (alpha-background . 0)
               (background-color . "#ff00ff")
               (internal-border-width . 0) (child-frame-border-width . 0)
               (left-fringe . 0) (right-fringe . 0)
               (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
               (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
               (left . ,x) (top . ,y))))
      (set-window-buffer (frame-root-window quiver-probe-child) quiver-probe-surface)
      (set-frame-size quiver-probe-child (+ width 1) (+ height 1) t)
      (set-frame-position quiver-probe-child x y)
      (make-frame-visible quiver-probe-child))
    (redisplay t)
    (quiver-probe-log "Child mapped: id=%S alpha-background=%S"
                      (frame-parameter quiver-probe-child 'window-id)
                      (frame-parameter quiver-probe-child 'alpha-background))))

(defun quiver-probe-hide ()
  (when (frame-live-p quiver-probe-child)
    (delete-frame quiver-probe-child t))
  (setq quiver-probe-child nil)
  (redisplay t))

(defun quiver-probe-toggle ()
  (interactive)
  (if (frame-live-p quiver-probe-child)
      (quiver-probe-hide)
    (quiver-probe-geometry)
    (quiver-probe-show)))

(defun quiver-probe-inspect ()
  (interactive)
  (quiver-probe-log "Selected parent=%S; focus=%S; mouse=%S; parent point=%S"
                    (eq (selected-frame) quiver-probe-parent)
                    (frame-focus-state quiver-probe-parent)
                    (mouse-pixel-position)
                    (with-current-buffer quiver-probe-buffer (point))))

(defun quiver-probe-click-target ()
  ;; Test genuine X pointer input at the same parent-relative coordinates
  ;; both times.  A baseline miss invalidates the comparison.
  (let* ((rect (quiver-probe-geometry))
         (x (+ (nth 0 quiver-probe-clip) (floor (+ (nth 0 rect) 2))))
         (y (+ (nth 1 quiver-probe-clip)
               (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))
         (id (frame-parameter quiver-probe-parent 'window-id)))
    (with-current-buffer quiver-probe-buffer (goto-char (point-min)))
    (quiver-probe-process "xdotool" "mousemove" "--window" id
                          (number-to-string x) (number-to-string y) "click" "1")))

(defun quiver-probe-hit-p ()
  (with-current-buffer quiver-probe-buffer
    (and (>= (point) (car quiver-probe-click))
         (<= (point) (cdr quiver-probe-click)))))

(defun quiver-probe-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (quiver-probe-prepare)
         (run-at-time 0.5 nil #'quiver-probe-step 'baseline))
        ('baseline
         (quiver-probe-geometry)
         (if (not quiver-probe-output)
             (quiver-probe-show)
           (quiver-probe-capture "before")
           (quiver-probe-click-target)
           (run-at-time 0.5 nil #'quiver-probe-step 'overlay)))
        ('overlay
         (setq quiver-probe-baseline (quiver-probe-hit-p))
         (quiver-probe-log "Baseline physical click hit parent token: %S" quiver-probe-baseline)
         (unless quiver-probe-baseline (error "Baseline click missed; cannot judge passthrough"))
         (with-current-buffer quiver-probe-buffer (goto-char (point-min)))
         (quiver-probe-show)
         (run-at-time 0.5 nil #'quiver-probe-step 'click))
        ('click
         (quiver-probe-capture "overlay")
         (quiver-probe-inspect)
         (quiver-probe-click-target)
         (run-at-time 0.5 nil #'quiver-probe-step 'result))
        ('result
         (let ((hit (quiver-probe-hit-p))
               (parent-selected (eq (selected-frame) quiver-probe-parent)))
           (quiver-probe-log "Overlay physical click hit parent token: %S" hit)
           (quiver-probe-log "Parent selected after click: %S" parent-selected)
           (with-temp-file (expand-file-name "result.txt" quiver-probe-output)
             (insert (format "emacs=%s\nbaseline-hit=%S\noverlay-hit=%S\nparent-selected=%S\nclip=%S\n"
                             emacs-version quiver-probe-baseline hit parent-selected quiver-probe-clip))))
         (quiver-probe-hide)
         (run-at-time 0.5 nil #'quiver-probe-step 'finish))
        ('finish
         (quiver-probe-capture "after")
         (kill-emacs 0)))
    (error
     (quiver-probe-log "Probe error: %S" err)
     (quiver-probe-hide)
     (when quiver-probe-output (kill-emacs 1)))))

;; Let GUI startup finish before touching glyph geometry or mapping frames.
(run-at-time 0.5 nil #'quiver-probe-step 'start)
