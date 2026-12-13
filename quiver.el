;;; quiver.el --- Semantic binding arrows for source buffers -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later
;; URL: https://github.com/vidjuheffex/quiver
;; Keywords: tools, languages
;; Version: 0.3.1
;; Package-Requires: ((emacs "30.1"))

;; This file is part of Quiver.
;;
;; Quiver is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; Quiver is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
;; or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public
;; License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with Quiver.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Quiver draws transient arrows from definitions to their references
;; using semantic information from Eglot, lsp-mode or Emacs's built-in
;; Lisp scope analyzer.  Native graphical arrows use macOS NS, Linux X11,
;; Linux Wayland/PGTK, or Windows; other builds use highlights.
;;
;; Enable the corresponding provider in its mode hook, or invoke one of
;; the provider enable commands in an existing source buffer.  The native
;; renderer is optional and is built only on explicit request with
;; M-x quiver-build-native.  See the project homepage for installation,
;; customization and platform limitations.
;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'thingatpt)
(require 'quiver-renderer)

(defgroup quiver nil
  "Graphical arrows over ordinary Emacs buffers."
  :group 'tools)

(defface quiver-stroke
  '((((background light)) :foreground "#087eac")
    (t :foreground "#56c8f5"))
  "Color of graphical binding arrows.")

(defcustom quiver-flip-y nil
  "Invert clip-local Y coordinates when constructing native paths.
The default uses the macOS renderer's normal coordinate orientation."
  :type 'boolean)

(defcustom quiver-line-width 1.8
  "Arrow stroke width in logical pixels."
  :type 'number)

(defcustom quiver-opacity 0.85
  "Arrow opacity, from zero to one."
  :type 'number)

(defcustom quiver-x11-rendering 'binary
  "Choose the graphical surface on Linux X11.
`binary' uses the shaped native child window.  `alpha' requests smooth
per-pixel opacity through an independent compositor helper, falling back
to the child when the helper or compositor is unavailable.
A change takes effect on the next arrow session (or `quiver-refresh')."
  :type '(choice (const :tag "Shaped child" binary)
                 (const :tag "Antialiased, with fallback" alpha))
  :group 'quiver)

(defcustom quiver-max-arrows 20
  "Maximum number of visible arrows, subject to the native limit of 100."
  :type 'integer)

(defcustom quiver-routing 'adaptive
  "How to arrange arrows when several references share a definition.
`adaptive' uses compact curves, side-specific lanes and fanned source
anchors.  `classic' retains the original independent-curve heuristic."
  :type '(choice (const adaptive) (const classic))
  :group 'quiver)

(defcustom quiver-arrow-gap 3.0
  "Distance in logical pixels between an adaptive arrow and its identifier."
  :type 'number
  :group 'quiver)

(defcustom quiver-lane-spacing 8.0
  "Preferred separation in logical pixels between adaptive arrow lanes.
Lanes compress when the window has insufficient room."
  :type 'number
  :group 'quiver)

(defconst quiver--directory
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

;; Range markers are owned by the session.  START advances on an insertion
;; exactly at its position, END does not.  Insertions outside a range therefore
;; do not accidentally become part of that range.
(cl-defstruct (quiver--range (:constructor quiver--range-create))
  start end)

(cl-defstruct (quiver--session (:constructor quiver--session-create))
  window buffer source targets renderer selected-only calibration last-geometry last-error
  geometry-key geometry-timer status-function)

;; Milestone 1 deliberately has one active overlay at a time.  The session owns
;; a window (not merely a buffer), so split windows have unambiguous geometry.
(defvar quiver--session nil)
(defvar quiver--timer nil)
(defvar quiver--refreshing nil)
(defvar quiver--native-updates 0)
(defvar quiver--native-skips 0)

(defun quiver--float-vector (&rest values)
  "Convert VALUES to a vector of floating-point numbers."
  (apply #'vector (mapcar #'float values)))

(defun quiver--make-range (range buffer)
  "Copy a nonempty, half-open (START . END) RANGE in BUFFER into markers."
  (unless (and (consp range) (integer-or-marker-p (car range))
               (integer-or-marker-p (cdr range)))
    (error "Expected a nonempty (START . END) buffer range: %S" range))
  (dolist (position (list (car range) (cdr range)))
    (when (and (markerp position) (not (eq (marker-buffer position) buffer)))
      (error "Range marker does not belong to the target buffer")))
  (with-current-buffer buffer
    (let ((start (if (markerp (car range)) (marker-position (car range)) (car range)))
          (end (if (markerp (cdr range)) (marker-position (cdr range)) (cdr range))))
      (unless (and (<= (point-min) start) (< start end) (<= end (point-max)))
        (error "Range is empty or outside the accessible buffer: %S" range))
      (quiver--range-create :start (copy-marker start t)
                                    :end (copy-marker end nil)))))

(defun quiver--free-range (range)
  "Release both markers owned by RANGE, if non-nil."
  (when range
    (set-marker (quiver--range-start range) nil)
    (set-marker (quiver--range-end range) nil)))

(defun quiver--range-positions (range)
  "Return RANGE's nonempty half-open buffer positions, or nil."
  (let ((start (marker-position (quiver--range-start range)))
        (end (marker-position (quiver--range-end range))))
    (and start end (< start end) (cons start end))))

(defun quiver--glyph (position window)
  "Return (X Y WIDTH HEIGHT) for visible buffer text at POSITION in WINDOW.
Coordinates are relative to the window's text area, with a top-left origin."
  (when (and (not (invisible-p position))
             (pos-visible-in-window-p position window))
    (when-let* ((p (posn-at-point position window))
                (xy (posn-x-y p))
                (wh (posn-object-width-height p)))
      (when (and (eq (posn-window p) window)
                 (null (posn-area p))
                 (null (posn-object p))
                 (equal (posn-point p) position)
                 (numberp (car xy)) (numberp (cdr xy))
                 (numberp (car wh)) (numberp (cdr wh))
                 (> (car wh) 0) (> (cdr wh) 0))
        (list (car xy) (cdr xy) (car wh) (cdr wh))))))

(defun quiver--range-rect (range window width height)
  "Return RANGE's clip-local (LEFT TOP RIGHT BOTTOM) rectangle in WINDOW.
WIDTH and HEIGHT are the clip dimensions.  Only fully visible ranges on
one visual row are supported."
  (when-let* ((positions (quiver--range-positions range))
              (start (car positions))
              (end (cdr positions)))
    (with-current-buffer (window-buffer window)
      (when (and (eq (marker-buffer (quiver--range-start range)) (current-buffer))
                 (<= (point-min) start (1- end) (1- (point-max)))
                 (save-excursion (goto-char start) (<= end (line-end-position))))
        (let ((first (quiver--glyph start window))
              (last (quiver--glyph (1- end) window)))
          (when (and first last (= (nth 1 first) (nth 1 last)))
            (let* ((left (min (car first) (car last)))
                   (top (nth 1 first))
                   (right (max (+ (car first) (nth 2 first))
                               (+ (car last) (nth 2 last))))
                   (bottom (+ top (max (nth 3 first) (nth 3 last)))))
              (when (and (<= 0 left right width) (<= 0 top bottom height))
                (list left top right bottom)))))))))

(defun quiver--clamp (value low high)
  "Clamp VALUE to the inclusive interval from LOW to HIGH."
  (max low (min value high)))

(defun quiver--curve (source target width height &optional index)
  "Route a cubic from SOURCE to TARGET inside a clip of WIDTH by HEIGHT.
Same-row arrows arc above the text (below if there is insufficient room).
Different-row arrows approach both identifiers from an outer side.  INDEX
varies the bend for multiple arrows.  The final control point lies outside
the target to orient the arrowhead.  This is not obstacle avoidance."
  (unless (equal source target)
    (pcase-let* ((`(,sl ,st ,sr ,sb) source)
                 (`(,tl ,tt ,tr ,tb) target)
                 (sx (/ (+ sl sr) 2.0)) (sy (/ (+ st sb) 2.0))
                 (tx (/ (+ tl tr) 2.0)) (ty (/ (+ tt tb) 2.0))
                 (bend (+ 20.0 (* 8.0 (min 5 (or index 0)))))
                 (gap 2.0))
      (if (= st tt)
          (let* ((top-space (min st tt))
                 (bottom-space (- height (max sb tb)))
                 (above (or (>= top-space bend) (>= top-space bottom-space)))
                 (start-y (if above (- st gap) (+ sb gap)))
                 (end-y (if above (- tt gap) (+ tb gap)))
                 (outer (if above (- (min start-y end-y) bend)
                          (+ (max start-y end-y) bend))))
            (setq start-y (quiver--clamp start-y 1.0 (1- height))
                  end-y (quiver--clamp end-y 1.0 (1- height))
                  outer (quiver--clamp outer 1.0 (1- height)))
            (quiver--float-vector sx start-y sx outer tx outer tx end-y))
        (let* ((left-space (min sl tl))
               (right-space (- width (max sr tr)))
               (left (if (< tx sx)
                         (or (>= left-space bend) (>= left-space right-space))
                       (and (< right-space bend) (> left-space right-space))))
               (start-x (if left (- sl gap) (+ sr gap)))
               (end-x (if left (- tl gap) (+ tr gap)))
               (outer (if left (- (min start-x end-x) bend)
                        (+ (max start-x end-x) bend))))
          (setq start-x (quiver--clamp start-x 1.0 (1- width))
                end-x (quiver--clamp end-x 1.0 (1- width))
                outer (quiver--clamp outer 1.0 (1- width)))
          (quiver--float-vector start-x sy outer sy outer ty end-x ty))))))

(defun quiver--rect-mid (rect axis)
  "Return RECT's center coordinate along AXIS (0 for x, 1 for y)."
  (/ (+ (nth axis rect) (nth (+ axis 2) rect)) 2.0))

(defun quiver--rect-overlap-p (a b)
  "Whether rectangles A and B have overlapping interiors."
  (and (< (nth 0 a) (nth 2 b)) (< (nth 0 b) (nth 2 a))
       (< (nth 1 a) (nth 3 b)) (< (nth 1 b) (nth 3 a))))

(defun quiver--rect-less-p (a b)
  "Return non-nil if rectangle A sorts lexicographically before B.
The geometry order is independent of provider response order."
  (cl-loop for x in a for y in b
           when (/= x y) return (< x y)))

(defun quiver--target-distance (source target)
  "Return squared center distance between SOURCE and TARGET.
Use this distance to prioritize nearby visible references."
  (let ((dx (- (quiver--rect-mid source 0) (quiver--rect-mid target 0)))
        (dy (- (quiver--rect-mid source 1) (quiver--rect-mid target 1))))
    (+ (* dx dx) (* dy dy))))

(defun quiver--ordered-targets (source targets)
  "Deduplicate TARGETS and order by distance from SOURCE, then geometry.
Do not mutate the caller's list or draw overlapping/self connections."
  (sort (delete-dups
         (cl-remove-if (lambda (rect) (quiver--rect-overlap-p source rect))
                       (copy-sequence targets)))
        (lambda (a b)
          (let ((da (quiver--target-distance source a))
                (db (quiver--target-distance source b)))
            (if (= da db) (quiver--rect-less-p a b) (< da db))))))

(defun quiver--route-room (source target side width height gap inset)
  "Return available depth outside SOURCE and TARGET along SIDE.
Use clip dimensions WIDTH and HEIGHT, allowing for GAP and INSET."
  (- (pcase side
       ('top (min (nth 1 source) (nth 1 target)))
       ('bottom (- height (max (nth 3 source) (nth 3 target))))
       ('left (min (nth 0 source) (nth 0 target)))
       ('right (- width (max (nth 2 source) (nth 2 target)))))
     gap inset))

(defun quiver--route-side (source target width height gap inset)
  "Choose a side for SOURCE and TARGET inside WIDTH by HEIGHT.
Same-row connections prefer above; other connections prefer the target's
horizontal direction.  Switch sides if the preferred lane lacks room after
GAP and INSET.  Return nil instead of forcing an arrow through its endpoint."
  (let* ((same-row (and (< (nth 1 source) (nth 3 target))
                        (< (nth 1 target) (nth 3 source))))
         (preferred (if same-row 'top
                      (if (< (quiver--rect-mid target 0)
                             (quiver--rect-mid source 0))
                          'left 'right)))
         (other (pcase preferred
                  ('top 'bottom) ('left 'right) ('right 'left)))
         (room (quiver--route-room source target preferred width height gap inset))
         (alternative (quiver--route-room source target other width height gap inset)))
    (cond
     ((>= room 10.0) preferred)
     ((and (>= alternative 3.0) (> alternative room)) other)
     ((>= room 3.0) preferred))))

(defun quiver--route-axis (side)
  "Coordinate parallel to the edge from which SIDE departs."
  (if (memq side '(top bottom)) 0 1))

(defun quiver--route-bend (source target side)
  "Scale the bend between SOURCE and TARGET along SIDE.
Keep the bend proportional to line height and separation, within compact limits."
  (let* ((axis (quiver--route-axis side))
         (separation (abs (- (quiver--rect-mid source axis)
                           (quiver--rect-mid target axis))))
         (line-height (max (- (nth 3 source) (nth 1 source))
                           (- (nth 3 target) (nth 1 target)))))
    (quiver--clamp (+ (* 0.5 line-height) (* 0.16 separation)) 8.0 42.0)))

(defun quiver--adaptive-curve (source target side depth fraction gap)
  "Construct a cubic from SOURCE to TARGET along SIDE.
The final tangent is perpendicular to the target edge.  FRACTION is the
location along the source edge, DEPTH is the lane's bend, and GAP keeps
both endpoints outside the identifier rectangles."
  (let* ((axis (quiver--route-axis side))
         (edge (pcase side ('left 0) ('top 1) ('right 2) ('bottom 3)))
         (sign (if (memq side '(top left)) -1.0 1.0))
         (from (+ (nth axis source)
                  (* fraction (- (nth (+ axis 2) source) (nth axis source)))))
         (to (quiver--rect-mid target axis))
         (start (+ (nth edge source) (* sign gap)))
         (end (+ (nth edge target) (* sign gap)))
         (outer (+ (if (< sign 0) (min start end) (max start end))
                   (* sign depth))))
    (if (= axis 0)
        (quiver--float-vector from start from outer to outer to end)
      (quiver--float-vector start from outer from outer to end to))))

(defun quiver--route-group (source targets side width height gap inset)
  "Route TARGETS from SOURCE along SIDE, nearest first.
Use clip dimensions WIDTH and HEIGHT with margins GAP and INSET.
Fan out source anchors by projected target position.  Compress lane spacing
to the smallest available corridor rather than clamping all control points
to the same boundary."
  (let* ((count (length targets))
         (room (apply #'min
                      (mapcar (lambda (target)
                                (quiver--route-room source target side
                                                    width height gap inset))
                              targets)))
         (desired (quiver--route-bend source (car targets) side))
         (base (min desired (if (= count 1) room
                              (max 3.0 (* 0.55 room)))))
         (step (if (= count 1) 0.0
                 (min (max 0.0 quiver-lane-spacing)
                      (/ (- room base) (float (1- count))))))
         (axis (quiver--route-axis side))
         (fan-order
          (sort (copy-sequence targets)
                (lambda (a b)
                  (let ((ma (quiver--rect-mid a axis))
                        (mb (quiver--rect-mid b axis)))
                    (if (= ma mb) (quiver--rect-less-p a b) (< ma mb)))))))
    (cl-loop for target in targets for lane from 0
             for rank = (cl-position target fan-order :test #'equal)
             for fraction = (if (= count 1) 0.5
                              (+ 0.2 (* 0.6 (/ rank (float (1- count))))))
             collect (quiver--adaptive-curve
                      source target side (+ base (* lane step)) fraction gap))))

(defun quiver--route-curves (source targets width height limit)
  "Arrange up to LIMIT visible connections from SOURCE to TARGETS.
WIDTH and HEIGHT specify the clip.  Adaptive routing is deterministic,
prioritizes nearby references and avoids overlapping endpoint rectangles.
It does not inspect unrelated glyphs for global obstacle avoidance."
  (when (and source (> limit 0) (>= width 3) (>= height 3))
    (if (eq quiver-routing 'classic)
        (let (result)
          (dolist (target targets)
            (when (< (length result) limit)
              (when-let* ((curve (quiver--curve source target width height (length result))))
                (push curve result))))
          (nreverse result))
      (let ((gap (max 0.5 quiver-arrow-gap))
            (inset (+ 0.5 (/ (quiver--clamp quiver-line-width 0.1 20.0) 2.0)))
            (count 0) groups)
        (dolist (target (quiver--ordered-targets source targets))
          (when (< count limit)
            (when-let* ((side (quiver--route-side source target width height gap inset)))
              (push target (alist-get side groups))
              (cl-incf count))))
        (cl-loop for side in '(top bottom left right)
                 for group = (nreverse (alist-get side groups))
                 when group append (quiver--route-group source group side
                                                        width height gap inset))))))

(defun quiver--visible-target-rects (ranges window width height)
  "Collect visible endpoint rectangles for RANGES in WINDOW.
WIDTH and HEIGHT specify the clip dimensions.  Exclude offscreen ranges
by buffer position, then require a real glyph rectangle."
  (let ((start (window-start window))
        (end (window-end window)))
    (cl-loop for range in ranges
             for positions = (quiver--range-positions range)
             for rect = (and positions
                             (<= start (car positions))
                             (or (null end) (<= (cdr positions) end))
                             (quiver--range-rect range window width height))
             when rect collect rect)))

(defun quiver--style (frame)
  "Convert the stroke face in FRAME to the native RGBA/width vector."
  (let* ((name (face-foreground 'quiver-stroke frame t))
         (rgb (and name (color-values name frame))))
    (unless rgb (setq rgb '(4096 41000 62000)))
    (apply #'quiver--float-vector
           (append (mapcar (lambda (v) (/ v 65535.0)) rgb)
                   (list (quiver--clamp quiver-opacity 0.0 1.0)
                         (quiver--clamp quiver-line-width 0.1 20.0))))))

(defun quiver--hide-surface ()
  "Hide the current session's renderer without releasing its binding."
  (when-let* ((renderer (and quiver--session
                             (quiver--session-renderer quiver--session))))
    (funcall (quiver--renderer-hide renderer))))

(defun quiver--paint (clip curves style flip-y)
  "Paint CURVES within CLIP using STYLE and coordinate flag FLIP-Y.
Count whether the native layer changed.  The native side checks actual
backing scale and layer attachment, not just Lisp geometry.  Older loaded
modules return t for every update."
  (let* ((renderer (quiver--session-renderer quiver--session))
         (status (funcall (quiver--renderer-update renderer)
                          clip (vconcat curves) style flip-y)))
    (if (eq status :unchanged)
        (cl-incf quiver--native-skips)
      (cl-incf quiver--native-updates))
    status))

(defun quiver--window-valid-p (session)
  "Return non-nil if SESSION still has a usable window and buffer."
  (let ((window (quiver--session-window session))
        (buffer (quiver--session-buffer session)))
    (and (window-live-p window) (buffer-live-p buffer)
         (eq (window-buffer window) buffer))))

(defun quiver--frame-active-p (frame)
  "Whether FRAME is eligible for automatic annotations.
An unknown focus state is not evidence of focus loss."
  (and (frame-live-p frame)
       (or (not (display-graphic-p frame))
           (and (eq (frame-visible-p frame) t)
                (frame-focus-state frame)))))

(defun quiver--semantic-window-p (window)
  "Whether WINDOW is the current automatic annotation target."
  (and (window-live-p window)
       (eq window (selected-window))
       (not (window-minibuffer-p window))
       (not (active-minibuffer-window))
       (quiver--frame-active-p (window-frame window))))

(defun quiver--session-ready-p (session)
  "Check SESSION before drawing, hiding or releasing it if necessary.
Manual sessions remain pinned to their window even when another split is
selected.  Automatic sessions must still own the current semantic window."
  (when (eq session quiver--session)
    (cond
     ((not (quiver--window-valid-p session))
      (quiver-clear)
      nil)
     ((or (not (eq (frame-visible-p
                    (window-frame (quiver--session-window session))) t))
          (and (quiver--session-selected-only session)
               (not (quiver--semantic-window-p
                     (quiver--session-window session)))))
      (quiver--hide-surface)
      (setf (quiver--session-last-geometry session) nil)
      nil)
     (t t))))

(defun quiver--notify-render-status (session err)
  "Notify SESSION's optional owner of a rendering result or ERR.
Never let an owner callback propagate an error into the renderer."
  (when (eq session quiver--session)
    (when-let* ((notify (quiver--session-status-function session)))
      (condition-case callback-error
          (funcall notify session err)
        (error (message "Quiver renderer notification: %s"
                        (error-message-string callback-error)))))))

(defun quiver--render-failed (session err)
  "Hide failed SESSION and report ERR only while it still owns the surface."
  (when (eq session quiver--session)
    (ignore-errors (quiver--hide-surface))
    (setf (quiver--session-last-geometry session) nil)
    (unless (equal err (quiver--session-last-error session))
      (message "Quiver: %s" (error-message-string err)))
    (setf (quiver--session-last-error session) err)
    (quiver--notify-render-status session err)))

(defun quiver--refresh (&optional expected)
  "Update the active overlay after redisplay.
A delayed callback for EXPECTED must not touch a replacement session."
  (when (or (null expected) (eq expected quiver--session))
    (setq quiver--timer nil)
    (when-let* ((session quiver--session))
      (let ((quiver--refreshing session))
        (condition-case err
            (when (quiver--session-ready-p session)
              (redisplay t)
              ;; Redisplay may run hooks that change the window or session.
              (when (quiver--session-ready-p session)
                (let* ((window (quiver--session-window session))
                       (edges (window-inside-pixel-edges window))
                       (width (- (nth 2 edges) (nth 0 edges)))
                       (height (- (nth 3 edges) (nth 1 edges)))
                       (clip (quiver--float-vector (nth 0 edges) (nth 1 edges) width height))
                       (source (quiver--range-rect (quiver--session-source session)
                                                   window width height))
                       (limit (max 0 (min 100 quiver-max-arrows)))
                       (curves (cond
                                ((or (< width 3) (< height 3)) nil)
                                ((quiver--session-calibration session)
                                 (list (quiver--float-vector 20 20 100 20 100 80 160 80)))
                                ((and source (> limit 0))
                                 (quiver--route-curves
                                  source
                                  (quiver--visible-target-rects
                                   (quiver--session-targets session) window width height)
                                  width height limit)))))
                  (setf (quiver--session-last-geometry session)
                        (list :clip clip :curves curves :source source))
                  (let ((status (if curves
                                    (quiver--paint clip curves
                                                   (quiver--style (window-frame window))
                                                   quiver-flip-y)
                                  (quiver--hide-surface))))
                    (setf (quiver--session-last-error session) nil)
                    ;; Asynchronous renderers keep fallback highlights until
                    ;; their current generation is actually acknowledged.
                    (unless (eq status :pending)
                      (quiver--notify-render-status session nil))))))
          (error (quiver--render-failed session err)))))))

(defun quiver--queue (&rest _)
  "Coalesce redraw requests outside redisplay-sensitive hooks."
  (when (and quiver--session (not (eq quiver--refreshing quiver--session))
             (not (timerp quiver--timer)))
    (setq quiver--timer (run-at-time 0.05 nil #'quiver--refresh quiver--session))))

(defun quiver--poll-geometry (expected)
  "Queue a geometry pass if EXPECTED's native metrics have changed.
Only the current session may request a refresh.  A renderer's optional
geometry key is sampled on the Emacs thread, never from a GTK callback."
  (when (eq expected quiver--session)
    (when-let* ((renderer (quiver--session-renderer expected))
                (read-key (quiver--renderer-geometry-key renderer)))
      (condition-case err
          (let ((key (funcall read-key)))
            (unless (equal key (quiver--session-geometry-key expected))
              (setf (quiver--session-geometry-key expected) key)
              (quiver--queue)))
        (error (quiver--render-failed expected err))))))

(defun quiver--watch-geometry (session)
  "Watch SESSION only when its renderer exposes independent geometry."
  (when-let* ((renderer (quiver--session-renderer session))
              (read-key (quiver--renderer-geometry-key renderer)))
    (setf (quiver--session-geometry-key session) (funcall read-key)
          (quiver--session-geometry-timer session)
          (run-at-time 0.25 0.25 #'quiver--poll-geometry session))))

(defun quiver--frame-deleted (frame)
  "Clear the renderer when its owning FRAME is deleted."
  (when (and quiver--session
             (let ((window (quiver--session-window quiver--session)))
               (or (not (window-live-p window)) (eq frame (window-frame window)))))
    (quiver-clear)))

(defun quiver--install-hooks (buffer)
  "Install renderer lifecycle hooks in BUFFER."
  (with-current-buffer buffer
    (add-hook 'after-change-functions #'quiver--queue nil t)
    (add-hook 'kill-buffer-hook #'quiver-clear nil t)
    (add-hook 'change-major-mode-hook #'quiver-clear nil t))
  (add-hook 'post-command-hook #'quiver--queue)
  (add-hook 'window-scroll-functions #'quiver--queue)
  (add-hook 'window-size-change-functions #'quiver--queue)
  (add-hook 'window-configuration-change-hook #'quiver--queue)
  (add-hook 'window-state-change-functions #'quiver--queue)
  (add-function :after after-focus-change-function #'quiver--queue)
  (add-hook 'delete-frame-functions #'quiver--frame-deleted)
  (add-hook 'kill-emacs-hook #'quiver-clear))

(defun quiver-clear ()
  "Remove the overlay, release markers, and cancel all session hooks/timers."
  (interactive)
  (let ((session quiver--session))
    (setq quiver--session nil)
    (when (timerp quiver--timer) (cancel-timer quiver--timer))
    (setq quiver--timer nil)
    (remove-hook 'post-command-hook #'quiver--queue)
    (remove-hook 'window-scroll-functions #'quiver--queue)
    (remove-hook 'window-size-change-functions #'quiver--queue)
    (remove-hook 'window-configuration-change-hook #'quiver--queue)
    (remove-hook 'window-state-change-functions #'quiver--queue)
    (remove-function after-focus-change-function #'quiver--queue)
    (remove-hook 'delete-frame-functions #'quiver--frame-deleted)
    (remove-hook 'kill-emacs-hook #'quiver-clear)
    (when session
      (when (timerp (quiver--session-geometry-timer session))
        (cancel-timer (quiver--session-geometry-timer session)))
      (setf (quiver--session-geometry-timer session) nil)
      (let ((buffer (quiver--session-buffer session)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (remove-hook 'after-change-functions #'quiver--queue t)
            (remove-hook 'kill-buffer-hook #'quiver-clear t)
            (remove-hook 'change-major-mode-hook #'quiver-clear t))))
      (quiver--free-range (quiver--session-source session))
      (mapc #'quiver--free-range (quiver--session-targets session))
      (when-let* ((renderer (quiver--session-renderer session)))
        (condition-case err
            (funcall (quiver--renderer-clear renderer))
          (error (message "Quiver renderer cleanup: %s"
                          (error-message-string err))))))))

;;;###autoload
(defun quiver-draw (window source targets)
  "Draw arrows in WINDOW from SOURCE to TARGETS.
SOURCE is a nonempty half-open (START . END) buffer range; TARGETS is a list
of such ranges, all in WINDOW's buffer.  Numeric positions or markers in that
buffer are accepted.  Ranges track edits via private markers, without changing
buffer text, undo history or point.  A new call replaces the active overlay.
Returns the session; `quiver-clear' releases it."
  (unless (and (window-live-p window) (not (window-minibuffer-p window)))
    (user-error "Choose a live ordinary window"))
  (let ((buffer (window-buffer window))
        (frame (window-frame window))
        (source-range nil) (target-ranges nil) (ok nil)
        (renderer nil))
    (setq renderer (quiver--prepare-renderer frame quiver--directory))
    ;; Validate and copy new ranges before discarding the previous session.
    (unwind-protect
        (progn
          (setq source-range (quiver--make-range source buffer))
          (dolist (range targets)
            (push (quiver--make-range range buffer) target-ranges))
          (quiver-clear)
          (setq quiver--session
                (quiver--session-create :window window :buffer buffer
                                        :source source-range
                                        :targets (nreverse target-ranges)
                                        :renderer renderer))
          ;; Own the new renderer before binding, so a partially failed
          ;; attachment is also cleared by the unwind-protect below.
          (funcall (quiver--renderer-bind renderer) frame)
          (quiver--install-hooks buffer)
          (quiver--watch-geometry quiver--session)
          (quiver--queue)
          (setq ok t)
          quiver--session)
      (unless ok
        (if (and quiver--session
                 (eq source-range (quiver--session-source quiver--session)))
            (quiver-clear)
          (quiver--free-range source-range)
          (mapc #'quiver--free-range target-ranges))))))

(defun quiver--range-at-point ()
  "Return the active region or symbol range at point, or signal an error."
  (or (and (use-region-p) (cons (region-beginning) (region-end)))
      (bounds-of-thing-at-point 'symbol)
      (user-error "Select a region or place point on an identifier")))

;;;###autoload
(defun quiver-mark-source ()
  "Choose the active region or identifier at point as the arrow source."
  (interactive)
  (quiver-draw (selected-window) (quiver--range-at-point) nil)
  (message "Source marked; move to another identifier and M-x quiver-add-target"))

;;;###autoload
(defun quiver-add-target ()
  "Add an arrow to the active region or identifier at point."
  (interactive)
  (let ((session quiver--session))
    (unless (and session (quiver--window-valid-p session)
                 (eq (selected-window) (quiver--session-window session)))
      (user-error "Mark a source in this window first"))
    (let ((range (quiver--range-at-point)))
      (unless (or (equal range (quiver--range-positions (quiver--session-source session)))
                  (cl-some (lambda (existing) (equal range (quiver--range-positions existing)))
                           (quiver--session-targets session)))
        (setf (quiver--session-targets session)
              (append (quiver--session-targets session)
                      (list (quiver--make-range range (current-buffer))))))
      (quiver--queue))))

;;;###autoload
(defun quiver-renderer-diagnostics ()
  "Report the active renderer's Lisp and native geometry in *Messages*."
  (interactive)
  (let ((session quiver--session))
    (unless session (user-error "No active arrow session"))
    (let ((info (format "Emacs %s | %s | %s\nRenderer: %s\nFlip Y: %s\nNative: %s\nGeometry: %S\nLast error: %S"
                        emacs-version system-configuration window-system
                        (quiver--renderer-name (quiver--session-renderer session))
                        quiver-flip-y
                        (condition-case err
                            (funcall (quiver--renderer-inspect
                                      (quiver--session-renderer session)))
                          (error (error-message-string err)))
                        (quiver--session-last-geometry session)
                        (quiver--session-last-error session))))
      (message "%s" info)
      info)))

(autoload 'quiver-build-native "quiver-build" nil t)
(autoload 'quiver-mode "quiver-mode" nil t)
(autoload 'quiver-elisp-enable "quiver-elisp" nil t)
(autoload 'quiver-elisp-disable "quiver-elisp" nil t)
(autoload 'quiver-elisp-setup "quiver-elisp" nil nil)

(autoload 'quiver-lsp-mode-setup "quiver-lsp-mode" nil nil)
(autoload 'quiver-lsp-mode-enable "quiver-lsp-mode" nil t)
(autoload 'quiver-lsp-mode-disable "quiver-lsp-mode" nil t)
(autoload 'quiver-lsp-mode-diagnostics "quiver-lsp-mode" nil t)

(provide 'quiver)
;;; quiver.el ends here
