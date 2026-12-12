;;; quiver-mode.el --- Semantic binding arrows -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'quiver)

(defcustom quiver-backend 'auto
  "Automatic semantic annotation backend.
`auto' attempts native arrows and falls back to highlights.
`highlight' never attempts native rendering."
  :type '(choice (const auto) (const highlight))
  :group 'quiver)

(defcustom quiver-idle-delay 0.2
  "Seconds of idle time before requesting semantic relationships."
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
  '((t :inherit font-lock-function-name-face :weight bold :underline t))
  "Face for the definition of the active binding."
  :group 'quiver)

(defface quiver-reference
  '((t :inherit highlight :underline t))
  "Face for occurrences of the active binding."
  :group 'quiver)

(cl-defstruct quiver-query
  "Immutable snapshot passed to a semantic provider.
Positions are Emacs buffer positions, not LSP coordinates."
  buffer window position tick provider context-function context file bounds generation)

(cl-defstruct quiver-result
  "Semantic result for the query buffer, using half-open integer ranges.
DEFINITION may be nil; REFERENCES can still be highlighted.  A provider must
not invent a local definition for an external or ambiguous binding.
UNCACHEABLE requests transient display only (for example a partial response)."
  definition references uncacheable)

(defvar-local quiver-provider-function nil
  "Function of (QUERY DELIVER) supplying binding information.
Call DELIVER once, with a `quiver-result' or nil (no binding).
May deliver synchronously or asynchronously.  Return nil or a zero-argument
cancellation function.  Delivery after cancellation is safe and ignored.
The provider must not change the source buffer.  Results must refer to the
snapshot's buffer and tick.  Any other file's locations must be omitted.
A provider should deliver on the Emacs main thread.")

(defvar-local quiver-provider-context-function nil
  "Optional zero-argument function returning a stable, eq-comparable token.
Called in the query buffer; must be cheap and must not change point or send
requests.  A changed token invalidates active and cached results.  Providers
can use it to identify a connection or a semantic revision.")

(defvar-local quiver-mode nil)
(cl-defstruct quiver--controller
  query timer cancel completed result overlays renderer render-error started-at)

;; One active semantic query/overlay across windows, matching renderer limits.
(defvar quiver--active nil)
(defvar quiver--managed-buffers nil)
(defvar quiver--observe-timer nil)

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

(defun quiver--snapshot ()
  (let ((window (selected-window)))
    (when (quiver--semantic-window-p window)
      (with-current-buffer (window-buffer window)
        (when (and quiver-mode (functionp quiver-provider-function))
          (condition-case err
              (make-quiver-query
               :buffer (current-buffer) :window window :position (window-point window)
               :tick (buffer-chars-modified-tick) :provider quiver-provider-function
               :context-function quiver-provider-context-function
               :context (when quiver-provider-context-function
                          (funcall quiver-provider-context-function))
               :file buffer-file-name :bounds (cons (point-min) (point-max))
               :generation quiver--workspace-generation)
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
       (equal (quiver-query-generation a) (quiver-query-generation b))))

(defun quiver--same-context-p (a b)
  (and (quiver--same-document-p a b)
       (eq (quiver-query-window a) (quiver-query-window b))))

(defun quiver--contains-p (range position)
  (and range (<= (car range) position) (< position (cdr range))))

(defun quiver--result-contains-p (result position)
  (and result
       (or (quiver--contains-p (quiver-result-definition result) position)
           (cl-some (lambda (range) (quiver--contains-p range position))
                    (quiver-result-references result)))))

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
                 (and (>= age 0) (< age quiver-cache-ttl))))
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

(defun quiver--valid-result (result query)
  "Validate and normalize RESULT without inferring any bindings."
  (when (quiver-result-p result)
    (with-current-buffer (quiver-query-buffer query)
      (cl-labels ((valid (range)
                    (and (consp range) (integerp (car range)) (integerp (cdr range))
                         (<= (point-min) (car range)) (< (car range) (cdr range))
                         (<= (cdr range) (point-max)))))
        (let* ((raw (quiver-result-definition result))
               (definition (and (valid raw) (cons (car raw) (cdr raw))))
               (references (cl-loop for range in (quiver-result-references result)
                                    when (and (valid range) (not (equal range definition)))
                                    collect (cons (car range) (cdr range))))
               (normalized (make-quiver-result
                            :definition definition :references (delete-dups references)
                            :uncacheable (quiver-result-uncacheable result))))
          ;; Reject unrelated provider results rather than drawing arbitrary arrows.
          (when (quiver--result-contains-p normalized (quiver-query-position query))
            normalized))))))

(defun quiver--dispose ()
  "Cancel the active query and remove only annotations owned by this mode."
  (when-let ((state quiver--active))
    ;; Invalidate first, since cancellation itself may invoke the callback.
    (setq quiver--active nil)
    (when (timerp (quiver--controller-timer state))
      (cancel-timer (quiver--controller-timer state)))
    (when-let ((cancel (quiver--controller-cancel state)))
      (ignore-errors (funcall cancel)))
    (mapc #'delete-overlay (quiver--controller-overlays state))
    (when (and (quiver--controller-renderer state)
               (eq (quiver--controller-renderer state) quiver--session))
      (quiver-clear))))

(defun quiver--current-p (state)
  (and (eq state quiver--active)
       (let ((query (quiver--controller-query state))
             (now (quiver--snapshot)))
         (and (quiver--same-context-p query now)
              (= (quiver-query-position query) (quiver-query-position now))))))

(defun quiver--add-highlight (state range face)
  (when range
    (let* ((query (quiver--controller-query state))
           (overlay (make-overlay (car range) (cdr range) (quiver-query-buffer query))))
      (overlay-put overlay 'window (quiver-query-window query))
      (overlay-put overlay 'face face)
      (overlay-put overlay 'quiver t)
      (overlay-put overlay 'evaporate t)
      (push overlay (quiver--controller-overlays state)))))

(defun quiver--annotate (state result)
  (let* ((query (quiver--controller-query state))
         (window (quiver-query-window query))
         (definition (quiver-result-definition result))
         (references (quiver-result-references result))
         (native (and (eq quiver-backend 'auto) definition references
                      (condition-case err
                          (quiver-draw window definition references)
                        (error
                         (setf (quiver--controller-render-error state) err)
                         nil)))))
    (when native
      (setf (quiver--session-selected-only native) t))
    (setf (quiver--controller-renderer state) native)
    ;; Always retain highlights when a native overlay cannot be created.
    (when (or (not native) quiver-highlight-references)
      (quiver--add-highlight state definition 'quiver-definition)
      (dolist (range references)
        (quiver--add-highlight state range 'quiver-reference)))))

(defun quiver--deliver (state raw-result &optional cached)
  (when (and (quiver--current-p state)
             (not (quiver--controller-completed state)))
    (setf (quiver--controller-completed state) t
          (quiver--controller-cancel state) nil)
    (let ((query (quiver--controller-query state)))
      (when-let ((started (quiver--controller-started-at state)))
        (with-current-buffer (quiver-query-buffer query)
          (setq quiver--last-request-ms (* 1000.0 (- (float-time) started)))))
      (condition-case err
          (when-let ((result (quiver--valid-result raw-result query)))
            (setf (quiver--controller-result state) result)
            (unless cached (quiver--cache-store query result))
            (quiver--annotate state result))
        (error (quiver--dispose)
               (message "Quiver provider result: %s" (error-message-string err)))))))

(defun quiver--request (state)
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
              (if (eq state quiver--active)
                  (setf (quiver--controller-cancel state) cancel)
                (ignore-errors (funcall cancel)))))
        (error
         (when (eq state quiver--active) (quiver--dispose))
         (message "Quiver provider: %s" (error-message-string err)))))))

(defun quiver--observe (&rest _)
  "Debounce changed semantic contexts; leave geometry updates to the renderer."
  (let* ((query (quiver--snapshot))
         (state quiver--active)
         (old (and state (quiver--controller-query state))))
    (unless (and (quiver--same-context-p query old)
                 (or (= (quiver-query-position query) (quiver-query-position old))
                     (quiver--result-contains-p (quiver--controller-result state)
                                                        (quiver-query-position query))))
      (quiver--dispose)
      (when query
        (let ((next (make-quiver--controller :query query)))
          (setq quiver--active next)
          (if-let ((cached (quiver--cache-lookup query)))
              (quiver--deliver next cached t)
            (setf (quiver--controller-timer next)
                  (run-with-idle-timer (max 0 quiver-idle-delay) nil
                                       #'quiver--request next))))))))

(defun quiver--schedule-observe (&rest _)
  "Observe window changes outside redisplay hooks."
  (when (and quiver--managed-buffers (not (timerp quiver--observe-timer)))
    (setq quiver--observe-timer
          (run-at-time 0 nil #'quiver--run-observe))))

(defun quiver--run-observe ()
  "Observe after focus, minibuffer or window changes have settled."
  (setq quiver--observe-timer nil)
  (when quiver--managed-buffers
    (quiver--observe)))

(defun quiver--semantic-frame-deleted (frame)
  "Retire an active query before its FRAME disappears.
The delete hook runs before the frame is gone, so observe again later."
  (when-let ((state quiver--active))
    (let ((window (quiver-query-window (quiver--controller-query state))))
      (when (or (not (window-live-p window))
                (eq frame (window-frame window)))
        (quiver--dispose))))
  (quiver--schedule-observe))

(defun quiver--file-saved ()
  "Invalidate cross-document semantics after saving a visited file."
  (when (and quiver--managed-buffers buffer-file-name)
    (cl-incf quiver--workspace-generation)
    (quiver--schedule-observe)))

(defun quiver--edited (&rest _)
  (quiver--cache-clear)
  (when buffer-file-name
    (cl-incf quiver--workspace-generation))
  (when (and quiver--active
             (eq (current-buffer) (quiver-query-buffer
                                  (quiver--controller-query quiver--active))))
    (quiver--dispose))
  (quiver--schedule-observe))

(defun quiver--unregister ()
  (quiver--cache-clear)
  (remove-hook 'after-change-functions #'quiver--edited t)
  (remove-hook 'kill-buffer-hook #'quiver--unregister t)
  (remove-hook 'change-major-mode-hook #'quiver--unregister t)
  (setq quiver--managed-buffers (delq (current-buffer) quiver--managed-buffers))
  (when (and quiver--active
             (eq (current-buffer) (quiver-query-buffer
                                  (quiver--controller-query quiver--active))))
    (quiver--dispose))
  (unless quiver--managed-buffers
    (remove-hook 'post-command-hook #'quiver--observe)
    (remove-hook 'after-save-hook #'quiver--file-saved)
    (remove-hook 'window-state-change-functions #'quiver--schedule-observe)
    (remove-hook 'delete-frame-functions #'quiver--semantic-frame-deleted)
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
        (add-hook 'post-command-hook #'quiver--observe)
        (add-hook 'after-save-hook #'quiver--file-saved)
        (add-hook 'window-state-change-functions #'quiver--schedule-observe)
        (add-hook 'delete-frame-functions #'quiver--semantic-frame-deleted)
        (add-hook 'minibuffer-setup-hook #'quiver--schedule-observe)
        (add-hook 'minibuffer-exit-hook #'quiver--schedule-observe)
        (add-function :after after-focus-change-function #'quiver--schedule-observe)
        (add-hook 'kill-emacs-hook #'quiver--dispose)
        (quiver--observe))
    (quiver--unregister)))

(defun quiver-refresh ()
  "Discard cached semantics and request a fresh result."
  (interactive)
  (quiver--cache-clear)
  (when-let ((query (quiver--snapshot)))
    (with-current-buffer (quiver-query-buffer query)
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
               :native-skips quiver--native-skips)))
    (message "Quiver performance: %S" stats)
    stats))

(defun quiver-mode-diagnostics ()
  "Report the selected binding and automatic backend status."
  (interactive)
  (let* ((state quiver--active)
         (info (if (not state)
                   "Quiver: no active semantic query"
                 (format "Quiver: %s | result: %S | native error: %S"
                         (cond ((not (quiver--controller-completed state)) "pending")
                               ((quiver--controller-renderer state) "native")
                               ((quiver--controller-overlays state) "highlight")
                               (t "no binding"))
                         (quiver--controller-result state)
                         (quiver--controller-render-error state)))))
    (message "%s" info)
    info))

(provide 'quiver-mode)
;;; quiver-mode.el ends here
