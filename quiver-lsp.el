;;; quiver-lsp.el --- Shared LSP binding protocol -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'quiver-mode)

(defun quiver-lsp--object-p (value)
  (or (hash-table-p value)
      (and (consp value) (keywordp (car value)))))

(defun quiver-lsp--get (object key)
  "Read KEY from an LSP plist or a JSON hash table."
  (cond ((hash-table-p object)
         (gethash (substring (symbol-name key) 1) object))
        ((quiver-lsp--object-p object) (plist-get object key))))

(defun quiver-lsp--items (value)
  "Normalize an LSP array or singleton object, including null."
  (cond ((quiver-lsp--object-p value) (list value))
        ((vectorp value) (append value nil))
        ((proper-list-p value) value)))

(defun quiver-lsp--position (object)
  "Return a validated canonical LSP position plist, or nil."
  (let ((line (quiver-lsp--get object :line))
        (character (quiver-lsp--get object :character)))
    (when (and (natnump line) (natnump character))
      (list :line line :character character))))

(defun quiver-lsp--range (range decode encode &optional allow-empty)
  "Convert RANGE with DECODE (position to point) and ENCODE (point to position).
Verify both round trips to reject invalid or clamped coordinates, preserving
narrowing and point.  Both client callbacks receive canonical coordinates."
  (condition-case nil
      (when-let* ((start (quiver-lsp--position (quiver-lsp--get range :start)))
                  (end (quiver-lsp--position (quiver-lsp--get range :end))))
        (let ((lo (point-min)) (hi (point-max)))
          (save-excursion
            (save-restriction
              (widen)
              (let ((beg (funcall decode start)) (finish (funcall decode end)))
                (when (and (integerp beg) (integerp finish)
                           (<= lo beg finish hi)
                           (or allow-empty (< beg finish))
                           (equal start (quiver-lsp--position (funcall encode beg)))
                           (equal end (quiver-lsp--position (funcall encode finish))))
                  (cons beg finish)))))))
    (error nil)))

(defun quiver-lsp--params-for-method (params method)
  "Add the standard references context to PARAMS when needed."
  (if (eq method :textDocument/references)
      (append params '(:context (:includeDeclaration t)))
    params))

(defun quiver-lsp--method-name (method)
  "Convert the internal keyword METHOD to the protocol method string."
  (substring (symbol-name method) 1))

(defun quiver-lsp--location (item)
  "Extract (URI RANGE) from Location or LocationLink ITEM.
For links use the precise selection range, not the enclosing declaration."
  (when (quiver-lsp--object-p item)
    (let ((uri (or (quiver-lsp--get item :targetUri) (quiver-lsp--get item :uri)))
          (range (or (quiver-lsp--get item :targetSelectionRange) (quiver-lsp--get item :range))))
      (when (and (stringp uri) range) (list uri range)))))

(defun quiver-lsp--occurrences (response method uri convert)
  "Convert local occurrence RESPONSE for METHOD into nonempty ranges."
  (delete-dups
   (delq nil
         (mapcar (lambda (item)
                   (when (quiver-lsp--object-p item)
                     (if (eq method :textDocument/documentHighlight)
                         (funcall convert (quiver-lsp--get item :range) nil)
                       (let ((location (quiver-lsp--location item)))
                         (when (and location (equal (car location) uri))
                           (funcall convert (cadr location) nil))))))
                 (quiver-lsp--items response)))))

(defun quiver-lsp--definition (response uri occurrences convert)
  "Find a unique local definition, without guessing among multiple targets.
A zero-width or broad definition can be refined by an occurrence at the
same start.  Never infer a binding from a matching identifier spelling."
  (let* ((items (quiver-lsp--items response))
         (locations (delete-dups (mapcar #'quiver-lsp--location items)))
         (location (and (= (length locations) 1) (car locations))))
    (when (and location (equal (car location) uri))
      (when-let ((range (funcall convert (cadr location) t)))
        (let ((same-start (cl-remove-if-not
                           (lambda (item) (= (car item) (car range))) occurrences)))
          (cond ((member range same-start) range)
                ((= (length same-start) 1) (car same-start))
                ((and (null same-start) (< (car range) (cdr range))
                      (= (line-number-at-pos (car range))
                         (line-number-at-pos (cdr range)))) range)))))))

(defun quiver-lsp--normalize (responses uri occurrence-method convert)
  "Translate a set of asynchronous RESPONSES into a core semantic result."
  (let* ((occurrences (and occurrence-method
                           (quiver-lsp--occurrences
                            (cdr (assq occurrence-method responses)) occurrence-method uri convert)))
         (definition (quiver-lsp--definition
                      (cdr (assq :textDocument/definition responses)) uri occurrences convert)))
    (when (or definition occurrences)
      (make-quiver-result
       :definition definition :references (remove definition occurrences)
       :uncacheable (cl-some (lambda (reply)
                              (eq (cdr reply) :quiver-request-failed))
                            responses)))))

(defun quiver-lsp--methods (definition highlights references fallback)
  "Choose request methods from advertised capabilities."
  (delq nil (list (when definition :textDocument/definition)
                  (cond (highlights :textDocument/documentHighlight)
                        ((and references fallback)
                         :textDocument/references)))))

(defun quiver-lsp--collect (methods dispatch deliver)
  "Collect asynchronous METHODS, delivering exactly once.
DISPATCH may return a transport cancellation function.  The returned
cancel function stops delivery and cancels only outstanding requests."
  (let ((responses nil) (finished nil) (remaining (length methods))
        (cancellations nil))
    (cl-labels ((complete (method value)
                  (unless (or finished (assq method responses))
                    (push (cons method value) responses)
                    (cl-decf remaining)
                    (when (= remaining 0)
                      (setq finished t)
                      (funcall deliver responses)))))
      (if (null methods)
          (progn (setq finished t) (funcall deliver nil))
        (dolist (method methods)
          (let ((key method))
            (condition-case nil
                (let ((cancel (funcall dispatch key
                                       (lambda (value) (complete key value)))))
                  (when (and (functionp cancel) (not (assq key responses)))
                    (push (cons key cancel) cancellations)))
              (error (complete key :quiver-request-failed)))))))
    (lambda ()
      (unless finished
        (setq finished t)
        (dolist (entry cancellations)
          (unless (assq (car entry) responses)
            (ignore-errors (funcall (cdr entry))))))
      (setq responses nil cancellations nil))))

(defun quiver-lsp--query-live-p (query context current-context)
  "Whether QUERY still identifies the same document revision and connection."
  (let ((buffer (quiver-query-buffer query)))
    (and (buffer-live-p buffer)
         (with-current-buffer buffer
           (and context
                (eq context (funcall current-context))
                (= (quiver-query-tick query) (buffer-chars-modified-tick)))))))

(defun quiver-lsp--request (query context methods params convert dispatch
                                  current-context status deliver)
  "Request binding information via an existing client.
DISPATCH receives METHOD, PARAMS and a completion callback.  It may return
a cancellation function.  CONVERT decodes ranges in the query buffer.
CURRENT-CONTEXT identifies the connection; STATUS receives diagnostics."
  (if (not methods)
      (progn (funcall status '(no-supported-methods)) (funcall deliver nil) nil)
    (let ((uri (quiver-lsp--get (quiver-lsp--get params :textDocument) :uri))
          (occurrence-method (cl-find-if
                              (lambda (method) (not (eq method :textDocument/definition)))
                              methods))
          (timer nil)
          (cancelled nil)
          (cancel nil))
      (cl-labels
          ((publish (responses)
             (setq timer nil)
             (unless cancelled
               (if (quiver-lsp--query-live-p query context current-context)
                   (with-current-buffer (quiver-query-buffer query)
                     (let ((result nil)
                           (details (list :methods methods)))
                       (condition-case err
                           (setq result (and (stringp uri)
                                             (quiver-lsp--normalize
                                              responses uri occurrence-method convert)))
                         (error (setq details (append details (list :error err)))))
                       (funcall status (append details (list :result result)))
                       (funcall deliver result)))
                 (funcall deliver nil)))))
        (funcall status (list :pending methods))
        (setq cancel
              (quiver-lsp--collect
               methods
               (lambda (method complete)
                 (funcall dispatch method (quiver-lsp--params-for-method params method)
                          complete))
               (lambda (responses)
                 ;; Leave the client process filter before updating GUI layers.
                 (unless cancelled
                   (setq timer (run-at-time 0 nil (lambda () (publish responses)))))))))
      (lambda ()
        (setq cancelled t)
        (funcall cancel)
        (when (timerp timer) (cancel-timer timer))))))

(provide 'quiver-lsp)
;;; quiver-lsp.el ends here
