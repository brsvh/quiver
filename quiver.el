;;; quiver.el --- Semantic binding arrows for source buffers -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later
;; URL: https://github.com/vidjuheffex/quiver
;; Keywords: tools, languages
;; Version: 0.5.0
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
`binary' uses solid stroke pixels, through an independent compositor
helper when available, otherwise a shaped native child.  `alpha' requests
smooth per-pixel opacity through the helper, falling back to binary.
A change takes effect on the next arrow session (or `quiver-refresh')."
  :type '(choice (const :tag "Solid strokes" binary)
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
  window buffer source targets renderer automatic calibration last-geometry last-error
  geometry-key geometry-timer status-function timer refreshing independent spanning)

(cl-defstruct (quiver--placement (:constructor quiver--placement-create))
  "A visible semantic range's window, frame-relative edges and local rectangle."
  window edges rect)

(defvar quiver--sessions nil
  "Alist of ordinary windows and their owned drawing sessions.
Singleton renderer descriptors cannot coexist with other sessions.")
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

(defun quiver--edge-width (edges)
  "Return the width of the pixel rectangle EDGES."
  (- (nth 2 edges) (nth 0 edges)))

(defun quiver--edge-height (edges)
  "Return the height of the pixel rectangle EDGES."
  (- (nth 3 edges) (nth 1 edges)))

(defun quiver--edges-to-clip (edges)
  "Convert frame-relative EDGES into the native logical-pixel clip."
  (quiver--float-vector (nth 0 edges) (nth 1 edges)
                        (quiver--edge-width edges) (quiver--edge-height edges)))

(defun quiver--spanning-layout (session)
  "Return same-document text clips in SESSION's frame, owner first.
The window order is deterministic for the current layout.  Do not
select windows or search other frames, buffers or minibuffers."
  (let ((owner (quiver--session-window session))
        (buffer (quiver--session-buffer session)))
    (cl-loop for window in (window-list (window-frame owner) 'never owner)
             when (and (window-live-p window)
                       (not (window-minibuffer-p window))
                       (eq (window-buffer window) buffer))
             collect (cons window (window-inside-pixel-edges window)))))

(defun quiver--place-range (range layout)
  "Resolve RANGE to its first visible glyph rectangle in ordered LAYOUT.
The semantic range remains owned by its session; a placement owns no
markers or native resources."
  (cl-loop for entry in layout
           for window = (car entry)
           for edges = (cdr entry)
           for width = (quiver--edge-width edges)
           for height = (quiver--edge-height edges)
           thereis (when (and (>= width 3) (>= height 3))
                     (when-let* ((rect (quiver--range-rect range window width height)))
                       (quiver--placement-create :window window :edges edges
                                                 :rect rect)))))

(defun quiver--bounding-edges (rectangles)
  "Return the smallest rectangle containing nonempty RECTANGLES."
  (list (apply #'min (mapcar #'car rectangles))
        (apply #'min (mapcar #'cadr rectangles))
        (apply #'max (mapcar (lambda (rect) (nth 2 rect)) rectangles))
        (apply #'max (mapcar (lambda (rect) (nth 3 rect)) rectangles))))

(defun quiver--placement-in-clip (placement edges)
  "Translate PLACEMENT's glyph rectangle into the clip defined by EDGES."
  (let* ((origin (quiver--placement-edges placement))
         (dx (- (car origin) (car edges)))
         (dy (- (cadr origin) (cadr edges))))
    (cl-loop for value in (quiver--placement-rect placement)
             for i from 0 collect (+ value (if (= (% i 2) 0) dx dy)))))

(defun quiver--curve-in-clip (curve old-edges new-edges)
  "Translate a local CURVE from OLD-EDGES to NEW-EDGES."
  (let ((dx (- (car old-edges) (car new-edges)))
        (dy (- (cadr old-edges) (cadr new-edges))))
    (vconcat (cl-loop for value across curve
                      for i from 0 collect (+ value (if (= (% i 2) 0) dx dy))))))

(defun quiver--local-geometry (session limit)
  "Compute SESSION's original window-local geometry with arrow LIMIT."
  (let* ((window (quiver--session-window session))
         (edges (window-inside-pixel-edges window))
         (width (quiver--edge-width edges))
         (height (quiver--edge-height edges))
         (source (quiver--range-rect (quiver--session-source session)
                                     window width height))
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
    (list :clip (quiver--edges-to-clip edges) :curves curves :source source)))

(defun quiver--spanning-geometry (session limit)
  "Compute same-document geometry for SESSION across ordinary splits.
Use one placement per semantic endpoint, preferring the owner window.
If the owner lacks a reference, prefer a placement alongside the
definition before considering other windows.  Local curves retain their
original clip-local routing and consume the arrow budget first.  Expand
the native clip only if a spanning curve is actually produced.
This private path does not change semantic activation or native ownership."
  (when-let* ((layout (quiver--spanning-layout session))
              (source (quiver--place-range (quiver--session-source session) layout)))
    (let* ((window (quiver--placement-window source))
           (local-edges (quiver--placement-edges source))
           (local-source (quiver--placement-rect source))
           (target-layout (delete-dups
                           (append (list (car layout) (assq window layout))
                                   (copy-sequence layout))))
           (targets (delete-dups
                     (delq nil
                           (mapcar (lambda (range)
                                     (quiver--place-range range target-layout))
                                   (quiver--session-targets session)))))
           (local (cl-remove-if-not
                   (lambda (target) (eq window (quiver--placement-window target)))
                   targets))
           (remote (cl-remove-if
                    (lambda (target) (eq window (quiver--placement-window target)))
                    targets))
           (local-curves
            (quiver--route-curves local-source
                                  (mapcar #'quiver--placement-rect local)
                                  (quiver--edge-width local-edges)
                                  (quiver--edge-height local-edges) limit))
           (remaining (- limit (length local-curves)))
           (edges local-edges)
           (curves local-curves))
      (when (and remote (> remaining 0))
        (let* ((expanded (quiver--bounding-edges
                          (cons local-edges (mapcar #'quiver--placement-edges remote))))
               (spanning (quiver--route-curves
                          (quiver--placement-in-clip source expanded)
                          (mapcar (lambda (target)
                                    (quiver--placement-in-clip target expanded))
                                  remote)
                          (quiver--edge-width expanded)
                          (quiver--edge-height expanded) remaining)))
          (when spanning
            (setq edges expanded
                  curves (append
                          (mapcar (lambda (curve)
                                    (quiver--curve-in-clip curve local-edges expanded))
                                  local-curves)
                          spanning)))))
      (list :clip (quiver--edges-to-clip edges) :curves curves
            :source (quiver--placement-in-clip source edges)))))

(defun quiver--session-geometry (session)
  "Compute SESSION's geometry without touching renderer resources."
  (let ((limit (max 0 (min 100 quiver-max-arrows))))
    (or (and (quiver--session-spanning session)
             (not (quiver--session-calibration session))
             (quiver--spanning-geometry session limit))
        (quiver--local-geometry session limit))))

(defun quiver--style (frame)
  "Convert the stroke face in FRAME to the native RGBA/width vector."
  (let* ((name (face-foreground 'quiver-stroke frame t))
         (rgb (and name (color-values name frame))))
    (unless rgb (setq rgb '(4096 41000 62000)))
    (apply #'quiver--float-vector
           (append (mapcar (lambda (v) (/ v 65535.0)) rgb)
                   (list (quiver--clamp quiver-opacity 0.0 1.0)
                         (quiver--clamp quiver-line-width 0.1 20.0))))))

(defun quiver--session-for-window (&optional window)
  "Return the session belonging to WINDOW, defaulting to selection."
  (cdr (assq (or window (selected-window)) quiver--sessions)))

(defun quiver--current-session ()
  "Return the selected window's session, or the first pinned session.
Only interactive diagnostics and developer conveniences use this lookup."
  (or (quiver--session-for-window) (cdar quiver--sessions)))

(defun quiver--session-owned-p (session)
  "Whether SESSION still owns its window's registry entry."
  (and session
       (eq session (cdr (assq (quiver--session-window session)
                              quiver--sessions)))))

(defun quiver--hide-surface (&optional session)
  "Hide SESSION's renderer without releasing its binding."
  (let ((session (or session (quiver--current-session))))
    (when (quiver--session-owned-p session)
      (when-let* ((renderer (quiver--session-renderer session)))
        (funcall (quiver--renderer-hide renderer))))))

(defun quiver--paint (clip curves style flip-y &optional session)
  "Paint CURVES within CLIP using STYLE and FLIP-Y for SESSION.
Count whether the native layer changed."
  (let ((session (or session (quiver--current-session))))
    (when (quiver--session-owned-p session)
      (let* ((renderer (quiver--session-renderer session))
             (status (funcall (quiver--renderer-update renderer)
                              clip (vconcat curves) style flip-y)))
        (if (eq status :unchanged)
            (cl-incf quiver--native-skips)
          (cl-incf quiver--native-updates))
        status))))

(defun quiver--window-valid-p (session)
  "Return non-nil if SESSION still has a usable window and buffer."
  (let ((window (quiver--session-window session))
        (buffer (quiver--session-buffer session)))
    (and (window-live-p window) (buffer-live-p buffer)
         (eq (window-buffer window) buffer))))

(declare-function x-window-property "xfns.c"
                  (prop &optional frame type source delete-p vector-ret-p))

(defun quiver--x11-window-number (value)
  "Normalize VALUE from an X window ID or a single WINDOW property."
  (let ((id (cond
             ((integerp value) value)
             ((stringp value)
              (let ((number (string-to-number value)))
                (and (integerp number)
                     (equal value (number-to-string number))
                     number)))
             ((and (vectorp value) (= (length value) 1))
              (quiver--x11-window-number (aref value 0)))
             ;; On narrow builds a 32-bit X value may be represented
             ;; as its high and low 16-bit integer halves.
             ((and (consp value)
                   (natnump (car value)) (natnump (cdr value))
                   (<= (car value) #xffff) (<= (cdr value) #xffff))
              (+ (ash (car value) 16) (cdr value))))))
    (when (and id (< 0 id) (<= id #xffffffff)) id)))

(defun quiver--x11-active-client-p (frame)
  "Whether the X11 window manager still identifies FRAME as active.
Temporary input grabs can produce focus-out events without changing
the active client.  Consult the EWMH root WINDOW property on FRAME's
own display; missing or invalid information does not override focus loss."
  (and (eq (window-system frame) 'x)
       (not (frame-parent frame))
       (fboundp 'x-window-property)
       (condition-case nil
           (let ((outer (quiver--x11-window-number
                         (frame-parameter frame 'outer-window-id)))
                 (active (quiver--x11-window-number
                          (x-window-property "_NET_ACTIVE_WINDOW"
                                             frame "WINDOW" 0 nil t))))
             (and outer active (= outer active)))
         (error nil))))

(defun quiver--frame-active-p (frame)
  "Whether FRAME is eligible for automatic annotations.
An unknown focus state is not evidence of focus loss.  On X11, an
explicitly active WM client can corroborate focus during a transient grab."
  (and (frame-live-p frame)
       (or (not (display-graphic-p frame))
           (and (eq (frame-visible-p frame) t)
                (or (frame-focus-state frame)
                    (quiver--x11-active-client-p frame))))))

(defcustom quiver-window-scope 'selected
  "Choose which windows receive automatic semantic annotations.
The default, selected, follows only the selected ordinary window.
The visible choice follows each managed ordinary window in the selected
frame, using its own point.  GUI hover remains selected-window-only.
Both choices suspend automatic annotations during minibuffer activation
or known graphical focus loss.  Manual drawings are unaffected.
This is a frame-wide policy; set it globally."
  :type '(choice (const :tag "Selected window" selected)
                 (const :tag "Visible windows in selected frame" visible))
  :group 'quiver)

(defun quiver--semantic-window-p (window)
  "Whether WINDOW is eligible for automatic annotations under current scope."
  (and (window-live-p window)
       (eq (window-frame window) (selected-frame))
       (or (eq quiver-window-scope 'visible)
           (eq window (selected-window)))
       (not (window-minibuffer-p window))
       (not (active-minibuffer-window))
       (quiver--frame-active-p (window-frame window))))

(defun quiver--session-ready-p (session)
  "Check SESSION before drawing, hiding or releasing it if necessary.
Manual sessions remain pinned to their window even when another split is
selected.  Automatic sessions must still belong to the current scope."
  (when (quiver--session-owned-p session)
    (cond
     ((not (quiver--window-valid-p session))
      (quiver--clear-session session)
      nil)
     ((or (not (eq (frame-visible-p
                    (window-frame (quiver--session-window session))) t))
          (and (quiver--session-automatic session)
               (not (quiver--semantic-window-p
                     (quiver--session-window session)))))
      (quiver--hide-surface session)
      (setf (quiver--session-last-geometry session) nil)
      nil)
     (t t))))

(defun quiver--notify-render-status (session err)
  "Notify SESSION's optional owner of a rendering result or ERR.
Never let an owner callback propagate an error into the renderer."
  (when (quiver--session-owned-p session)
    (when-let* ((notify (quiver--session-status-function session)))
      (condition-case callback-error
          (funcall notify session err)
        (error (message "Quiver renderer notification: %s"
                        (error-message-string callback-error)))))))

(defun quiver--render-failed (session err)
  "Hide failed SESSION and report ERR only while it still owns the surface."
  (when (quiver--session-owned-p session)
    (ignore-errors (quiver--hide-surface session))
    (setf (quiver--session-last-geometry session) nil)
    (unless (equal err (quiver--session-last-error session))
      (message "Quiver: %s" (error-message-string err)))
    (setf (quiver--session-last-error session) err)
    (quiver--notify-render-status session err)))

(defun quiver--cancel-redraw (session)
  "Cancel SESSION's coalesced redraw timer."
  (when (timerp (quiver--session-timer session))
    (cancel-timer (quiver--session-timer session)))
  (setf (quiver--session-timer session) nil))

(defun quiver--refresh (&optional expected)
  "Update EXPECTED's overlay after redisplay.
A delayed callback must not touch a replacement or sibling session.
With no EXPECTED, refresh the current session for developer convenience."
  (let ((session (or expected (quiver--current-session))))
    (when (and (quiver--session-owned-p session)
               (not (quiver--session-refreshing session)))
      (quiver--cancel-redraw session)
      (setf (quiver--session-refreshing session) t)
      (unwind-protect
          (condition-case err
              (when (quiver--session-ready-p session)
                (redisplay t)
                (when (quiver--session-ready-p session)
                  (with-current-buffer (quiver--session-buffer session)
                    (let* ((window (quiver--session-window session))
                           (geometry (quiver--session-geometry session))
                           (clip (plist-get geometry :clip))
                           (curves (plist-get geometry :curves)))
                      (setf (quiver--session-last-geometry session) geometry)
                      (let ((status (if curves
                                        (quiver--paint clip curves
                                                       (quiver--style (window-frame window))
                                                       quiver-flip-y session)
                                      (quiver--hide-surface session))))
                        (setf (quiver--session-last-error session) nil)
                        (unless (eq status :pending)
                          (quiver--notify-render-status session nil)))))))
            (error (quiver--render-failed session err)))
        (setf (quiver--session-refreshing session) nil)))))

(defun quiver--queue-session (session)
  "Coalesce a redraw for SESSION without touching sibling timers."
  (when (and (quiver--session-owned-p session)
             (not (quiver--session-refreshing session))
             (not (timerp (quiver--session-timer session))))
    (setf (quiver--session-timer session)
          (run-at-time 0.05 nil #'quiver--refresh session))))

(defun quiver--queue (&rest _)
  "Queue each live session after a global editor event."
  (dolist (entry quiver--sessions)
    (quiver--queue-session (cdr entry))))

(defun quiver--buffer-changed (&rest _)
  "Queue only sessions displaying the edited buffer."
  (dolist (entry quiver--sessions)
    (let ((session (cdr entry)))
      (when (eq (current-buffer) (quiver--session-buffer session))
        (quiver--queue-session session)))))

(defun quiver--window-scrolled (window &rest _)
  "Queue WINDOW's own session and relevant private spanning sessions.
An ordinary local drawing still observes only its own window's scroll."
  (dolist (entry quiver--sessions)
    (let* ((session (cdr entry))
           (owner (quiver--session-window session)))
      (when (or (eq owner window)
                (and (quiver--session-spanning session)
                     (window-live-p owner)
                     (window-live-p window)
                     (eq (window-frame owner) (window-frame window))
                     (eq (quiver--session-buffer session) (window-buffer window))))
        (quiver--queue-session session)))))

(defun quiver--poll-geometry (expected)
  "Queue a geometry pass if EXPECTED's native metrics have changed.
Only an owned session may request a refresh.  A renderer's optional
geometry key is sampled on the Emacs thread, never from a GTK callback."
  (when (quiver--session-owned-p expected)
    (when-let* ((renderer (quiver--session-renderer expected))
                (read-key (quiver--renderer-geometry-key renderer)))
      (condition-case err
          (let ((key (funcall read-key)))
            (unless (equal key (quiver--session-geometry-key expected))
              (setf (quiver--session-geometry-key expected) key)
              (quiver--queue-session expected)))
        (error (quiver--render-failed expected err))))))

(defun quiver--watch-geometry (session)
  "Watch SESSION only when its renderer exposes independent geometry."
  (when-let* ((renderer (quiver--session-renderer session))
              (read-key (quiver--renderer-geometry-key renderer)))
    (let ((key (funcall read-key)))
      (when (quiver--session-owned-p session)
        (setf (quiver--session-geometry-key session) key
              (quiver--session-geometry-timer session)
              (run-at-time 0.25 0.25 #'quiver--poll-geometry session))))))

(defun quiver--frame-deleted (frame)
  "Retire only sessions whose owning FRAME is being deleted."
  (quiver--clear-matching
   (lambda (session)
     (let ((window (quiver--session-window session)))
       (or (not (window-live-p window)) (eq frame (window-frame window)))))))

(defun quiver--buffer-deleted ()
  "Retire sessions displaying the buffer that changes mode or dies."
  (let ((buffer (current-buffer)))
    (quiver--clear-matching
     (lambda (session) (eq buffer (quiver--session-buffer session))))))

(defun quiver--install-hooks (buffer)
  "Install shared renderer hooks and BUFFER-local lifecycle hooks."
  (with-current-buffer buffer
    (add-hook 'after-change-functions #'quiver--buffer-changed nil t)
    (add-hook 'kill-buffer-hook #'quiver--buffer-deleted nil t)
    (add-hook 'change-major-mode-hook #'quiver--buffer-deleted nil t))
  (add-hook 'post-command-hook #'quiver--queue)
  (add-hook 'window-scroll-functions #'quiver--window-scrolled)
  (add-hook 'window-size-change-functions #'quiver--queue)
  (add-hook 'window-configuration-change-hook #'quiver--queue)
  (add-hook 'window-state-change-functions #'quiver--queue)
  (unless (advice-function-member-p #'quiver--queue after-focus-change-function)
    (add-function :after after-focus-change-function #'quiver--queue))
  (add-hook 'delete-frame-functions #'quiver--frame-deleted)
  (add-hook 'kill-emacs-hook #'quiver-clear))

(defun quiver--remove-unused-hooks (buffers)
  "Remove hooks for retired BUFFERS and the last session, as applicable."
  (dolist (buffer buffers)
    (when (and (buffer-live-p buffer)
               (not (cl-some (lambda (entry)
                               (eq buffer (quiver--session-buffer (cdr entry))))
                             quiver--sessions)))
      (with-current-buffer buffer
        (remove-hook 'after-change-functions #'quiver--buffer-changed t)
        (remove-hook 'kill-buffer-hook #'quiver--buffer-deleted t)
        (remove-hook 'change-major-mode-hook #'quiver--buffer-deleted t))))
  (unless quiver--sessions
    (remove-hook 'post-command-hook #'quiver--queue)
    (remove-hook 'window-scroll-functions #'quiver--window-scrolled)
    (remove-hook 'window-size-change-functions #'quiver--queue)
    (remove-hook 'window-configuration-change-hook #'quiver--queue)
    (remove-hook 'window-state-change-functions #'quiver--queue)
    (remove-function after-focus-change-function #'quiver--queue)
    (remove-hook 'delete-frame-functions #'quiver--frame-deleted)
    (remove-hook 'kill-emacs-hook #'quiver-clear)))

(defun quiver--release-session (session)
  "Release SESSION's resources after invalidating registry ownership."
  (quiver--cancel-redraw session)
  (when (timerp (quiver--session-geometry-timer session))
    (cancel-timer (quiver--session-geometry-timer session)))
  (setf (quiver--session-geometry-timer session) nil)
  (quiver--free-range (quiver--session-source session))
  (mapc #'quiver--free-range (quiver--session-targets session))
  (when-let* ((renderer (quiver--session-renderer session)))
    (condition-case err
        (funcall (quiver--renderer-clear renderer))
      (error (message "Quiver renderer cleanup: %s"
                      (error-message-string err))))))

(defun quiver--clear-matching (predicate)
  "Retire matching sessions together, then release only their resources."
  (let (retired retained)
    (dolist (entry quiver--sessions)
      (if (funcall predicate (cdr entry))
          (push (cdr entry) retired)
        (push entry retained)))
    ;; Invalidate every retiring owner before running backend callbacks.
    (setq quiver--sessions (nreverse retained))
    (quiver--remove-unused-hooks
     (delete-dups (mapcar #'quiver--session-buffer retired)))
    (dolist (session retired)
      (quiver--release-session session))))

(defun quiver--clear-session (session)
  "Release SESSION if it still owns its window; ignore retired callbacks."
  (when (quiver--session-owned-p session)
    (quiver--clear-matching (lambda (candidate) (eq candidate session)))))

;;;###autoload
(defun quiver-clear ()
  "Remove all arrow sessions and release their markers and native resources."
  (interactive)
  (quiver--clear-matching (lambda (_) t)))

(defun quiver--session-slot-available-p (window descriptor)
  "Whether WINDOW can acquire DESCRIPTOR without disturbing other sessions.
Only factory-backed independent renderers may coexist."
  (and (not (quiver--session-for-window window))
       (or (null quiver--sessions)
           (and (quiver--renderer-instantiate descriptor)
                (cl-every (lambda (entry)
                            (quiver--session-independent (cdr entry)))
                          quiver--sessions)))))

(defun quiver--draw-session (window source targets &optional replace-all spanning)
  "Attach a drawing session to WINDOW for SOURCE and TARGETS.
When REPLACE-ALL is non-nil, preserve the manual API's replacement
semantics.  Otherwise never displace any existing owner.
Private SPANNING permits same-document placements in other splits."
  (unless (and (window-live-p window) (not (window-minibuffer-p window)))
    (user-error "Choose a live ordinary window"))
  (let* ((buffer (window-buffer window))
         (frame (window-frame window))
         (descriptor (quiver--prepare-renderer frame quiver--directory))
         (instantiate (quiver--renderer-instantiate descriptor))
         source-range target-ranges session ok)
    (unwind-protect
        (progn
          (setq source-range (quiver--make-range source buffer))
          (dolist (range targets)
            (push (quiver--make-range range buffer) target-ranges))
          (unless (or replace-all
                      (quiver--session-slot-available-p window descriptor))
            (user-error "Another drawing session owns the native renderer"))
          (let ((renderer (if instantiate (funcall instantiate frame) descriptor)))
            (unless (and (quiver--renderer-p renderer)
                         (or (not instantiate)
                             (and (not (eq renderer descriptor))
                                  (not (cl-some
                                        (lambda (entry)
                                          (eq renderer
                                              (quiver--session-renderer (cdr entry))))
                                        quiver--sessions)))))
              (error "Renderer factory must return an independent operation set"))
            (when replace-all (quiver-clear))
            (setq session
                  (quiver--session-create :window window :buffer buffer
                                          :source source-range
                                          :targets (nreverse target-ranges)
                                          :renderer renderer
                                          :independent (and instantiate t)
                                          :spanning spanning))
            ;; Register before binding so a partial bind is always released.
            (push (cons window session) quiver--sessions)
            (funcall (quiver--renderer-bind renderer) frame)
            (unless (quiver--session-owned-p session)
              (error "Drawing session retired during native attachment"))
            (quiver--install-hooks buffer)
            (quiver--watch-geometry session)
            (unless (quiver--session-owned-p session)
              (error "Drawing session retired during geometry inspection"))
            (quiver--queue-session session)
            (setq ok t)
            session))
      (unless ok
        (if session
            (quiver--clear-session session)
          (quiver--free-range source-range)
          (mapc #'quiver--free-range target-ranges))))))

;;;###autoload
(defun quiver-draw (window source targets)
  "Draw arrows in WINDOW from SOURCE to TARGETS.
SOURCE is a nonempty half-open (START . END) buffer range; TARGETS is a list
of such ranges, all in WINDOW's buffer.  Numeric positions or markers in that
buffer are accepted.  Ranges track edits via private markers, without changing
buffer text, undo history or point.  A new call replaces all active drawings.
Return the session; use quiver-clear to release it."
  (quiver--draw-session window source targets t))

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
  (let ((session (quiver--session-for-window)))
    (unless (and session (quiver--window-valid-p session))
      (user-error "Mark a source in this window first"))
    (let ((range (quiver--range-at-point)))
      (unless (or (equal range (quiver--range-positions (quiver--session-source session)))
                  (cl-some (lambda (existing) (equal range (quiver--range-positions existing)))
                           (quiver--session-targets session)))
        (setf (quiver--session-targets session)
              (append (quiver--session-targets session)
                      (list (quiver--make-range range (current-buffer))))))
      (quiver--queue-session session))))

;;;###autoload
(defun quiver-renderer-diagnostics ()
  "Report the active renderer's Lisp and native geometry in *Messages*."
  (interactive)
  (let ((session (quiver--current-session)))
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
