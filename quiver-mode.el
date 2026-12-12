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
  buffer window position tick provider)

(cl-defstruct quiver-result
  "Semantic result for the query buffer, using half-open integer ranges.
DEFINITION may be nil; REFERENCES can still be highlighted.  A provider must
not invent a local definition for an external or ambiguous binding."
  definition references)

(defvar-local quiver-provider-function nil
  "Function of (QUERY DELIVER) supplying binding information.
Call DELIVER once, with a `quiver-result' or nil (no binding).
May deliver synchronously or asynchronously.  Return nil or a zero-argument
cancellation function.  Delivery after cancellation is safe and ignored.
The provider must not change the source buffer.  Results must refer to the
snapshot's buffer and tick.  Any other file's locations must be omitted.
A provider should deliver on the Emacs main thread.")

(defvar-local quiver-mode nil)
(cl-defstruct quiver--controller
  query timer cancel completed result overlays renderer render-error)

;; One active semantic query/overlay across windows, matching renderer limits.
(defvar quiver--active nil)
(defvar quiver--managed-buffers nil)
(defvar quiver--observe-timer nil)

(defun quiver--snapshot ()
  (let ((window (selected-window)))
    (when (quiver--semantic-window-p window)
      (with-current-buffer (window-buffer window)
        (when (and quiver-mode (functionp quiver-provider-function))
          (make-quiver-query
           :buffer (current-buffer) :window window :position (window-point window)
           :tick (buffer-chars-modified-tick) :provider quiver-provider-function))))))

(defun quiver--same-context-p (a b)
  (and a b
       (eq (quiver-query-buffer a) (quiver-query-buffer b))
       (eq (quiver-query-window a) (quiver-query-window b))
       (= (quiver-query-tick a) (quiver-query-tick b))
       (eq (quiver-query-provider a) (quiver-query-provider b))))

(defun quiver--contains-p (range position)
  (and range (<= (car range) position) (< position (cdr range))))

(defun quiver--result-contains-p (result position)
  (and result
       (or (quiver--contains-p (quiver-result-definition result) position)
           (cl-some (lambda (range) (quiver--contains-p range position))
                    (quiver-result-references result)))))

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
                            :definition definition :references (delete-dups references))))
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

(defun quiver--deliver (state raw-result)
  (when (and (quiver--current-p state)
             (not (quiver--controller-completed state)))
    (setf (quiver--controller-completed state) t
          (quiver--controller-cancel state) nil)
    (condition-case err
        (when-let ((result (quiver--valid-result raw-result
                                                       (quiver--controller-query state))))
          (setf (quiver--controller-result state) result)
          (quiver--annotate state result))
      (error (quiver--dispose)
             (message "Quiver provider result: %s" (error-message-string err))))))

(defun quiver--request (state)
  (setf (quiver--controller-timer state) nil)
  (when (quiver--current-p state)
    (let* ((query (quiver--controller-query state))
           (provider (quiver-query-provider query)))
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
          (setf (quiver--controller-timer next)
                (run-with-idle-timer (max 0 quiver-idle-delay) nil
                                     #'quiver--request next)))))))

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

(defun quiver--edited (&rest _)
  (when (and quiver--active
             (eq (current-buffer) (quiver-query-buffer
                                  (quiver--controller-query quiver--active))))
    (quiver--dispose))
  (quiver--schedule-observe))

(defun quiver--unregister ()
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
  (quiver--dispose)
  (quiver--observe))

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
