;;; quiver.el --- Semantic binding arrows for source buffers -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later
;; URL: https://github.com/vidjuheffex/quiver
;; Keywords: tools, languages
;; Version: 0.6.1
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
  "How to arrange arrows from a definition to its references.
`adaptive' uses compact curves, side-specific lanes and fanned source
anchors.  `obstacle-aware' additionally scores bounded alternative curves
against displayed glyphs, window edges and other arrows.  It is best
effort, not a general path finder.  `classic' retains the original
independent-curve heuristic."
  :type '(choice (const adaptive) (const obstacle-aware) (const classic))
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
(cl-defstruct quiver-document
  "Source document revision and connection captured before a semantic request."
  buffer tick file bounds provider context-function context)

(cl-defstruct quiver-location
  "A half-open integer RANGE in a captured DOCUMENT."
  document range)

(cl-defstruct (quiver--range (:constructor quiver--range-create))
  start end)

(cl-defstruct (quiver--session (:constructor quiver--session-create))
  window buffer source targets renderer automatic calibration last-geometry last-error
  geometry-key geometry-timer status-function timer refreshing independent spanning
  validity-function route-cache)

(cl-defstruct (quiver--placement (:constructor quiver--placement-create))
  "A visible semantic range's window, frame-relative edges and local rectangle."
  window edges rect)

(defvar quiver--sessions nil
  "Alist of ordinary windows and their owned drawing sessions.
Singleton renderer descriptors cannot coexist with other sessions.")
(defvar quiver--native-updates 0)
(defvar quiver--native-skips 0)
(defvar quiver--routing-evaluations 0
  "Number of obstacle-aware candidate scores evaluated in this process.")
(defvar quiver--routing-cache-hits 0
  "Number of reused obstacle-aware route sets in this process.")
(defvar quiver--routing-glyph-probes 0
  "Number of visible glyph sampling probes in this process.")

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

(defun quiver--make-endpoint-range (endpoint buffer spanning)
  "Copy ENDPOINT to markers, permitting qualified endpoints only if SPANNING."
  (if (quiver-location-p endpoint)
      (progn
        (unless spanning (error "Document-qualified endpoint requires spanning"))
        (quiver--make-range (quiver-location-range endpoint)
                           (quiver-document-buffer (quiver-location-document endpoint))))
    (quiver--make-range endpoint buffer)))

(defun quiver--range-buffer (range)
  "Return the live marker buffer of RANGE, if any."
  (when (quiver--range-p range)
    (marker-buffer (quiver--range-start range))))

(defun quiver--session-buffers (session)
  "Return the owner and all endpoint buffers of SESSION."
  (delete-dups
   (delq nil (cons (quiver--session-buffer session)
                   (mapcar #'quiver--range-buffer
                           (cons (quiver--session-source session)
                                 (quiver--session-targets session)))))))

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

(defun quiver--non-text-display-spec-p (spec)
  "Return non-nil if display SPEC renders solely in fringes or margins."
  (cond
   ((vectorp spec)
    (and (> (length spec) 0)
         (cl-every #'quiver--non-text-display-spec-p spec)))
   ((consp spec)
    (when-let* ((len (proper-list-p spec)))
      (cond
       ((eq (car spec) 'disable-eval)
        (and (= len 2)
             (quiver--non-text-display-spec-p (cadr spec))))
       ((memq (car spec) '(left-fringe right-fringe))
        (<= 2 len 3))
       ((and (consp (car spec))
             (eql (proper-list-p (car spec)) 2)
             (eq (caar spec) 'margin)
             (memq (cadar spec) '(left-margin right-margin)))
        (= len 2))
       (t
        (cl-every #'quiver--non-text-display-spec-p spec)))))))

(defun quiver--non-text-posn-string-p (string)
  "Return non-nil if nonempty STRING renders solely in fringes or margins."
  (and (stringp string)
       (> (length string) 0)
       (let ((pos 0)
             (len (length string))
             (ok t))
         (while (and ok (< pos len))
           (if (quiver--non-text-display-spec-p
                (get-text-property pos 'display string))
               (setq pos (or (next-single-property-change pos 'display string)
                             len))
             (setq ok nil)))
         ok)))

(defun quiver--text-posn-object-p (posn)
  "Return non-nil if POSN refers to buffer text rather than an inline object.
Accept strings whose `display' properties render solely in a fringe or
margin, such as `refactor-suggestion-mode' indicators, because Emacs still
reports the buffer glyph's text-area coordinates in POSN."
  (and (null (posn-image posn))
       (let ((object (posn-string posn)))
         (or (null object)
             (and (consp object)
                  (stringp (car object))
                  (integerp (cdr object))
                  (<= 0 (cdr object) (length (car object)))
                  (quiver--non-text-posn-string-p (car object)))))))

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
                 (quiver--text-posn-object-p p)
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

(defun quiver--adaptive-routes (source targets width height limit)
  "Return ordered (TARGET . CURVE) pairs using the original adaptive policy."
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
             when group append
             (cl-mapcar #'cons group
                        (quiver--route-group source group side
                                             width height gap inset)))))

;; Bound expensive work independently of the public arrow limit.  Further
;; references retain their adaptive lanes, and participate as obstacles for
;; the optimized routes.  The grid has at most 32 cells along either axis.
(defconst quiver--routing-optimized-limit 16)
(defconst quiver--routing-samples 16)
(defconst quiver--routing-glyph-budget 512)
(defconst quiver--routing-window-budget 16)
(defconst quiver--routing-obstacle-budget 768)
(defconst quiver--routing-candidates-per-arrow 21)

(cl-defstruct (quiver--route-index (:constructor quiver--route-index-create))
  "Bounded spatial index for rectangles or sampled path segments."
  cell buckets)

(defun quiver--route-index (width height)
  "Make a spatial index for a clip of WIDTH by HEIGHT."
  (quiver--route-index-create
   :cell (max 48.0 (/ (float (max width height)) 31.0))
   :buckets (make-hash-table :test #'equal)))

(defun quiver--route-index-keys (index rect)
  "Return the grid cells of INDEX intersected by RECT."
  (let* ((cell (quiver--route-index-cell index))
         (left (max 0 (min 31 (floor (nth 0 rect) cell))))
         (top (max 0 (min 31 (floor (nth 1 rect) cell))))
         (right (max 0 (min 31 (floor (nth 2 rect) cell))))
         (bottom (max 0 (min 31 (floor (nth 3 rect) cell)))))
    (cl-loop for y from top to bottom append
             (cl-loop for x from left to right collect (cons x y)))))

(defun quiver--route-index-add (index rect value)
  "Index VALUE in every cell of RECT in INDEX."
  (let ((buckets (quiver--route-index-buckets index)))
    (dolist (key (quiver--route-index-keys index rect))
      (push value (gethash key buckets)))))

(defun quiver--route-index-near (index rect)
  "Return unique entries in INDEX's cells intersected by RECT."
  (let ((buckets (quiver--route-index-buckets index))
        (keys (quiver--route-index-keys index rect)))
    ;; Most sampled segments stay within one cell. Avoid allocating a
    ;; deduplication table on that common path.
    (if (null (cdr keys))
        (gethash (car keys) buckets)
      (let ((seen (make-hash-table :test #'eq))
            values)
        (dolist (key keys)
          (dolist (value (gethash key buckets))
            (unless (gethash value seen)
              (puthash value t seen)
              (push value values))))
        values))))

(defun quiver--route-point (curve fraction)
  "Evaluate the cubic CURVE at FRACTION."
  (let* ((u (- 1.0 fraction))
         (a (* u u u))
         (b (* 3.0 u u fraction))
         (c (* 3.0 u fraction fraction))
         (d (* fraction fraction fraction)))
    (cons (+ (* a (aref curve 0)) (* b (aref curve 2))
             (* c (aref curve 4)) (* d (aref curve 6)))
          (+ (* a (aref curve 1)) (* b (aref curve 3))
             (* c (aref curve 5)) (* d (aref curve 7))))))

(defun quiver--route-segments (curve)
  "Approximate CURVE by a fixed, ordered set of line segments."
  (let ((previous (quiver--route-point curve 0.0))
        segments)
    (dotimes (i quiver--routing-samples)
      (let ((next (quiver--route-point
                   curve (/ (float (1+ i)) quiver--routing-samples))))
        (push (vector (car previous) (cdr previous) (car next) (cdr next))
              segments)
        (setq previous next)))
    (nreverse segments)))

(defun quiver--segment-bounds (segment &optional margin)
  "Return SEGMENT's bounding rectangle expanded by MARGIN."
  (let ((m (or margin 0.0))
        (x0 (aref segment 0)) (y0 (aref segment 1))
        (x1 (aref segment 2)) (y1 (aref segment 3)))
    (list (- (min x0 x1) m) (- (min y0 y1) m)
          (+ (max x0 x1) m) (+ (max y0 y1) m))))

(defun quiver--segment-length (segment)
  "Return SEGMENT's Euclidean length."
  (let ((dx (- (aref segment 2) (aref segment 0)))
        (dy (- (aref segment 3) (aref segment 1))))
    (sqrt (+ (* dx dx) (* dy dy)))))

(defun quiver--segment-rect-p (segment rect margin)
  "Whether SEGMENT intersects RECT expanded by MARGIN.
Clip the segment parameter against each axis, including degenerate
horizontal and vertical segments.  Thin glyphs cannot fall between
two sampled endpoints merely because neither endpoint is inside."
  (let ((enter 0.0) (leave 1.0))
    (catch 'outside
      (dotimes (axis 2)
        (let* ((p (aref segment axis))
               (delta (- (aref segment (+ axis 2)) p))
               (low (- (nth axis rect) margin))
               (high (+ (nth (+ axis 2) rect) margin)))
          (if (zerop delta)
              (unless (<= low p high) (throw 'outside nil))
            (let ((a (/ (- low p) (float delta)))
                  (b (/ (- high p) (float delta))))
              (setq enter (max enter (min a b))
                    leave (min leave (max a b)))
              (when (> enter leave) (throw 'outside nil))))))
      t)))

(defun quiver--segment-orientation (segment x y)
  "Signed orientation of point X,Y relative to SEGMENT."
  (- (* (- (aref segment 2) (aref segment 0)) (- y (aref segment 1)))
     (* (- (aref segment 3) (aref segment 1)) (- x (aref segment 0)))))

(defun quiver--segments-cross-p (a b)
  "Whether A and B cross strictly in their interiors.
Shared ends and collinear segments are not crossings; proximity is
measured separately."
  (and (< (* (quiver--segment-orientation a (aref b 0) (aref b 1))
             (quiver--segment-orientation a (aref b 2) (aref b 3))) 0)
       (< (* (quiver--segment-orientation b (aref a 0) (aref a 1))
             (quiver--segment-orientation b (aref a 2) (aref a 3))) 0)))

(defun quiver--segment-distance-squared (x y segment)
  "Squared distance from X,Y to the closest point on SEGMENT."
  (let* ((ax (aref segment 0)) (ay (aref segment 1))
         (dx (- (aref segment 2) ax)) (dy (- (aref segment 3) ay))
         (length (+ (* dx dx) (* dy dy)))
         (fraction (if (zerop length) 0.0
                     (quiver--clamp (/ (+ (* (- x ax) dx) (* (- y ay) dy))
                                       (float length)) 0.0 1.0)))
         (ex (- x (+ ax (* fraction dx))))
         (ey (- y (+ ay (* fraction dy)))))
    (+ (* ex ex) (* ey ey))))

(defun quiver--route-measure (curve source target obstacles paths)
  "Measure CURVE against SOURCE, TARGET, OBSTACLES and prior PATHS.
The indexes hold displayed rectangles and sampled line segments.
Return [endpoint-hits glyph-hits blocked-length crossings near-length
length].  Values approximate the cubic centerline, not its exact native
raster or arrowhead.  Do not penalize its own endpoint glyphs."
  (cl-incf quiver--routing-evaluations)
  (let* ((stroke (/ (quiver--clamp quiver-line-width 0.1 20.0) 2.0))
         (clearance (min stroke (* 0.75 (max 0.5 quiver-arrow-gap))))
         (near (max (* 2.0 stroke) (min 12.0 (max 1.0 quiver-lane-spacing))))
         (near2 (* near near))
         (hits (make-hash-table :test #'eq))
         (endpoint-hits 0) (blocked 0.0) (crossings 0) (near-length 0.0)
         (length 0.0))
    (dolist (segment (quiver--route-segments curve))
      (let ((distance (quiver--segment-length segment))
            (blocked-p nil) (near-p nil))
        (cl-incf length distance)
        (when (or (quiver--segment-rect-p segment source clearance)
                  (quiver--segment-rect-p segment target clearance))
          (cl-incf endpoint-hits))
        (dolist (rect (quiver--route-index-near
                       obstacles (quiver--segment-bounds segment stroke)))
          (unless (or (quiver--rect-overlap-p rect source)
                      (quiver--rect-overlap-p rect target))
            (when (quiver--segment-rect-p segment rect stroke)
              (puthash rect t hits)
              (setq blocked-p t))))
        (when blocked-p (cl-incf blocked distance))
        (let ((x (/ (+ (aref segment 0) (aref segment 2)) 2.0))
              (y (/ (+ (aref segment 1) (aref segment 3)) 2.0)))
          (dolist (other (quiver--route-index-near
                          paths (quiver--segment-bounds segment near)))
            (when (quiver--segments-cross-p segment other)
              (cl-incf crossings))
            (when (< (quiver--segment-distance-squared x y other) near2)
              (setq near-p t))))
        (when near-p (cl-incf near-length distance))))
    (vector endpoint-hits (hash-table-count hits) blocked crossings
            near-length length)))

(defun quiver--route-cost (metrics)
  "Return the soft cost of sampled route METRICS.
Endpoint clearance is compared separately.  Favor unobstructed,
noncrossing paths, and penalize excessive detours."
  (+ (* 4.0 (aref metrics 1)) (* 6.0 (aref metrics 2))
     (* 60.0 (aref metrics 3)) (* 2.0 (aref metrics 4))
     (* 0.2 (aref metrics 5))))

(defun quiver--route-better-p (candidate incumbent)
  "Whether CANDIDATE strictly improves INCUMBENT's sampled metrics."
  (or (< (aref candidate 0) (aref incumbent 0))
      (and (= (aref candidate 0) (aref incumbent 0))
           (< (quiver--route-cost candidate)
              (- (quiver--route-cost incumbent) 0.001)))))

(defun quiver--route-port (rect side gap)
  "Return [x y outward-dx outward-dy] on RECT's SIDE at GAP."
  (let ((x (quiver--rect-mid rect 0)) (y (quiver--rect-mid rect 1)))
    (pcase side
      ('top (vector x (- (nth 1 rect) gap) 0.0 -1.0))
      ('bottom (vector x (+ (nth 3 rect) gap) 0.0 1.0))
      ('left (vector (- (nth 0 rect) gap) y -1.0 0.0))
      ('right (vector (+ (nth 2 rect) gap) y 1.0 0.0)))))

(defun quiver--port-room (port width height inset)
  "Available outward tangent depth for PORT in WIDTH by HEIGHT."
  (let ((x (aref port 0)) (y (aref port 1)))
    (when (and (<= inset x (- width inset))
               (<= inset y (- height inset)))
      (cond ((< (aref port 2) 0) (- x inset))
            ((> (aref port 2) 0) (- width x inset))
            ((< (aref port 3) 0) (- y inset))
            (t (- height y inset))))))

(defun quiver--route-between-ports (a b width height inset)
  "Connect ports A and B with outward controls and inward arrival tangent."
  (let ((aroom (quiver--port-room a width height inset))
        (broom (quiver--port-room b width height inset)))
    (when (and aroom broom (>= aroom 3.0) (>= broom 3.0))
      (let* ((dx (- (aref a 0) (aref b 0)))
             (dy (- (aref a 1) (aref b 1)))
             (desired (quiver--clamp (* 0.27 (sqrt (+ (* dx dx) (* dy dy))))
                                     8.0 70.0))
             (ad (min desired aroom))
             (bd (min desired broom)))
        (quiver--float-vector
         (aref a 0) (aref a 1)
         (+ (aref a 0) (* ad (aref a 2))) (+ (aref a 1) (* ad (aref a 3)))
         (+ (aref b 0) (* bd (aref b 2))) (+ (aref b 1) (* bd (aref b 3)))
         (aref b 0) (aref b 1))))))

(defun quiver--route-candidates (source target width height baseline)
  "Return at most 21 bounded cubic alternatives, BASELINE first.
Same-edge compact/deeper lanes and mixed-edge tangents share the
native single-cubic contract.  Keep the baseline on a score tie."
  (let ((gap (max 0.5 quiver-arrow-gap))
        (inset (+ 0.5 (/ (quiver--clamp quiver-line-width 0.1 20.0) 2.0)))
        (sides '(top bottom left right))
        candidates)
    (dolist (side sides)
      (let ((room (quiver--route-room source target side width height gap inset))
            (a (quiver--route-port source side gap))
            (b (quiver--route-port target side gap)))
        (when (and (>= room 3.0)
                   (quiver--port-room a width height inset)
                   (quiver--port-room b width height inset))
          (let ((desired (quiver--route-bend source target side)))
            (dolist (depth (list (min desired room) (min (+ desired 24.0) room)))
              (push (quiver--adaptive-curve source target side depth 0.5 gap)
                    candidates)))))
      (dolist (arrival sides)
        (unless (eq side arrival)
          (when-let* ((curve (quiver--route-between-ports
                              (quiver--route-port source side gap)
                              (quiver--route-port target arrival gap)
                              width height inset)))
            (push curve candidates)))))
    (delete-dups (cons baseline (nreverse candidates)))))

(defun quiver--index-route (index curve)
  "Add CURVE's sampled path segments to INDEX."
  (dolist (segment (quiver--route-segments curve))
    (quiver--route-index-add index (quiver--segment-bounds segment) segment)))

(defun quiver--obstacle-routes (source targets width height limit obstacles prior)
  "Improve bounded adaptive routes with OBSTACLES and prior curves.
Keep the original arrow selection and ordering, including any routes
beyond the optimization budget.  Geometry and ties are deterministic."
  (let* ((routes (quiver--adaptive-routes source targets width height limit))
         (ordered (sort (copy-sequence routes)
                        (lambda (a b)
                          (let ((ad (quiver--target-distance source (car a)))
                                (bd (quiver--target-distance source (car b))))
                            (if (= ad bd) (quiver--rect-less-p (car a) (car b))
                              (< ad bd))))))
         (count (min (length ordered) quiver--routing-optimized-limit))
         (rect-index (quiver--route-index width height))
         (path-index (quiver--route-index width height))
         (rects (append (cl-subseq obstacles 0 (min (length obstacles)
                                                   quiver--routing-obstacle-budget))
                        (mapcar #'car routes))))
    (dolist (rect (delete-dups rects))
      (quiver--route-index-add rect-index rect rect))
    (dolist (curve prior)
      (quiver--index-route path-index curve))
    (dolist (route (nthcdr count ordered))
      (quiver--index-route path-index (cdr route)))
    (dolist (route (cl-subseq ordered 0 count))
      (let* ((target (car route))
             (best (cdr route))
             (score (quiver--route-measure best source target rect-index path-index)))
        (dolist (candidate (cdr (quiver--route-candidates
                                 source target width height best)))
          (let ((metrics (quiver--route-measure
                          candidate source target rect-index path-index)))
            (when (quiver--route-better-p metrics score)
              (setq best candidate score metrics))))
        (setcdr route best)
        (quiver--index-route path-index best)))
    (mapcar #'cdr routes)))

(defun quiver--route-curves (source targets width height limit &optional obstacles prior)
  "Arrange up to LIMIT visible connections inside WIDTH by HEIGHT.
OBSTACLES and PRIOR curves are used only by obstacle-aware routing.
The legacy classic and adaptive modes retain their original geometry."
  (when (and source (> limit 0) (>= width 3) (>= height 3))
    (pcase quiver-routing
      ('classic
       (let (result)
         (dolist (target targets)
           (when (< (length result) limit)
             (when-let* ((curve (quiver--curve source target width height (length result))))
               (push curve result))))
         (nreverse result)))
      ('obstacle-aware
       (quiver--obstacle-routes source targets width height limit obstacles prior))
      (_ (mapcar #'cdr (quiver--adaptive-routes source targets width height limit))))))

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
  "Return endpoint-document text clips in SESSION's frame, owner first.
The order is deterministic.  Never select windows, open files or
search other frames or minibuffers."
  (let ((owner (quiver--session-window session))
        (buffers (quiver--session-buffers session)))
    (cl-loop for window in (window-list (window-frame owner) 'never owner)
             when (and (window-live-p window)
                       (not (window-minibuffer-p window))
                       (memq (window-buffer window) buffers))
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

(defun quiver--clip-obstacle (rect edges)
  "Intersect frame-relative RECT with EDGES and return clip-local coordinates."
  (let ((left (max (nth 0 rect) (nth 0 edges)))
        (top (max (nth 1 rect) (nth 1 edges)))
        (right (min (nth 2 rect) (nth 2 edges)))
        (bottom (min (nth 3 rect) (nth 3 edges))))
    (when (and (< left right) (< top bottom))
      (list (- left (nth 0 edges)) (- top (nth 1 edges))
            (- right (nth 0 edges)) (- bottom (nth 1 edges))))))

(defun quiver--window-obstacles (window edges quota)
  "Sample real displayed glyphs in WINDOW within EDGES, using QUOTA probes.
Include the strips between the window's full and text edges as soft
obstacles.  Dense buffers are deterministically subsampled; do not
invent glyph extents for characters without a real displayed position."
  (let* ((text (window-inside-pixel-edges window))
         (outer (window-pixel-edges window))
         (x (nth 0 text)) (y (nth 1 text))
         (width (quiver--edge-width text))
         (height (quiver--edge-height text))
         (strips (list
                  (list (nth 0 outer) (nth 1 outer) x (nth 3 outer))
                  (list (nth 2 text) (nth 1 outer) (nth 2 outer) (nth 3 outer))
                  (list x (nth 1 outer) (nth 2 text) y)
                  (list x (nth 3 text) (nth 2 text) (nth 3 outer))))
         (rects (delq nil (mapcar (lambda (rect) (quiver--clip-obstacle rect edges))
                                  strips))))
    (when (and (> quota 0) (> width 0) (> height 0)
               (quiver--rect-overlap-p text edges))
      (with-current-buffer (window-buffer window)
        (let* ((start (max (point-min) (window-start window)))
               (end (min (point-max) (or (window-end window) start)))
               (stride (max 1 (ceiling (max 0 (- end start)) quota))))
          (cl-loop for position from start below end by stride
                   repeat quota do
                   (cl-incf quiver--routing-glyph-probes)
                   (unless (memq (char-after position) '(32 9 10 13))
                     (when-let* ((glyph (quiver--glyph position window)))
                       (let* ((gx (nth 0 glyph)) (gy (nth 1 glyph))
                              (rect (list (+ x (max 0 gx)) (+ y (max 0 gy))
                                          (+ x (min width (+ gx (nth 2 glyph))))
                                          (+ y (min height (+ gy (nth 3 glyph)))))))
                         (when-let* ((clipped (quiver--clip-obstacle rect edges)))
                           (push clipped rects)))))))))
    (nreverse rects)))

(defun quiver--routing-obstacles (session edges)
  "Collect a bounded sample of actual text and window chrome in SESSION's clip.
Consider ordinary windows in the same frame, including unrelated panes
between endpoints.  Never select windows or inspect another frame.
Non-graphical or unavailable display geometry provides no text obstacles."
  (let* ((owner (quiver--session-window session))
         (frame (window-frame owner)))
    (when (display-graphic-p frame)
      (let* ((windows
              (cl-loop for window in (window-list frame 'never owner)
                       when (and (window-live-p window)
                                 (not (window-minibuffer-p window))
                                 (quiver--rect-overlap-p (window-pixel-edges window) edges))
                       collect window into result
                       when (>= (length result) quiver--routing-window-budget)
                       return result
                       finally return result))
             (quota (if windows (floor quiver--routing-glyph-budget (length windows)) 0))
             (rects (cl-loop for window in windows append
                             (condition-case nil
                                 (quiver--window-obstacles window edges quota)
                               (error nil)))))
        (setq rects (delete-dups rects))
        (cl-subseq rects 0 (min (length rects) quiver--routing-obstacle-budget))))))

(defun quiver--route-in-session (session source targets edges limit &optional prior)
  "Route SESSION's endpoints in EDGES with LIMIT, avoiding PRIOR curves.
For obstacle-aware routing retain only two measured input sets, enough
for the local and expanded clips.  Re-measure displayed glyphs before
reusing a route rather than trusting incomplete viewport invalidation."
  (let ((width (quiver--edge-width edges)) (height (quiver--edge-height edges)))
    (if (not (eq quiver-routing 'obstacle-aware))
        (quiver--route-curves source targets width height limit)
      (when (and source targets (> limit 0) (>= width 3) (>= height 3))
        (let* ((obstacles (quiver--routing-obstacles session edges))
               (key (list source targets edges limit prior obstacles
                          quiver-line-width quiver-arrow-gap quiver-lane-spacing))
               (cache (quiver--session-route-cache session))
               (entry (assoc key cache)))
          (if entry
              (progn
                (cl-incf quiver--routing-cache-hits)
                (setf (quiver--session-route-cache session)
                      (cons entry (delq entry cache)))
                (cdr entry))
            (let ((curves (quiver--route-curves source targets width height limit
                                                obstacles prior)))
              (setf (quiver--session-route-cache session)
                    (cons (cons key curves) (when cache (list (car cache)))))
              curves)))))))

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
                   (quiver--route-in-session
                    session source
                    (quiver--visible-target-rects
                     (quiver--session-targets session) window width height)
                    edges limit)))))
    (list :clip (quiver--edges-to-clip edges) :curves curves :source source)))

(defun quiver--spanning-geometry (session limit)
  "Compute endpoint geometry for SESSION across ordinary splits.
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
            (quiver--route-in-session session local-source
                                      (mapcar #'quiver--placement-rect local)
                                      local-edges limit))
           (remaining (- limit (length local-curves)))
           (edges local-edges)
           (curves local-curves))
      (when (and remote (> remaining 0))
        (let* ((expanded (quiver--bounding-edges
                          (cons local-edges (mapcar #'quiver--placement-edges remote))))
               (translated-local
                (mapcar (lambda (curve)
                          (quiver--curve-in-clip curve local-edges expanded))
                        local-curves))
               (spanning (quiver--route-in-session
                          session (quiver--placement-in-clip source expanded)
                          (mapcar (lambda (target)
                                    (quiver--placement-in-clip target expanded))
                                  remote)
                          expanded remaining translated-local)))
          (when spanning
            (setq edges expanded
                  curves (append translated-local spanning)))))
      (list :clip (quiver--edges-to-clip edges) :curves curves
            :source (quiver--placement-in-clip source edges)))))

(defun quiver--session-geometry (session)
  "Compute SESSION's geometry without touching renderer resources."
  (unless (eq quiver-routing 'obstacle-aware)
    (setf (quiver--session-route-cache session) nil))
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

(defun quiver--sync-native-focus-policy (session)
  "Apply SESSION's automatic frame focus policy to its renderer.
Return non-nil if the native policy changed.  Manual drawings and the
default selected-frame scope keep their original focus policy."
  (when-let* ((renderer (quiver--session-renderer session))
              (setter (quiver--renderer-focus-policy renderer)))
    (funcall setter (and (quiver--session-automatic session)
                         (quiver--multi-frame-p) t))))

(defun quiver--paint (clip curves style flip-y &optional session)
  "Paint CURVES within CLIP using STYLE and FLIP-Y for SESSION.
Count whether the native layer changed."
  (let ((session (or session (quiver--current-session))))
    (when (quiver--session-owned-p session)
      (quiver--sync-native-focus-policy session)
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

(defun quiver--x11-active-window-id (frame)
  "Return the WM's active top-level client XID on FRAME's display."
  (when (and (eq (window-system frame) 'x)
             (fboundp 'x-window-property))
    (condition-case nil
        (quiver--x11-window-number
         (x-window-property "_NET_ACTIVE_WINDOW" frame "WINDOW" 0 nil t))
      (error nil))))

(defun quiver--x11-active-client-p (frame)
  "Whether the X11 window manager still identifies FRAME as active.
Temporary input grabs can produce focus-out without changing the active
client.  Missing or invalid WM information does not override focus loss."
  (and (eq (window-system frame) 'x)
       (not (frame-parent frame))
       (condition-case nil
           (let ((outer (quiver--x11-window-number
                         (frame-parameter frame 'outer-window-id)))
                 (active (quiver--x11-active-window-id frame)))
             (and outer active (= outer active)))
         (error nil))))

(defun quiver--frame-active-p (frame)
  "Whether FRAME is visible and has focus or unknown focus.
On X11, the WM's active client can corroborate focus during a grab."
  (and (frame-live-p frame)
       (or (not (display-graphic-p frame))
           (and (eq (frame-visible-p frame) t)
                (or (frame-focus-state frame)
                    (quiver--x11-active-client-p frame))))))

(defcustom quiver-frame-scope 'selected
  "Choose which top-level frames receive automatic annotations.
The default, `selected', preserves selected-frame behavior.
With `visible', annotate visible ordinary graphical frames sharing
the selected frame's graphical terminal.  Focus in any visible Emacs
frame on that terminal keeps the group active.  Independent graphical
terminals/displays and text terminals are not pooled; a selected text
terminal retains selected-frame behavior.  Hidden, iconified, child
and minibuffer-only frames cannot own automatic drawings in this mode.
Connections remain frame-local.  Manual drawings are unaffected.
Set this policy globally."
  :type '(choice (const :tag "Selected frame" selected)
                 (const :tag "Visible frames on selected graphical terminal" visible))
  :group 'quiver)

(defcustom quiver-window-scope 'selected
  "Choose which windows receive automatic semantic annotations.
The default, selected, follows each eligible frame's selected window.
The visible choice follows each managed ordinary window in eligible
frames, using its own point.  GUI hover remains selected-window-only.
With selected frame scope, minibuffer activation suspends annotations
as before; with visible frame scope, suspend only the originating
frame and minibuffer host.  Known application focus loss suspends
the entire eligible group.  Manual drawings are unaffected.
This is a global policy."
  :type '(choice (const :tag "Selected window in each eligible frame" selected)
                 (const :tag "Visible windows in eligible frames" visible))
  :group 'quiver)

(defvar quiver--frame-admission :uncached
  "Dynamic frame admission snapshot used only while gathering queries.")

(defvar quiver--frame-focus-admission nil
  "Last confirmed graphical group and its pending focus-loss deadline.
A three-element list (GROUP-KEY OWNERS DEADLINE), or nil.
This state belongs to the one shared focus observer, never to a frame.")

(defconst quiver--frame-focus-confirmation-delay 0.2
  "Seconds of continuously uncorroborated focus loss before retiring owners.")

(defun quiver--multi-frame-p ()
  "Whether the selected graphical terminal uses independent frame scope."
  (and (eq quiver-frame-scope 'visible)
       (display-graphic-p (selected-frame))))

(defun quiver--frame-group ()
  "Return frames on the selected graphical terminal, selected first.
Hidden frames remain in the group for visibility observation.  Child
and minibuffer-only frames can witness application focus but cannot
own an automatic drawing.  Do not pool different displays or terminals."
  (let ((selected (selected-frame)))
    (if (not (quiver--multi-frame-p))
        (list selected)
      (let ((terminal (frame-terminal selected))
            (backend (window-system selected)))
        (cons selected
              (cl-remove-if-not
               (lambda (frame)
                 (and (not (eq frame selected)) (frame-live-p frame)
                      (eq (frame-terminal frame) terminal)
                      (eq (window-system frame) backend)))
               (frame-list)))))))

(defun quiver--win32-group-presentation-p (group)
  "Whether a live application-focus worker corroborates GROUP's focus.
Version 2 workers independently check the actual foreground process and
report both mapping and unmapping.  A mapped current drawing is positive
evidence during the gap between Emacs focus-out and focus-in events.
A dead, failed, pending, or foreground-window-only worker is not evidence."
  (and group (eq (window-system (car group)) 'w32)
       (cl-some
        (lambda (entry)
          (let* ((window (car entry))
                 (session (cdr entry))
                 (renderer (quiver--session-renderer session)))
            (when (and (window-live-p window)
                       (memq (window-frame window) group)
                       (quiver--session-automatic session)
                       renderer
                       (eq (quiver--renderer-name renderer) 'w32)
                       (quiver--renderer-inspect renderer))
              (let ((info (ignore-errors
                            (funcall (quiver--renderer-inspect renderer)))))
                (and (plist-get info :bound)
                     (not (plist-get info :failure))
                     (eql (plist-get info :protocol) 2)
                     (plist-get info :application-focus)
                     (eq (plist-get info :status) 'drawn)
                     (plist-get info :mapped))))))
        quiver--sessions)))

(defun quiver--frame-group-focus (group)
  "Return active, external or uncertain for GROUP's current focus.
Emacs focus events are asynchronous.  Use a single EWMH observation or
the native Windows presentation guard as corroboration where available.
Only a valid external X11 active client is an explicit negative witness;
an interval with no Emacs focus-in event is otherwise uncertain."
  (let* ((visible (cl-remove-if-not
                   (lambda (frame)
                     (and (frame-live-p frame) (eq (frame-visible-p frame) t)))
                   group))
         (selected (car group))
         (focused (cl-some (lambda (frame) (eq (frame-focus-state frame) t))
                           visible)))
    (cond
     (focused 'active)
     ((quiver--win32-group-presentation-p visible) 'active)
     (t
      (let ((active (and visible (quiver--x11-active-window-id selected))))
        (cond
         (active
          (if (cl-some
               (lambda (frame)
                 (and (not (frame-parent frame))
                      (equal active
                             (quiver--x11-window-number
                              (frame-parameter frame 'outer-window-id)))))
               visible)
              'active
            'external))
         ((and (memq selected visible)
               (eq (frame-focus-state selected) 'unknown))
          'active)
         (t 'uncertain)))))))

(defun quiver--frame-group-active-p (group)
  "Whether GROUP currently has positive application focus evidence."
  (eq (quiver--frame-group-focus group) 'active))

(defun quiver--frame-focus-confirming-p ()
  "Whether the shared observer is confirming a possible focus-out gap."
  (and (quiver--multi-frame-p)
       (nth 2 quiver--frame-focus-admission)
       (< (float-time) (nth 2 quiver--frame-focus-admission))))

(defun quiver--settle-frame-focus (group eligible focus)
  "Return stable owners in GROUP from ELIGIBLE and observed FOCUS.
On a transient absence of focus evidence retain only previously admitted
owners.  Hidden/deleted frames and minibuffer exclusions still take effect
immediately.  The existing half-second watch confirms persistent loss;
there is no per-frame timer or delayed native repaint."
  (let* ((frame (car group))
         (key (list (frame-terminal frame) (window-system frame)))
         (previous quiver--frame-focus-admission))
    (cond
     ((eq focus 'active)
      (setq quiver--frame-focus-admission (list key eligible nil))
      eligible)
     ((or (eq focus 'external)
          (not (equal key (car previous))))
      (setq quiver--frame-focus-admission nil)
      nil)
     ((cadr previous)
      ;; Once the deadline expires, do not start another grace period
      ;; until a positive focus observation has reset this state.
      (unless (nth 2 previous)
        (setf (nth 2 previous)
              (+ (float-time) quiver--frame-focus-confirmation-delay)))
      (when (quiver--frame-focus-confirming-p)
        (cl-remove-if-not (lambda (owner) (memq owner (cadr previous)))
                          eligible))))))

(defun quiver--minibuffer-blocked-frames ()
  "Return frames suspended by the currently active minibuffer.
A shared minibuffer belongs to its host, but also suspends the ordinary
frame from which the prompt was invoked."
  (when-let* ((mini (active-minibuffer-window)))
    (let ((origin (minibuffer-selected-window)))
      (delete-dups
       (delq nil (list (window-frame mini)
                       (and (window-live-p origin) (window-frame origin))))))))

(defun quiver--compute-admitted-frames (&optional group settle)
  "Compute currently admitted automatic frame owners from GROUP.
With SETTLE, preserve existing owners through a short unconfirmed focus
transition.  Raw admission without SETTLE is useful for diagnostics.
Selected scope retains the original focus and minibuffer policy."
  (if (not (quiver--multi-frame-p))
      (progn
        (when settle (setq quiver--frame-focus-admission nil))
        (when (and (not (active-minibuffer-window))
                   (quiver--frame-active-p (selected-frame)))
          (list (selected-frame))))
    (let* ((frames (or group (quiver--frame-group)))
           (blocked (quiver--minibuffer-blocked-frames))
           (eligible
            (cl-remove-if-not
             (lambda (frame)
               (and (frame-live-p frame)
                    (eq (frame-visible-p frame) t)
                    (not (frame-parent frame))
                    (not (eq (frame-parameter frame 'minibuffer) 'only))
                    (not (memq frame blocked))))
             frames))
           (focus (quiver--frame-group-focus frames)))
      (if settle
          (quiver--settle-frame-focus frames eligible focus)
        (when (eq focus 'active) eligible)))))

(defun quiver--admitted-frames ()
  "Return automatic frame owners without changing frame selection."
  (if (eq quiver--frame-admission :uncached)
      (quiver--compute-admitted-frames nil t)
    quiver--frame-admission))

(defun quiver--semantic-window-p (window)
  "Whether WINDOW is eligible for automatic annotations under current scope."
  (and (window-live-p window)
       (not (window-minibuffer-p window))
       (let ((frame (window-frame window)))
         (and (memq frame (quiver--admitted-frames))
              (or (eq quiver-window-scope 'visible)
                  (eq window (frame-selected-window frame)))))))

(defun quiver--session-ready-p (session)
  "Check SESSION before drawing, hiding or releasing it if necessary.
Manual sessions remain pinned to their window even when another split is
selected.  Automatic sessions must still belong to the current scope."
  (when (quiver--session-owned-p session)
    (cond
     ((or (not (quiver--window-valid-p session))
          (let ((validate (quiver--session-validity-function session)))
            (and validate (not (funcall validate)))))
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
  "Queue only sessions whose owner or endpoints use the edited buffer."
  (dolist (entry quiver--sessions)
    (let ((session (cdr entry)))
      (when (memq (current-buffer) (quiver--session-buffers session))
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
                     (memq (window-buffer window)
                           (quiver--session-buffers session))))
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
     (lambda (session) (memq buffer (quiver--session-buffers session))))))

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
                               (memq buffer (quiver--session-buffers (cdr entry))))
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
     (delete-dups (apply #'append (mapcar #'quiver--session-buffers retired))))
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
Private SPANNING permits document-qualified placements in other splits."
  (unless (and (window-live-p window) (not (window-minibuffer-p window)))
    (user-error "Choose a live ordinary window"))
  (let* ((buffer (window-buffer window))
         (frame (window-frame window))
         (descriptor (quiver--prepare-renderer frame quiver--directory))
         (instantiate (quiver--renderer-instantiate descriptor))
         source-range target-ranges session ok)
    (unwind-protect
        (progn
          (setq source-range (quiver--make-endpoint-range source buffer spanning))
          (dolist (range targets)
            (push (quiver--make-endpoint-range range buffer spanning) target-ranges))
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
            (mapc #'quiver--install-hooks (quiver--session-buffers session))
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

(declare-function quiver--automatic-render-error "quiver-mode" ())

;;;###autoload
(defun quiver-renderer-diagnostics ()
  "Report renderer geometry or the selected window's automatic rendering error."
  (interactive)
  ;; Check for failed attachment before falling back to another window's session.
  (when-let* (((not (quiver--session-for-window)))
              ((fboundp 'quiver--automatic-render-error))
              (failure (quiver--automatic-render-error)))
    (user-error "No active arrow session in this window: %s"
                (error-message-string failure)))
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
