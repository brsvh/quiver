;;; quiver-mode.el --- Semantic binding arrows -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later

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
;; Provider-independent semantic annotation controller.
;;; Code:
(require 'quiver)

(defcustom quiver-backend 'auto
  "Automatic semantic annotation backend.
`auto' attempts native arrows and falls back to highlights.
`highlight' never attempts native rendering."
  :type '(choice (const auto) (const highlight))
  :group 'quiver)

(defcustom quiver-connection-scope 'window
  "Choose where automatic semantic arrows may connect.
The default, `window', confines endpoints to the activation window.
With `frame', resolve endpoints in visible ordinary windows in the
activation window's frame, including compatible open source documents.
This is independent of `quiver-window-scope', which chooses activation.
When several controllers in a frame describe the same qualified
binding, prefer that frame's selected window, then frame window order.
Other controllers retain their local highlights.
Never open files or connect across top-level frames.
Set globally.  Manual `quiver-draw' remains window-local."
  :type '(choice (const :tag "Within one window" window)
                 (const :tag "Across visible documents in a frame" frame))
  :group 'quiver)

(defcustom quiver-idle-delay 0.2
  "Seconds of idle time before requesting semantic relationships."
  :type 'number
  :group 'quiver)

(defcustom quiver-activation 'point
  "Choose what activates semantic binding annotations.
`point' follows the editing cursor, `hover' follows the mouse pointer,
and `both' follows point after commands and the pointer after mouse motion.
Hover is restricted to the selected ordinary window; on text terminals
all three choices follow point.  May be set buffer-locally."
  :type '(choice (const point) (const hover) (const both))
  :group 'quiver)

(defcustom quiver-hover-delay 0.15
  "Seconds a mouse hit must remain at the same glyph before an uncached query.
Unlike `quiver-idle-delay', this is elapsed time, not keyboard idle time."
  :type 'number
  :group 'quiver)

(defcustom quiver-hover-poll-interval 0.1
  "Seconds between passive mouse samples, with a minimum of 0.05.
Sampling runs only in a focused, selected, GUI Quiver buffer with hover
enabled.  Point-only mode and terminals never start the polling timer."
  :type 'number
  :group 'quiver)

(defcustom quiver-highlight-references t
  "Whether to highlight occurrences alongside native arrows.
When native rendering is unavailable, highlights are always displayed."
  :type 'boolean
  :group 'quiver)

(defcustom quiver-cache-size 32
  "Maximum number of successful binding results retained per buffer.
Zero disables reuse of previous bindings.  The active result is still
reused while point stays on one of its occurrences."
  :type 'natnum
  :group 'quiver)

(defcustom quiver-cache-ttl 15.0
  "Maximum age in seconds for reusing a previously inspected binding.
Expiration is measured from the original response, not the last cache hit.
Zero disables the cache.  Active annotations are not polled for expiry."
  :type 'number
  :group 'quiver)

(defface quiver-definition
  '((t :inherit font-lock-function-name-face))
  "Face for the definition of the active binding."
  :group 'quiver)

(defface quiver-reference
  '((t :inherit highlight))
  "Face for occurrences of the active binding."
  :group 'quiver)

(cl-defstruct quiver-query
  "Immutable snapshot passed to a semantic provider.
Positions are Emacs buffer positions, not LSP coordinates."
  buffer window position tick provider context-function context file bounds generation activation
  document-scope)

(cl-defstruct quiver-result
  "Semantic result using half-open integer ranges or qualified locations.
Cons ranges denote the query buffer; a `quiver-location' denotes a
captured document.  DEFINITION may be nil.  Never guess ambiguous bindings.
UNCACHEABLE requests transient display only (for example a partial response)."
  definition references uncacheable)

(defvar-local quiver-provider-function nil
  "Function of (QUERY DELIVER) supplying binding information.
Call DELIVER once, with a `quiver-result' or nil (no binding).
May deliver synchronously or asynchronously.  Return nil or a zero-argument
cancellation function.  Delivery after cancellation is safe and ignored.
The provider must not change the source buffer.  Results must refer to the
snapshot's buffer and tick.  For another document use a qualified location
with a `quiver-document-snapshot' captured before dispatch; the provider
and live connection must match.  Deliver on the Emacs main thread.")

(defvar-local quiver-provider-context-function nil
  "Optional zero-argument function returning a stable, eq-comparable token.
Called in the query buffer; must be cheap and must not change point or send
requests.  A changed token invalidates active and cached results.  Providers
can use it to identify a connection or a semantic revision.")

(defvar-local quiver--provider-document-aware nil
  "Non-nil for providers whose request coverage depends on connection scope.")

(defvar-local quiver-mode nil)
(cl-defstruct quiver--controller
  query timer cancel completed result overlays renderer render-error started-at
  native-ready retry-timer retry-delay)

;; Each controller owns the query, timers, highlights and eventual native
;; session of one window.  Window scope is independent of provider identity
;; and the buffer-local document cache.
(defvar quiver--controllers nil
  "Alist of live window identities and their semantic controllers.")
(defvar quiver--managed-buffers nil)
(defvar quiver--observe-timer nil)
(defvar quiver--focus-watch-timer nil)
(defvar quiver--focus-watch-state nil)
(defvar quiver--hover-timer nil)
(defvar quiver--hover-interval nil)
(defvar quiver--hover-owner nil)
(defvar quiver--hover-source nil)
(defvar quiver--hover-last-sample nil)

;; A conservative generation protects against edits in other managed files
;; and saves of any visited file, without performing project discovery on
;; every keystroke.  Other changes outside Emacs are bounded by the cache TTL.
(defvar quiver--workspace-generation 0)
(cl-defstruct quiver--cache-entry result created-at)
(defvar-local quiver--cache-query nil)
(defvar-local quiver--cache nil)
(defvar-local quiver--cache-hits 0)
(defvar-local quiver--cache-misses 0)
(defvar-local quiver--requests 0)
(defvar-local quiver--last-request-ms nil)

(defun quiver--hover-enabled-p (window)
  "Whether the current buffer wants GUI pointer input in WINDOW."
  (and (memq quiver-activation '(hover both))
       (display-graphic-p (window-frame window))))

(defun quiver--hover-reset-input ()
  "Forget pointer ownership without changing point or selection."
  (setq quiver--hover-owner nil
        quiver--hover-source nil
        quiver--hover-last-sample nil))

(defun quiver--hover-stop ()
  "Release the passive sampling timer and all pointer state."
  (when (timerp quiver--hover-timer)
    (cancel-timer quiver--hover-timer))
  (setq quiver--hover-timer nil quiver--hover-interval nil)
  (quiver--hover-reset-input))

(defun quiver--mouse-sample ()
  "Read frame-relative mouse coordinates without consuming mouse events."
  (condition-case nil (mouse-pixel-position) (error nil)))

(defun quiver--hover-hit (window posn)
  "Return the actual buffer character under POSN in WINDOW, or nil.
Reject nontext areas, display strings/images, whitespace, invisible text
and virtual space rather than querying the nearest insertion point."
  (when (and posn (eq (posn-window posn) window)
             (null (posn-area posn)) (null (posn-object posn)))
    (let ((position (posn-point posn))
          (offset (posn-object-x-y posn))
          (size (posn-object-width-height posn)))
      (when (and (integerp position)
                 (consp offset) (consp size)
                 (numberp (car offset)) (numberp (cdr offset))
                 (numberp (car size)) (numberp (cdr size))
                 (<= 0 (car offset)) (< (car offset) (car size))
                 (<= 0 (cdr offset)) (< (cdr offset) (cdr size)))
        (with-current-buffer (window-buffer window)
          (when (and (<= (point-min) position)
                     (< position (point-max))
                     (not (invisible-p position))
                     (not (= (char-syntax (char-after position)) 32)))
            position))))))

(defun quiver--hover-position (window sample)
  "Resolve a frame-relative mouse SAMPLE to visible text in WINDOW.
Use frame coordinates directly so header lines, fringes and margins
are interpreted by Emacs's own hit tester, not manual arithmetic."
  (let ((frame (window-frame window)))
    (when (and (consp sample) (eq (car sample) frame)
               (consp (cdr sample))
               (natnump (cadr sample)) (natnump (cddr sample))
               (frame-pointer-visible-p frame))
      (condition-case nil
          (let ((mouse-prefer-closest-glyph nil))
            (quiver--hover-hit
             window (posn-at-x-y (cadr sample) (cddr sample) frame)))
        (error nil)))))

(defun quiver--pointer-window-p (window)
  "Whether WINDOW may own the one passive GUI pointer sampler."
  (and (eq window (selected-window))
       (or (not (quiver--multi-frame-p))
           (quiver--frame-active-p (window-frame window)))))

(defun quiver--input-target (window)
  "Return (ACTIVATION . POSITION) for the given ordinary WINDOW.
Mouse coordinates are sampled again when validating an async response.
This never moves point, selects a window, or installs mouse bindings."
  (cond
   ((not (quiver--hover-enabled-p window))
    (cons 'point (window-point window)))
   ;; Pointer ownership remains selected-window-only.  Do not mutate
   ;; shared hover state while examining another window's editing point.
   ((not (quiver--pointer-window-p window))
    (when (eq quiver-activation 'both)
      (cons 'point (window-point window))))
   ;; Do not compete with mouse drags or another package's tracking loop.
   (track-mouse nil)
   (t
    (let ((owner (list window (window-buffer window) quiver-activation))
          (sample (quiver--mouse-sample)))
      (cond
       ((not (equal owner quiver--hover-owner))
        (setq quiver--hover-owner owner
              quiver--hover-source (if (eq quiver-activation 'hover) 'hover 'point)))
       ((and (eq quiver-activation 'both)
             (not (equal sample quiver--hover-last-sample)))
        (setq quiver--hover-source 'hover)))
      (setq quiver--hover-last-sample sample)
      (if (eq quiver--hover-source 'point)
          (cons 'point (window-point window))
        (when-let* ((position (quiver--hover-position window sample)))
          (cons 'hover position)))))))

(defun quiver--hover-tick ()
  "Observe passive pointer movement, without interfering with active input."
  (when (and quiver--hover-timer (not track-mouse) (not (input-pending-p)))
    (quiver--observe)))

(defun quiver--hover-sync ()
  "Run mouse polling only while the selected window actually needs it."
  (let ((window (selected-window))
        (interval (max 0.05 quiver-hover-poll-interval)))
    (if (and quiver--managed-buffers
             (quiver--semantic-window-p window)
             (quiver--pointer-window-p window)
             (with-current-buffer (window-buffer window)
               (and quiver-mode (functionp quiver-provider-function)
                    (quiver--hover-enabled-p window))))
        (unless (and (timerp quiver--hover-timer)
                     (equal interval quiver--hover-interval))
          (quiver--hover-stop)
          (setq quiver--hover-interval interval
                quiver--hover-timer
                (run-at-time interval interval #'quiver--hover-tick)))
      (quiver--hover-stop))))

(defun quiver--post-command ()
  "In combined mode let commands restore point ownership, then observe."
  (when (and (eq quiver-activation 'both)
             (eq (current-buffer) (window-buffer (selected-window))))
    (quiver--hover-reset-input))
  (quiver--observe))

(defun quiver--frame-annotation-windows (frame)
  "Return ordinary windows in FRAME under the current window scope.
Use FRAME's own selection, without selecting it."
  (let ((window (frame-selected-window frame)))
    (when (and (window-live-p window) (not (window-minibuffer-p window)))
      (if (eq quiver-window-scope 'visible)
          (window-list frame 'never window)
        (list window)))))

(defun quiver--annotation-windows ()
  "Return admitted ordinary windows, each frame's selected window first."
  (cl-loop for frame in (quiver--admitted-frames)
           append (quiver--frame-annotation-windows frame)))

(defun quiver--controller-for-window (&optional window)
  "Return WINDOW's controller, defaulting to the selected window."
  (cdr (assq (or window (selected-window)) quiver--controllers)))

(defun quiver--automatic-render-error ()
  "Return the selected window's automatic rendering error, if any."
  (when-let* ((state (quiver--controller-for-window)))
    (quiver--controller-render-error state)))

(defun quiver--controller-owned-p (state)
  "Whether STATE still owns its original window's registry entry."
  (and state
       (eq state (quiver--controller-for-window
                  (quiver-query-window (quiver--controller-query state))))))

(defun quiver--snapshot (&optional window)
  "Capture WINDOW's eligible document and activation state.
Default to the selected window; never select a window to inspect it."
  (let ((window (or window (selected-window))))
    (when (quiver--semantic-window-p window)
      (with-current-buffer (window-buffer window)
        (when (and quiver-mode (functionp quiver-provider-function))
          (condition-case err
              (when-let* ((target (quiver--input-target window)))
                (make-quiver-query
                 :buffer (current-buffer) :window window :position (cdr target)
                 :activation (car target)
                 :tick (buffer-chars-modified-tick) :provider quiver-provider-function
                 :context-function quiver-provider-context-function
                 :context (when quiver-provider-context-function
                            (funcall quiver-provider-context-function))
                 :file buffer-file-name :bounds (cons (point-min) (point-max))
                 :generation quiver--workspace-generation
                 :document-scope (and quiver--provider-document-aware
                                      (eq quiver-connection-scope 'frame))))
            (error
             (message "Quiver provider context: %s" (error-message-string err))
             nil)))))))

(defun quiver--same-document-p (a b)
  "Whether A and B describe the same semantic document snapshot."
  (and a b
       (eq (quiver-query-buffer a) (quiver-query-buffer b))
       (equal (quiver-query-tick a) (quiver-query-tick b))
       (eq (quiver-query-provider a) (quiver-query-provider b))
       (eq (quiver-query-context-function a) (quiver-query-context-function b))
       (eq (quiver-query-context a) (quiver-query-context b))
       (equal (quiver-query-file a) (quiver-query-file b))
       (equal (quiver-query-bounds a) (quiver-query-bounds b))
       (equal (quiver-query-generation a) (quiver-query-generation b))
       (eq (quiver-query-document-scope a) (quiver-query-document-scope b))))

(defun quiver--same-context-p (a b)
  "Return non-nil if queries A and B share document and window identity."
  (and (quiver--same-document-p a b)
       (eq (quiver-query-window a) (quiver-query-window b))))

(defun quiver-document-snapshot (&optional buffer)
  "Capture BUFFER's ordinary source document and live connection.
Return nil for indirect, remote or unconnected buffers.  Capture before
dispatch; never reconstruct a target's old revision after the response."
  (let ((buffer (or buffer (current-buffer))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (condition-case nil
            (when (and quiver-mode buffer-file-name
                       (not (buffer-base-buffer))
                       (not (file-remote-p buffer-file-name))
                       (functionp quiver-provider-function)
                       (functionp quiver-provider-context-function))
              (when-let* ((context (funcall quiver-provider-context-function)))
                (make-quiver-document
                 :buffer buffer :tick (buffer-chars-modified-tick)
                 :file buffer-file-name :bounds (cons (point-min) (point-max))
                 :provider quiver-provider-function
                 :context-function quiver-provider-context-function
                 :context context)))
          (error nil))))))

(defun quiver--document-compatible-p (document query)
  "Whether DOCUMENT belongs to QUERY's exact provider and connection."
  (and (quiver-document-p document)
       (quiver-document-context document)
       (eq (quiver-document-provider document) (quiver-query-provider query))
       (eq (quiver-document-context-function document) (quiver-query-context-function query))
       (eq (quiver-document-context document) (quiver-query-context query))))

(defun quiver--document-live-p (document)
  "Whether DOCUMENT's revision, identity and connection still match."
  (when (and (quiver-document-p document)
             (buffer-live-p (quiver-document-buffer document)))
    (let ((now (quiver-document-snapshot (quiver-document-buffer document))))
      (and now
           (equal (quiver-document-tick now) (quiver-document-tick document))
           (equal (quiver-document-file now) (quiver-document-file document))
           (equal (quiver-document-bounds now) (quiver-document-bounds document))
           (eq (quiver-document-provider now) (quiver-document-provider document))
           (eq (quiver-document-context-function now) (quiver-document-context-function document))
           (eq (quiver-document-context now) (quiver-document-context document))))))

(defun quiver--endpoint-key (endpoint buffer)
  "Return ENDPOINT's document identity and range relative to BUFFER."
  (cond ((quiver-location-p endpoint)
         (cons (quiver-document-buffer (quiver-location-document endpoint))
               (quiver-location-range endpoint)))
        (endpoint (cons buffer endpoint))))

(defun quiver--local-range (endpoint buffer)
  "Return ENDPOINT's range only if it belongs to BUFFER."
  (let ((key (quiver--endpoint-key endpoint buffer)))
    (when (eq (car key) buffer) (cdr key))))

(defun quiver--contains-p (range position)
  "Return non-nil if half-open integer RANGE contains POSITION."
  (and (consp range) (<= (car range) position) (< position (cdr range))))

(defun quiver--result-contains-p (result position &optional buffer)
  "Return non-nil if RESULT includes POSITION in BUFFER, default current.
Remote integer offsets cannot accidentally match the local cursor."
  (let ((buffer (or buffer (current-buffer))))
    (and result
         (or (quiver--contains-p
              (quiver--local-range (quiver-result-definition result) buffer) position)
             (cl-some (lambda (endpoint)
                        (quiver--contains-p (quiver--local-range endpoint buffer) position))
                      (quiver-result-references result))))))

(defun quiver--result-documents (result)
  "Return RESULT's unique qualified document dependencies."
  (when result
    (delete-dups
     (mapcar #'quiver-location-document
             (cl-remove-if-not
              #'quiver-location-p
              (cons (quiver-result-definition result)
                    (quiver-result-references result)))))))

(defun quiver--result-live-p (result)
  "Whether RESULT's qualified document dependencies are still valid."
  (cl-every #'quiver--document-live-p (quiver--result-documents result)))

(defun quiver--result-depends-on-p (result buffer)
  "Whether RESULT references BUFFER as a qualified document."
  (cl-some (lambda (document) (eq buffer (quiver-document-buffer document)))
           (quiver--result-documents result)))

(defun quiver--cache-clear ()
  "Discard reusable semantic results in the current buffer."
  (setq quiver--cache nil quiver--cache-query nil))

(defun quiver--cache-prepare (query)
  "Invalidate incompatible or expired entries and enforce the configured bound.
Called with QUERY's buffer current.  Cache keys never retain windows."
  (if (or (<= quiver-cache-size 0) (<= quiver-cache-ttl 0))
      (quiver--cache-clear)
    (unless (quiver--same-document-p query quiver--cache-query)
      (quiver--cache-clear)
      (setq quiver--cache-query (copy-quiver-query query))
      (setf (quiver-query-window quiver--cache-query) nil
            (quiver-query-position quiver--cache-query) nil))
    (let* ((now (float-time))
           (valid
            (cl-remove-if-not
             (lambda (entry)
               (let ((age (- now (quiver--cache-entry-created-at entry))))
                 (and (>= age 0) (< age quiver-cache-ttl)
                      (quiver--result-live-p (quiver--cache-entry-result entry)))))
             quiver--cache)))
      (setq quiver--cache
            (cl-subseq valid 0 (min (length valid) quiver-cache-size))))))

(defun quiver--cache-lookup (query)
  "Return a fresh cached binding containing QUERY's point, if any."
  (with-current-buffer (quiver-query-buffer query)
    (quiver--cache-prepare query)
    (let ((entry
           (cl-find-if
            (lambda (item)
              (quiver--result-contains-p (quiver--cache-entry-result item)
                                         (quiver-query-position query)))
            quiver--cache)))
      (if entry
          (progn
            (cl-incf quiver--cache-hits)
            ;; LRU ordering changes, but the original expiration does not.
            (setq quiver--cache (cons entry (delq entry quiver--cache)))
            (quiver--cache-entry-result entry))
        (cl-incf quiver--cache-misses)
        nil))))

(defun quiver--cache-store (query result)
  "Retain a successful normalized RESULT for QUERY's document."
  (when (and (> quiver-cache-size 0) (> quiver-cache-ttl 0)
             (not (quiver-result-uncacheable result)))
    (with-current-buffer (quiver-query-buffer query)
      (quiver--cache-prepare query)
      (setq quiver--cache
            (cons (make-quiver--cache-entry :result result :created-at (float-time))
                  (cl-remove-if
                   (lambda (entry)
                     (equal result (quiver--cache-entry-result entry)))
                   quiver--cache)))
      (setq quiver--cache
            (cl-subseq quiver--cache 0
                       (min (length quiver--cache) quiver-cache-size))))))

(defun quiver--normalize-endpoint (endpoint query)
  "Validate ENDPOINT against its own document and QUERY's connection."
  (let* ((qualified (quiver-location-p endpoint))
         (document (and qualified (quiver-location-document endpoint)))
         (buffer (if qualified
                     (and (quiver-document-p document) (quiver-document-buffer document))
                   (quiver-query-buffer query)))
         (range (if qualified (quiver-location-range endpoint) endpoint)))
    (when (and (buffer-live-p buffer)
               (or (not qualified)
                   (and (quiver--document-compatible-p document query)
                        (quiver--document-live-p document)))
               (consp range) (integerp (car range)) (integerp (cdr range)))
      (with-current-buffer buffer
        (when (and (<= (point-min) (car range))
                   (< (car range) (cdr range))
                   (<= (cdr range) (point-max)))
          (let ((copy (cons (car range) (cdr range))))
            (if (eq buffer (quiver-query-buffer query))
                copy
              (make-quiver-location :document document :range copy))))))))

(defun quiver--valid-result (result query)
  "Validate RESULT's local and qualified ranges without inferring bindings."
  (when (quiver-result-p result)
    (let* ((buffer (quiver-query-buffer query))
           (definition (quiver--normalize-endpoint (quiver-result-definition result) query))
           (references (delete-dups
                        (delq nil
                              (mapcar (lambda (range) (quiver--normalize-endpoint range query))
                                      (quiver-result-references result)))))
           (normalized (make-quiver-result
                        :definition definition :references (remove definition references)
                        :uncacheable (or (quiver-result-uncacheable result)
                                         (not (quiver--result-live-p result))))))
      ;; Reject unrelated provider results rather than drawing arbitrary arrows.
      (when (quiver--result-contains-p normalized (quiver-query-position query) buffer)
        normalized))))

(defun quiver--release-controller (state)
  "Release STATE's resources after its ownership has been invalidated."
  (when (timerp (quiver--controller-timer state))
    (cancel-timer (quiver--controller-timer state)))
  (setf (quiver--controller-timer state) nil)
  (quiver--cancel-native-retry state)
  (when-let* ((cancel (quiver--controller-cancel state)))
    (setf (quiver--controller-cancel state) nil)
    (ignore-errors (funcall cancel)))
  (mapc #'delete-overlay (quiver--controller-overlays state))
  (setf (quiver--controller-overlays state) nil)
  (quiver--clear-session (quiver--controller-renderer state))
  (setf (quiver--controller-renderer state) nil
        (quiver--controller-native-ready state) nil))

(defun quiver--dispose-matching (predicate)
  "Retire controllers matching PREDICATE before running any cancellation.
A provider may deliver synchronously during cancellation; none of the
retired controllers may regain ownership or clear a replacement."
  (let (retired retained)
    (dolist (entry quiver--controllers)
      (if (funcall predicate (cdr entry))
          (push (cdr entry) retired)
        (push entry retained)))
    (setq quiver--controllers (nreverse retained))
    (dolist (state retired)
      (quiver--release-controller state))))

(defun quiver--dispose (&optional state)
  "Dispose STATE if still owned, or all controllers when STATE is nil."
  (quiver--dispose-matching
   (lambda (candidate) (or (null state) (eq state candidate)))))

(defun quiver--current-p (state)
  "Return non-nil if STATE still owns its window's current query."
  (and (quiver--controller-owned-p state)
       (let* ((query (quiver--controller-query state))
              (now (quiver--snapshot (quiver-query-window query))))
         (and (quiver--same-context-p query now)
              (= (quiver-query-position query) (quiver-query-position now))))))

(defun quiver--add-highlight (state range face)
  "Add a local overlay for RANGE with FACE, owned by controller STATE."
  (let* ((query (quiver--controller-query state))
         (buffer (quiver-query-buffer query))
         (range (quiver--local-range range buffer)))
    (when range
      (let ((overlay (make-overlay (car range) (cdr range) buffer)))
        (overlay-put overlay 'window (quiver-query-window query))
        (overlay-put overlay 'face face)
        (overlay-put overlay 'quiver t)
        (overlay-put overlay 'evaporate t)
        (push overlay (quiver--controller-overlays state))))))

(defun quiver--sync-highlights (state)
  "Show STATE's result when native rendering is pending or unavailable.
Do not duplicate existing highlights on repeated failures."
  (let* ((query (quiver--controller-query state))
         (result (quiver--controller-result state))
         (buffer (quiver-query-buffer query)))
    (when (and result (buffer-live-p buffer))
      (with-current-buffer buffer
        (if (or (not (quiver--controller-native-ready state))
                quiver-highlight-references)
            (unless (quiver--controller-overlays state)
              (quiver--add-highlight state (quiver-result-definition result)
                                     'quiver-definition)
              (dolist (range (quiver-result-references result))
                (quiver--add-highlight state range 'quiver-reference)))
          (mapc #'delete-overlay (quiver--controller-overlays state))
          (setf (quiver--controller-overlays state) nil))))))

(defun quiver--binding-current-p (state)
  "Whether STATE's accepted result still describes its window's binding.
Movement between occurrences of that binding does not invalidate recovery."
  (and (quiver--controller-owned-p state)
       (let* ((query (quiver--controller-query state))
              (now (quiver--snapshot (quiver-query-window query))))
         (and (quiver--same-context-p query now)
              (quiver--result-live-p (quiver--controller-result state))
              (quiver--result-contains-p (quiver--controller-result state)
                                         (quiver-query-position now)
                                         (quiver-query-buffer query))))))

(defun quiver--native-retryable-p (state)
  "Whether STATE has a graphical backend worth retrying.
Terminals, unsupported platforms, highlight-only mode and child frames
do not start a recovery timer."
  (let* ((query (quiver--controller-query state))
         (window (quiver-query-window query)))
    (and (window-live-p window)
         (quiver--semantic-window-p window)
         (with-current-buffer (quiver-query-buffer query)
           (and (eq quiver-backend 'auto)
                (let ((frame (window-frame window)))
                  (and (display-graphic-p frame)
                       (not (frame-parent frame))
                       (quiver--renderer-for-system (window-system frame)))))))))

(defun quiver--spanning-p ()
  "Whether automatic native drawings may span visible compatible documents."
  (eq quiver-connection-scope 'frame))

(defun quiver--same-binding-p (a b)
  "Whether A and B describe the same definition and compatible connection."
  (let ((ar (quiver--controller-result a))
        (br (quiver--controller-result b))
        (aq (quiver--controller-query a))
        (bq (quiver--controller-query b)))
    (and ar br (quiver-result-definition ar) (quiver-result-definition br)
         (quiver-result-references ar) (quiver-result-references br)
         (quiver--result-live-p ar) (quiver--result-live-p br)
         (equal (quiver--endpoint-key (quiver-result-definition ar) (quiver-query-buffer aq))
                (quiver--endpoint-key (quiver-result-definition br) (quiver-query-buffer bq)))
         (or (quiver--same-document-p aq bq)
             (and (quiver-query-context aq)
                  (eq (quiver-query-context aq) (quiver-query-context bq))
                  (eq (quiver-query-provider aq) (quiver-query-provider bq))
                  (eq (quiver-query-context-function aq) (quiver-query-context-function bq))
                  (equal (quiver-query-generation aq) (quiver-query-generation bq)))))))

(defun quiver--native-primary-p (state)
  "Whether STATE is the preferred native owner of its spanning binding.
Window order is selected-first.  Only a still-current accepted result
may suppress a peer; pending or unrelated queries cannot do so."
  (or (not (quiver--spanning-p))
      (let ((owner (quiver-query-window (quiver--controller-query state))))
        (not (cl-loop for window in (quiver--frame-annotation-windows (window-frame owner))
                      for candidate = (quiver--controller-for-window window)
                      until (eq window owner)
                      thereis (and candidate
                                   (quiver--same-binding-p state candidate)
                                   (quiver--binding-current-p candidate)))))))

(defun quiver--native-slot-available-p (state)
  "Whether STATE can attach without displacing another drawing.
A manual drawing takes precedence over automatic native rendering.
Independent automatic siblings may coexist; legacy singleton renderers
remain exclusive.  This check never loads a native module."
  (let* ((window (quiver-query-window (quiver--controller-query state)))
         (descriptor (and (window-live-p window)
                          (quiver--renderer-for-system
                           (window-system (window-frame window))))))
    (and (window-live-p window)
         (quiver--native-primary-p state)
         (not (quiver--session-for-window window))
         (or (null quiver--sessions)
             (and descriptor
                  (quiver--renderer-instantiate descriptor)
                  (cl-every
                   (lambda (entry)
                     (let ((session (cdr entry)))
                       (and (quiver--session-automatic session)
                            (quiver--session-independent session))))
                   quiver--sessions))))))

(defun quiver--cancel-native-retry (state)
  "Cancel STATE's one-shot renderer retry timer."
  (when (timerp (quiver--controller-retry-timer state))
    (cancel-timer (quiver--controller-retry-timer state)))
  (setf (quiver--controller-retry-timer state) nil))

(defun quiver--schedule-native-retry (state)
  "Retry STATE with bounded exponential backoff and no provider request."
  (when (and (quiver--controller-owned-p state)
             (quiver--native-slot-available-p state)
             (quiver--native-retryable-p state)
             (not (timerp (quiver--controller-retry-timer state))))
    (let ((delay (min 15.0 (* 2 (or (quiver--controller-retry-delay state) .25)))))
      (setf (quiver--controller-retry-delay state) delay
            (quiver--controller-retry-timer state)
            (run-at-time delay nil #'quiver--retry-native state)))))

(defun quiver--native-status (state session err)
  "Receive native SESSION's update result for its owning controller STATE.
A retired controller or session must never clear a newer surface.
A successfully hidden spanning drawing retains its binding and fallback."
  (when (and (quiver--controller-owned-p state)
             (quiver--session-owned-p session)
             (eq session (quiver--controller-renderer state)))
    (let ((ready (and (not err)
                      (or (not (quiver--session-spanning session))
                          (plist-get (quiver--session-last-geometry session) :curves))
                      t)))
      ;; A successful steady-state repaint needs no semantic snapshot.
      (when (or err (not (eq ready (quiver--controller-native-ready state))))
        (if (not (quiver--binding-current-p state))
            (quiver--dispose state)
          (if err
              (progn
                (setf (quiver--controller-renderer state) nil
                      (quiver--controller-native-ready state) nil
                      (quiver--controller-render-error state) err)
                (quiver--clear-session session)
                (quiver--sync-highlights state)
                (quiver--schedule-native-retry state))
            (setf (quiver--controller-native-ready state) ready
                  (quiver--controller-render-error state) nil
                  (quiver--controller-retry-delay state) nil)
            (quiver--cancel-native-retry state)
            (quiver--sync-highlights state)))))))

(defun quiver--try-native (state)
  "Attach STATE's accepted binding, retaining highlights until update succeeds."
  (let* ((query (quiver--controller-query state))
         (result (quiver--controller-result state))
         (buffer (quiver-query-buffer query))
         (definition (if (quiver--spanning-p) (quiver-result-definition result)
                       (quiver--local-range (quiver-result-definition result) buffer)))
         (references (if (quiver--spanning-p) (quiver-result-references result)
                       (delq nil (mapcar (lambda (endpoint)
                                          (quiver--local-range endpoint buffer))
                                        (quiver-result-references result))))))
    (with-current-buffer buffer
      (when (and (quiver--controller-owned-p state)
                 (not (quiver--controller-renderer state))
                 (quiver--native-slot-available-p state)
                 (eq quiver-backend 'auto) definition references
                 (quiver--binding-current-p state))
        (condition-case err
            (let ((session (quiver--draw-session (quiver-query-window query)
                                                 definition references nil
                                                 (quiver--spanning-p))))
              (if (and (quiver--session-owned-p session)
                       (quiver--binding-current-p state))
                  (setf (quiver--session-automatic session) t
                        (quiver--session-status-function session)
                        (lambda (owner failure)
                          (quiver--native-status state owner failure))
                        (quiver--controller-renderer state) session
                        (quiver--session-validity-function session)
                        (when (quiver--result-documents result)
                          (lambda ()
                            (or (quiver--binding-current-p state)
                                (progn (quiver--schedule-observe) nil)))))
                (quiver--clear-session session)))
          (error
           (setf (quiver--controller-render-error state) err)
           (quiver--schedule-native-retry state)))))))

(defun quiver--retry-native (state)
  "Retry native rendering for STATE if its binding is still current.
Do not replace a manual drawing or another controller's native session."
  (quiver--cancel-native-retry state)
  (when (and (quiver--binding-current-p state)
             (quiver--native-slot-available-p state)
             (quiver--native-retryable-p state))
    (quiver--try-native state)))

(defun quiver--drop-obsolete-native (state)
  "Retire STATE's incompatible or duplicate native drawing, not its result.
Called with the query buffer current.  Cancel retries for nonowners."
  (let* ((session (quiver--controller-renderer state))
         (admitted (and (eq quiver-backend 'auto)
                        (quiver--native-primary-p state))))
    (when (or (not admitted)
              (and session
                   (or (not (quiver--session-owned-p session))
                       (not (eq (quiver--session-spanning session)
                                (quiver--spanning-p))))))
      (quiver--clear-session session)
      (setf (quiver--controller-renderer state) nil
            (quiver--controller-native-ready state) nil
            (quiver--controller-render-error state) nil
            (quiver--controller-retry-delay state) nil)
      (quiver--cancel-native-retry state)
      (quiver--sync-highlights state))))

(defun quiver--prune-span-owners ()
  "Retire duplicate surfaces before any preferred controller acquires one.
This is separate from semantic ownership: accepted results, caches,
pending providers and unrelated native sessions are not retired."
  (dolist (entry (copy-sequence quiver--controllers))
    (let* ((state (cdr entry))
           (buffer (quiver-query-buffer (quiver--controller-query state))))
      (when (and (quiver--controller-owned-p state)
                 (quiver--controller-result state)
                 (buffer-live-p buffer))
        (with-current-buffer buffer
          (quiver--drop-obsolete-native state))))))

(defun quiver--reconcile-native (state)
  "Reconcile STATE's drawing with current backend, policy and ownership.
Restore highlights until a drawing is acknowledged; never requery merely
because a native owner or connection scope changed."
  (when-let* ((result (quiver--controller-result state)))
    (with-current-buffer (quiver-query-buffer (quiver--controller-query state))
      (quiver--drop-obsolete-native state)
      (when (and (eq quiver-backend 'auto)
                 (quiver-result-definition result)
                 (quiver-result-references result)
                 (not (quiver--controller-renderer state))
                 (not (timerp (quiver--controller-retry-timer state)))
                 (quiver--native-slot-available-p state))
        (if (quiver--controller-render-error state)
            (quiver--schedule-native-retry state)
          (quiver--try-native state)))
      (when (quiver--controller-owned-p state)
        (when-let* ((session (quiver--controller-renderer state)))
          (when (and (quiver--session-owned-p session)
                     (quiver--sync-native-focus-policy session))
            (quiver--queue-session session)))
        (quiver--sync-highlights state)))))

(defun quiver--annotate (state _result)
  "Display STATE's accepted binding, retiring duplicate spanning owners first."
  (when (quiver--spanning-p)
    (quiver--prune-span-owners))
  (quiver--sync-highlights state)
  (quiver--try-native state))

(defun quiver--deliver (state raw-result &optional cached)
  "Accept RAW-RESULT for STATE only if its query is still current.
When CACHED is non-nil, reuse a previously accepted semantic result."
  (when (and (quiver--current-p state)
             (not (quiver--controller-completed state)))
    (setf (quiver--controller-completed state) t
          (quiver--controller-cancel state) nil)
    (let ((query (quiver--controller-query state)))
      (when-let* ((started (quiver--controller-started-at state)))
        (with-current-buffer (quiver-query-buffer query)
          (setq quiver--last-request-ms (* 1000.0 (- (float-time) started)))))
      (condition-case err
          (when-let* ((result (quiver--valid-result raw-result query)))
            (setf (quiver--controller-result state) result)
            (unless cached (quiver--cache-store query result))
            (quiver--annotate state result))
        (error (quiver--dispose state)
               (message "Quiver provider result: %s" (error-message-string err)))))))

(defun quiver--request (state)
  "Dispatch a semantic query for controller STATE if it is still current."
  (setf (quiver--controller-timer state) nil)
  (when (and (not (quiver--controller-completed state))
             (quiver--current-p state))
    (let* ((query (quiver--controller-query state))
           (provider (quiver-query-provider query)))
      (setf (quiver--controller-started-at state) (float-time))
      (with-current-buffer (quiver-query-buffer query)
        (cl-incf quiver--requests))
      (condition-case err
          (let ((cancel (with-current-buffer (quiver-query-buffer query)
                          (funcall provider query (lambda (result) (quiver--deliver state result))))))
            (when (and (functionp cancel) (not (quiver--controller-completed state)))
              (if (quiver--controller-owned-p state)
                  (setf (quiver--controller-cancel state) cancel)
                (ignore-errors (funcall cancel)))))
        (error
         (quiver--dispose state)
         (message "Quiver provider: %s" (error-message-string err)))))))

(defun quiver--schedule-request (state)
  "Debounce STATE using elapsed time for hover and idle time for point."
  (if (eq (quiver-query-activation (quiver--controller-query state)) 'hover)
      (run-at-time (max 0 quiver-hover-delay) nil #'quiver--request state)
    (run-with-idle-timer (max 0 quiver-idle-delay) nil #'quiver--request state)))

(defun quiver--controller-matches-query-p (state query)
  "Whether STATE's accepted binding or pending query can serve QUERY."
  (let ((old (quiver--controller-query state)))
    (and (quiver--same-context-p query old)
         (quiver--result-live-p (quiver--controller-result state))
         (or (= (quiver-query-position query) (quiver-query-position old))
             (quiver--result-contains-p (quiver--controller-result state)
                                        (quiver-query-position query)
                                        (quiver-query-buffer query))))))

(defun quiver--start-controller (query)
  "Register and debounce QUERY without replacing another window's state."
  (let* ((window (quiver-query-window query))
         (next (make-quiver--controller :query query)))
    (unless (quiver--controller-for-window window)
      (push (cons window next) quiver--controllers)
      (if-let* ((cached (quiver--cache-lookup query)))
          (quiver--deliver next cached t)
        (with-current-buffer (quiver-query-buffer query)
          (setf (quiver--controller-timer next)
                (quiver--schedule-request next)))))))

(defun quiver--x11-focus-snapshot ()
  "Return the selected X11 frame and its effective activity, if relevant.
Watch only a frame displaying a managed document, even while unfocused
or minimized, so a missed focus notification cannot strand controllers."
  (let ((frame (selected-frame)))
    (when (and quiver--managed-buffers
               (frame-live-p frame)
               (eq (window-system frame) 'x)
               (cl-some (lambda (window)
                          (memq (window-buffer window) quiver--managed-buffers))
                        (window-list frame 'never)))
      (cons frame (and (quiver--frame-active-p frame) t)))))

(defun quiver--focus-snapshot ()
  "Observe effective frame admission without querying semantic bindings.
Selected scope retains the existing X11 observation.  Visible scope
uses one snapshot of the whole graphical terminal, including hidden
frames and minibuffer state, rather than one timer per frame."
  (if (not (quiver--multi-frame-p))
      (quiver--x11-focus-snapshot)
    (let ((group (quiver--frame-group)))
      (when (and quiver--managed-buffers
                 (cl-some
                  (lambda (frame)
                    (and (not (frame-parent frame))
                         (cl-some (lambda (window)
                                    (memq (window-buffer window) quiver--managed-buffers))
                                  (window-list frame 'never))))
                  group))
        (list :scope 'visible :selection (selected-window)
              :windows quiver-window-scope
              :admitted (quiver--compute-admitted-frames group t)
              :confirming (and (quiver--frame-focus-confirming-p) t)
              :frames (mapcar (lambda (frame)
                                (list frame (frame-visible-p frame)
                                      (frame-selected-window frame)))
                              group))))))

(defun quiver--focus-snapshot-inactive-p (state)
  "Whether a non-nil focus observation STATE has no admitted frame."
  (and state
       (if (eq (car state) :scope)
           (null (plist-get state :admitted))
         (not (cdr state)))))

(defun quiver--cancel-focus-watch ()
  "Stop the shared focus watch and forget the last observed state."
  (when (timerp quiver--focus-watch-timer)
    (cancel-timer quiver--focus-watch-timer))
  (setq quiver--focus-watch-timer nil quiver--focus-watch-state nil
        quiver--frame-focus-admission nil))

(defun quiver--focus-watch-tick ()
  "Reconcile frame activity only when it differs from the last observation.
Native focus notifications and WM property changes need not arrive in
the same order, and an expected focus notification can be missed.
Ordinary focused ticks do not snapshot bindings or query providers."
  (when quiver--focus-watch-timer
    (let ((state (quiver--focus-snapshot)))
      (when (or (not (equal state quiver--focus-watch-state))
                (and (quiver--focus-snapshot-inactive-p state) quiver--controllers))
        (quiver--observe)))))

(defun quiver--sync-focus-watch ()
  "Capture current frame activity and maintain one low-frequency watch.
Focus hooks remain the immediate path.  This watch catches missed
transitions, including focus return after the last controller retired."
  (if-let* ((state (quiver--focus-snapshot)))
      (progn
        (setq quiver--focus-watch-state state)
        (unless (timerp quiver--focus-watch-timer)
          (setq quiver--focus-watch-timer
                (run-at-time .5 .5 #'quiver--focus-watch-tick))))
    (quiver--cancel-focus-watch)))

(defun quiver--observe (&rest _)
  "Reconcile eligible window queries; leave geometry to the renderer."
  ;; Capture before reconciliation: a transition during renderer work
  ;; must not be recorded as already observed.
  (quiver--sync-focus-watch)
  (quiver--hover-sync)
  (let ((queries
         (let ((quiver--frame-admission (quiver--compute-admitted-frames nil t)))
           (delq nil
                 (mapcar (lambda (window)
                           (when-let* ((query (quiver--snapshot window)))
                             (cons window query)))
                         (quiver--annotation-windows))))))
    ;; Retire obsolete owners together before installing any replacements.
    (quiver--dispose-matching
     (lambda (state)
       (let ((query (cdr (assq (quiver-query-window
                               (quiver--controller-query state)) queries))))
         (not (quiver--controller-matches-query-p state query)))))
    ;; Retire old spanning owners before acquiring the new preferred one.
    (when (quiver--spanning-p)
      (quiver--prune-span-owners))
    (dolist (entry queries)
      (if-let* ((state (quiver--controller-for-window (car entry))))
          (quiver--reconcile-native state)
        ;; Cancellation may have invoked a provider callback or changed
        ;; window state.  Revalidate before installing a replacement.
        (unless (quiver--frame-focus-confirming-p)
          (when-let* ((query (quiver--snapshot (car entry))))
            (quiver--start-controller query)))))))

(defun quiver--schedule-observe (&rest _)
  "Observe window and scroll changes outside redisplay hooks."
  (when (and quiver--managed-buffers (not (timerp quiver--observe-timer)))
    (setq quiver--observe-timer
          (run-at-time 0 nil #'quiver--run-observe))))

(defun quiver--run-observe ()
  "Observe after focus, minibuffer or window changes have settled."
  (setq quiver--observe-timer nil)
  (when quiver--managed-buffers
    (quiver--observe)))

(defun quiver--semantic-frame-deleted (frame)
  "Retire all controllers belonging to FRAME before it disappears."
  (quiver--dispose-matching
   (lambda (state)
     (let ((window (quiver-query-window (quiver--controller-query state))))
       (or (not (window-live-p window))
           (eq frame (window-frame window))))))
  (quiver--schedule-observe))

(defun quiver--file-saved ()
  "Invalidate cross-document semantics after saving a visited file."
  (when (and quiver--managed-buffers buffer-file-name)
    (cl-incf quiver--workspace-generation)
    (quiver--schedule-observe)))

(defun quiver--dispose-document (buffer)
  "Retire controllers querying BUFFER or depending on its qualified ranges."
  (quiver--dispose-matching
   (lambda (state)
     (or (eq buffer (quiver-query-buffer (quiver--controller-query state)))
         (quiver--result-depends-on-p (quiver--controller-result state) buffer)))))

(defun quiver--document-identity-changed ()
  "Invalidate a renamed document and its qualified dependents."
  (quiver--cache-clear)
  (cl-incf quiver--workspace-generation)
  (quiver--dispose-document (current-buffer))
  (quiver--schedule-observe))

(defun quiver--edited (&rest _)
  "Invalidate semantic cache and schedule observation after a buffer edit."
  (quiver--cache-clear)
  (when buffer-file-name
    (cl-incf quiver--workspace-generation))
  (quiver--dispose-document (current-buffer))
  (quiver--schedule-observe))

(defun quiver--unregister ()
  "Remove the current buffer from the semantic controller lifecycle."
  (quiver--cache-clear)
  (remove-hook 'after-change-functions #'quiver--edited t)
  (remove-hook 'kill-buffer-hook #'quiver--unregister t)
  (remove-hook 'change-major-mode-hook #'quiver--unregister t)
  (remove-hook 'after-set-visited-file-name-hook #'quiver--document-identity-changed t)
  (setq quiver--managed-buffers (delq (current-buffer) quiver--managed-buffers))
  (quiver--dispose-document (current-buffer))
  (if quiver--managed-buffers
      (quiver--schedule-observe)
    (remove-hook 'post-command-hook #'quiver--post-command)
    (quiver--hover-stop)
    (quiver--cancel-focus-watch)
    (remove-hook 'after-save-hook #'quiver--file-saved)
    (remove-hook 'window-state-change-functions #'quiver--schedule-observe)
    (remove-hook 'window-scroll-functions #'quiver--schedule-observe)
    (remove-hook 'delete-frame-functions #'quiver--semantic-frame-deleted)
    (remove-hook 'after-make-frame-functions #'quiver--schedule-observe)
    (remove-hook 'minibuffer-setup-hook #'quiver--schedule-observe)
    (remove-hook 'minibuffer-exit-hook #'quiver--schedule-observe)
    (remove-function after-focus-change-function #'quiver--schedule-observe)
    (remove-hook 'kill-emacs-hook #'quiver--dispose)
    (when (timerp quiver--observe-timer)
      (cancel-timer quiver--observe-timer))
    (setq quiver--observe-timer nil)))

;;;###autoload
(define-minor-mode quiver-mode
  "Show semantic binding relationships supplied by a buffer-local provider."
  :lighter " ↝"
  :group 'quiver
  (if quiver-mode
      (progn
        (cl-pushnew (current-buffer) quiver--managed-buffers)
        (add-hook 'after-change-functions #'quiver--edited nil t)
        (add-hook 'kill-buffer-hook #'quiver--unregister nil t)
        (add-hook 'change-major-mode-hook #'quiver--unregister nil t)
        (add-hook 'after-set-visited-file-name-hook #'quiver--document-identity-changed nil t)
        (add-hook 'post-command-hook #'quiver--post-command)
        (add-hook 'after-save-hook #'quiver--file-saved)
        (add-hook 'window-state-change-functions #'quiver--schedule-observe)
        ;; Scroll hooks report point/start changes that do not necessarily
        ;; produce a window-state-change notification or an editor command.
        ;; Reconcile later, outside the redisplay callback.
        (add-hook 'window-scroll-functions #'quiver--schedule-observe)
        (add-hook 'delete-frame-functions #'quiver--semantic-frame-deleted)
        (add-hook 'after-make-frame-functions #'quiver--schedule-observe)
        (add-hook 'minibuffer-setup-hook #'quiver--schedule-observe)
        (add-hook 'minibuffer-exit-hook #'quiver--schedule-observe)
        (add-function :after after-focus-change-function #'quiver--schedule-observe)
        (add-hook 'kill-emacs-hook #'quiver--dispose)
        (quiver--observe))
    (quiver--unregister)))

(defun quiver-refresh ()
  "Discard cached semantics and request fresh results for current scope."
  (interactive)
  (dolist (buffer (delete-dups
                   (cons (current-buffer)
                         (mapcar #'window-buffer (quiver--annotation-windows)))))
    (with-current-buffer buffer
      (quiver--cache-clear)))
  (quiver--dispose)
  (quiver--observe))

;;;###autoload
(defun quiver-performance-diagnostics ()
  "Report buffer-local semantic counters and process-wide native redraw counts."
  (interactive)
  (let ((stats
         (list :cache-entries (length quiver--cache)
               :cache-hits quiver--cache-hits :cache-misses quiver--cache-misses
               :requests quiver--requests :last-request-ms quiver--last-request-ms
               :native-updates quiver--native-updates
               :native-skips quiver--native-skips
               :routing-evaluations quiver--routing-evaluations
               :routing-cache-hits quiver--routing-cache-hits
               :routing-glyph-probes quiver--routing-glyph-probes
               :active-frames (length (delete-dups
                                       (mapcar (lambda (entry) (window-frame (car entry)))
                                               quiver--controllers)))
               :controllers (length quiver--controllers)
               :sessions (length quiver--sessions))))
    (message "Quiver performance: %S" stats)
    stats))

(defun quiver-mode-diagnostics ()
  "Report the selected binding and automatic backend status."
  (interactive)
  (let* ((state (quiver--controller-for-window))
         (info (if (not state)
                   "Quiver: no active semantic query"
                 (format "Quiver: %s | result: %S | native error: %S"
                         (cond ((not (quiver--controller-completed state)) "pending")
                               ((quiver--controller-native-ready state) "native")
                               ((quiver--controller-renderer state) "native pending")
                               ((quiver--controller-overlays state) "highlight")
                               (t "no binding"))
                         (quiver--controller-result state)
                         (quiver--controller-render-error state)))))
    (setq info
          (concat info
                  (format " | frames: %S | windows: %S | connections: %S | activation: %S | input: %S"
                          quiver-frame-scope quiver-window-scope quiver-connection-scope quiver-activation
                          (and state (quiver-query-activation
                                      (quiver--controller-query state))))))
    (message "%s" info)
    info))

(provide 'quiver-mode)
;;; quiver-mode.el ends here
