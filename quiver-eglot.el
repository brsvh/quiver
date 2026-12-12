;;; quiver-eglot.el --- Eglot semantic provider -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; Uses Eglot's existing connection and position encoding.  No second server.
;; The two private Eglot functions used for parameter construction and pending
;; change synchronization are isolated here (Emacs 30.2 / Eglot 1.17.30).
;;; Code:
(require 'quiver-mode)
(require 'eglot)
(require 'jsonrpc)

(defcustom quiver-eglot-request-timeout 3.0
  "Maximum seconds to wait for each asynchronous language-server request."
  :type 'number :group 'quiver)

(defcustom quiver-eglot-reference-fallback t
  "Use references when the server does not support document highlights.
Only current-document locations are retained.  This can be more expensive
than documentHighlight because the server may search the whole workspace."
  :type 'boolean :group 'quiver)

(defvar-local quiver-eglot--last-status nil)

(defun quiver-eglot--items (value)
  "Normalize an LSP array or singleton object, including null."
  (cond ((vectorp value) (append value nil))
        ((and (consp value) (keywordp (car value))) (list value))
        ((listp value) value)))

(defun quiver-eglot--position-p (value)
  (and (listp value)
       (natnump (plist-get value :line))
       (natnump (plist-get value :character))))

(defun quiver-eglot--position-matches-p (position lsp-position)
  "Reject clamped or otherwise invalid coordinates from the server."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char position)
      (and (= (1- (line-number-at-pos nil t)) (plist-get lsp-position :line))
           (= (funcall eglot-current-linepos-function)
              (plist-get lsp-position :character))))))

(defun quiver-eglot--range (range &optional allow-empty)
  "Convert server RANGE in the current buffer using Eglot's encoding.
Return nil for invalid, inaccessible or (unless ALLOW-EMPTY) empty ranges."
  (when (and (listp range)
             (quiver-eglot--position-p (plist-get range :start))
             (quiver-eglot--position-p (plist-get range :end)))
    (condition-case nil
        (let ((positions (eglot-range-region range)))
          (when (and (<= (point-min) (car positions) (cdr positions) (point-max))
                     (or allow-empty (< (car positions) (cdr positions)))
                     (quiver-eglot--position-matches-p (car positions) (plist-get range :start))
                     (quiver-eglot--position-matches-p (cdr positions) (plist-get range :end)))
            positions))
      (error nil))))

(defun quiver-eglot--location (item)
  "Extract (URI RANGE) from Location or LocationLink ITEM.
For links use the precise selection range, not the enclosing declaration."
  (when (listp item)
    (let ((uri (or (plist-get item :targetUri) (plist-get item :uri)))
          (range (or (plist-get item :targetSelectionRange) (plist-get item :range))))
      (when (and (stringp uri) range) (list uri range)))))

(defun quiver-eglot--occurrences (response method uri)
  "Convert local occurrence RESPONSE for METHOD into nonempty ranges."
  (delete-dups
   (delq nil
         (mapcar (lambda (item)
                   (when (listp item)
                     (if (eq method :textDocument/documentHighlight)
                         (quiver-eglot--range (plist-get item :range))
                       (let ((location (quiver-eglot--location item)))
                         (when (and location (equal (car location) uri))
                           (quiver-eglot--range (cadr location)))))))
                 (quiver-eglot--items response)))))

(defun quiver-eglot--definition (response uri occurrences)
  "Find a unique local definition, without guessing among multiple targets.
A zero-width or broad definition can be refined by an occurrence at the
same start.  Never infer a binding from a matching identifier spelling."
  (let* ((items (quiver-eglot--items response))
         (locations (delete-dups (mapcar #'quiver-eglot--location items)))
         (location (and (= (length locations) 1) (car locations))))
    (when (and location (equal (car location) uri))
      (when-let ((range (quiver-eglot--range (cadr location) t)))
        (let ((same-start (cl-remove-if-not
                           (lambda (item) (= (car item) (car range))) occurrences)))
          (cond ((member range same-start) range)
                ((= (length same-start) 1) (car same-start))
                ((and (null same-start) (< (car range) (cdr range))
                      (= (line-number-at-pos (car range))
                         (line-number-at-pos (cdr range)))) range)))))))

(defun quiver-eglot--normalize (responses uri occurrence-method)
  "Translate a set of asynchronous RESPONSES into a core semantic result."
  (let* ((occurrences (and occurrence-method
                           (quiver-eglot--occurrences
                            (cdr (assq occurrence-method responses)) occurrence-method uri)))
         (definition (quiver-eglot--definition
                      (cdr (assq :textDocument/definition responses)) uri occurrences)))
    (when (or definition occurrences)
      (make-quiver-result
       :definition definition :references (remove definition occurrences)
       :uncacheable (cl-some (lambda (reply)
                              (eq (cdr reply) :quiver-request-failed))
                            responses)))))

(defun quiver-eglot--methods (definition highlights references)
  "Choose request methods from advertised capabilities."
  (delq nil (list (when definition :textDocument/definition)
                  (cond (highlights :textDocument/documentHighlight)
                        ((and references quiver-eglot-reference-fallback)
                         :textDocument/references)))))

(defun quiver-eglot--collect (methods dispatch deliver)
  "Dispatch METHODS, collect replies in any order and DELIVER once.
DISPATCH takes a method and one-argument completion callback.  Errors and
timeouts are represented by a distinct failure marker so partial results
can be displayed without caching.  Return a logical cancel function;
Eglot's public async JSON-RPC API does not return a cancellable request ID."
  (let ((responses nil) (finished nil) (remaining (length methods)))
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
                (funcall dispatch key (lambda (value) (complete key value)))
              (error (complete key :quiver-request-failed)))))))
    (lambda () (setq finished t responses nil))))

(defun quiver-eglot--query-live-p (query server)
  "Whether QUERY still names the same managed document revision and SERVER."
  (let ((buffer (quiver-query-buffer query)))
    (and (buffer-live-p buffer)
         (with-current-buffer buffer
           (and (eglot-managed-p)
                (eq server (eglot-current-server))
                (= (quiver-query-tick query) (buffer-chars-modified-tick)))))))

(defun quiver-eglot--params (query)
  "Build textDocument/position parameters for QUERY.
Synchronize unsent edits before requesting locations.  Do not use the
current point of the process buffer or move point in the source buffer."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (quiver-query-position query))
      (eglot--signal-textDocument/didChange)
      (eglot--TextDocumentPositionParams))))

(defun quiver-eglot--send (server method params complete)
  "Send one asynchronous request; COMPLETE receives its result or a failure marker."
  (jsonrpc-async-request
   server method
   (if (eq method :textDocument/references)
       (append params '(:context (:includeDeclaration t)))
     params)
   :success-fn complete
   :error-fn (lambda (_error) (funcall complete :quiver-request-failed))
   :timeout-fn (lambda () (funcall complete :quiver-request-failed))
   :timeout quiver-eglot-request-timeout))

(defun quiver-eglot-provider (query deliver)
  "Semantic provider for a buffer already managed by Eglot.
Prefer local highlights over workspace references.  Definition and
occurrence requests run independently and may finish in either order."
  (with-current-buffer (quiver-query-buffer query)
    (let* ((server (and (eglot-managed-p) (eglot-current-server)))
           (methods (and server
                         (quiver-eglot--methods
                          (eglot-server-capable :definitionProvider)
                          (eglot-server-capable :documentHighlightProvider)
                          (eglot-server-capable :referencesProvider)))))
      (if (not methods)
          (progn
            (setq quiver-eglot--last-status '(no-supported-methods))
            (funcall deliver nil) nil)
        (let* ((params (quiver-eglot--params query))
               (uri (plist-get (plist-get params :textDocument) :uri))
               (occurrence-method (cl-find-if (lambda (method) (not (eq method :textDocument/definition))) methods))
               (timer nil)
               (cancelled nil)
               (cancel
                (quiver-eglot--collect
                 methods
                 (lambda (method complete)
                   (quiver-eglot--send server method params complete))
                 (lambda (responses)
                   ;; Leave the JSON-RPC process filter before updating GUI
                   ;; layers or running arbitrary consumer code.
                   (unless cancelled
                     (setq timer
                           (run-at-time
                            0 nil
                            (lambda ()
                              (setq timer nil)
                              (unless cancelled
                                (if (quiver-eglot--query-live-p query server)
                                    (with-current-buffer (quiver-query-buffer query)
                                      (let ((result
                                             (condition-case err
                                                 (prog1 (quiver-eglot--normalize responses uri occurrence-method)
                                                   (setq quiver-eglot--last-status (list :methods methods)))
                                               (error
                                                (setq quiver-eglot--last-status
                                                      (list :methods methods :error err))
                                                nil))))
                                        (setq quiver-eglot--last-status
                                              (append quiver-eglot--last-status (list :result result)))
                                        (funcall deliver result)))
                                  (funcall deliver nil)))))))))))
          (setq quiver-eglot--last-status (list :pending methods))
          (lambda ()
            (setq cancelled t)
            (funcall cancel)
            (when (timerp timer) (cancel-timer timer))))))))

(defun quiver-eglot--context ()
  "Identify the current Eglot connection for semantic cache invalidation."
  (and (eglot-managed-p) (eglot-current-server)))

(defun quiver-eglot--disconnect ()
  (unless (eglot-managed-p)
    (quiver-eglot-disable)))

;;;###autoload
(defun quiver-eglot-enable ()
  "Enable semantic arrows in the current Eglot-managed buffer."
  (interactive)
  (unless (eglot-managed-p) (user-error "Start Eglot in this buffer first"))
  (setq-local quiver-provider-function #'quiver-eglot-provider
              quiver-provider-context-function #'quiver-eglot--context)
  (add-hook 'eglot-managed-mode-hook #'quiver-eglot--disconnect nil t)
  (quiver-mode 1))

;;;###autoload
(defun quiver-eglot-disable ()
  "Remove this provider and its annotations, leaving other providers alone."
  (interactive)
  (remove-hook 'eglot-managed-mode-hook #'quiver-eglot--disconnect t)
  (when (eq quiver-provider-function #'quiver-eglot-provider)
    (quiver-mode -1)
    (kill-local-variable 'quiver-provider-function)
    (when (eq quiver-provider-context-function #'quiver-eglot--context)
      (kill-local-variable 'quiver-provider-context-function)))
  (setq quiver-eglot--last-status nil))

;;;###autoload
(defun quiver-eglot-setup ()
  "Hook for `eglot-managed-mode-hook'; respect existing custom providers."
  (if (eglot-managed-p)
      (when (or (null quiver-provider-function)
                (eq quiver-provider-function #'quiver-eglot-provider))
        (quiver-eglot-enable))
    (quiver-eglot-disable)))

(defun quiver-eglot-diagnostics ()
  "Describe the current provider's latest request and result."
  (interactive)
  (let ((status (format "Eglot binding arrows: %S" quiver-eglot--last-status)))
    (message "%s" status)
    status))

(provide 'quiver-eglot)
;;; quiver-eglot.el ends here
