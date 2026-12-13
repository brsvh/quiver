;;; quiver-lsp.el --- Shared LSP binding protocol -*- lexical-binding: t; -*-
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
;; Shared protocol normalization and asynchronous request handling.
;;; Code:
(require 'quiver-mode)

(defun quiver-lsp--object-p (value)
  "Return non-nil if VALUE is a JSON object represented as a plist or hash table."
  (or (hash-table-p value)
      (and (consp value) (keywordp (car value)))))

(defun quiver-lsp--get (object key)
  "Read KEY from OBJECT, an LSP plist or a JSON hash table."
  (cond ((hash-table-p object)
         (gethash (substring (symbol-name key) 1) object))
        ((quiver-lsp--object-p object) (plist-get object key))))

(defun quiver-lsp--items (value)
  "Normalize VALUE, an LSP array or singleton object, including null."
  (cond ((quiver-lsp--object-p value) (list value))
        ((vectorp value) (append value nil))
        ((proper-list-p value) value)))

(defun quiver-lsp--position (object)
  "Return OBJECT as a validated canonical LSP position plist, or nil."
  (let ((line (quiver-lsp--get object :line))
        (character (quiver-lsp--get object :character)))
    (when (and (natnump line) (natnump character))
      (list :line line :character character))))

(defun quiver-lsp--range (range decode encode &optional allow-empty)
  "Convert RANGE with DECODE (position to point) and ENCODE (point to position).
Verify both round trips to reject invalid or clamped coordinates, preserving
narrowing and point.  Both client callbacks receive canonical coordinates.
Non-nil ALLOW-EMPTY permits zero-width ranges."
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
  "Add the standard references context to PARAMS when METHOD requires it."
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

(defun quiver-lsp--file-uri-p (uri)
  "Whether URI can name an ordinary file, never a virtual document."
  (and (stringp uri) (string-prefix-p "file://" uri)))

(defun quiver-lsp--remote-converter (query uri-function synchronize convert)
  "Capture compatible documents before dispatching QUERY.
URI-FUNCTION, SYNCHRONIZE and CONVERT run in the target buffer, using
its own client connection and position codec.  Only exact URIs generated
by the client are indexed; never decode a server URI into a file path.
Ambiguous URIs are excluded.  Return a converter for later responses."
  (when (quiver-query-document-scope query)
    (let ((documents (make-hash-table :test #'equal))
          (ambiguous (make-hash-table :test #'equal)))
      (dolist (buffer quiver--managed-buffers)
        (when (and (buffer-live-p buffer)
                   (not (eq buffer (quiver-query-buffer query))))
          (with-current-buffer buffer
            (condition-case nil
                (when-let* ((snapshot (quiver-document-snapshot)))
                  (when (quiver--document-compatible-p snapshot query)
                    (save-excursion
                      (save-restriction
                        (widen)
                        (funcall synchronize)))
                    (let ((uri (funcall uri-function)))
                      (when (and (quiver-lsp--file-uri-p uri)
                                 (quiver--document-live-p snapshot))
                        (if (or (gethash uri documents) (gethash uri ambiguous))
                            (progn (remhash uri documents)
                                   (puthash uri t ambiguous))
                          (puthash uri snapshot documents))))))
              (error nil)))))
      (lambda (uri range allow-empty)
        (when-let* ((document (gethash uri documents)))
          (when (quiver--document-live-p document)
            (with-current-buffer (quiver-document-buffer document)
              (condition-case nil
                  (when (equal uri (funcall uri-function))
                    (when-let* ((positions (funcall convert range allow-empty)))
                      (make-quiver-location :document document :range positions)))
                (error nil)))))))))

(defun quiver-lsp--convert-location (location uri convert remote-convert allow-empty)
  "Convert LOCATION using the query URI or the captured remote converter."
  (when location
    (if (equal (car location) uri)
        (funcall convert (cadr location) allow-empty)
      (when (and remote-convert (quiver-lsp--file-uri-p (car location)))
        (funcall remote-convert (car location) (cadr location) allow-empty)))))

(defun quiver-lsp--occurrences (response method uri convert &optional remote-convert)
  "Convert occurrence RESPONSE for METHOD into validated semantic ranges.
Document highlights are local; workspace references may be qualified."
  (delete-dups
   (delq nil
         (mapcar (lambda (item)
                   (when (quiver-lsp--object-p item)
                     (if (eq method :textDocument/documentHighlight)
                         (funcall convert (quiver-lsp--get item :range) nil)
                       (quiver-lsp--convert-location (quiver-lsp--location item)
                                                    uri convert remote-convert nil))))
                 (quiver-lsp--items response)))))

(defun quiver-lsp--definition (response uri occurrences convert &optional remote-convert)
  "Find a unique definition, local or qualified, in RESPONSE.
Refine zero-width or broad definitions only with occurrences in the
same document at the same start.  Never guess among multiple targets,
including unknown or unavailable external targets."
  (let* ((items (quiver-lsp--items response))
         (locations (delete-dups (mapcar #'quiver-lsp--location items)))
         (location (and (= (length locations) 1) (car locations)))
         (endpoint (quiver-lsp--convert-location location uri convert remote-convert t)))
    (when endpoint
      (let* ((key (quiver--endpoint-key endpoint (current-buffer)))
             (buffer (car key))
             (range (cdr key))
             (same-start
              (cl-remove-if-not
               (lambda (item)
                 (let ((other (quiver--endpoint-key item (current-buffer))))
                   (and (eq (car key) (car other)) (= (cadr key) (cadr other)))))
               occurrences)))
        (cond ((member endpoint same-start) endpoint)
              ((= (length same-start) 1) (car same-start))
              ((and (null same-start) (< (car range) (cdr range))
                    (with-current-buffer buffer
                      (= (line-number-at-pos (car range))
                         (line-number-at-pos (cdr range)))))
               endpoint))))))

(defun quiver-lsp--normalize (responses uri occurrence-method convert &optional remote-convert)
  "Translate RESPONSES into a semantic result for URI.
Merge highlights and workspace references when both were requested.
REMOTE-CONVERT, when supplied, resolves only captured documents."
  (let* ((methods (delete-dups
                   (delq nil (list occurrence-method
                                   (when (assq :textDocument/documentHighlight responses)
                                     :textDocument/documentHighlight)
                                   (when (assq :textDocument/references responses)
                                     :textDocument/references)))))
         (occurrences (delete-dups
                       (apply #'append
                              (mapcar (lambda (method)
                                        (quiver-lsp--occurrences
                                         (cdr (assq method responses)) method uri convert
                                         remote-convert))
                                      methods))))
         (definition (quiver-lsp--definition
                      (cdr (assq :textDocument/definition responses)) uri occurrences
                      convert remote-convert)))
    (when (or definition occurrences)
      (make-quiver-result
       :definition definition :references (remove definition occurrences)
       :uncacheable (cl-some (lambda (reply)
                              (eq (cdr reply) :quiver-request-failed))
                            responses)))))

(defun quiver-lsp--methods (definition highlights references fallback &optional workspace)
  "Choose methods for supported DEFINITION, HIGHLIGHTS and REFERENCES.
By default use references only as FALLBACK for missing highlights.
WORKSPACE additionally requests references for cross-document coverage."
  (delq nil (list (when definition :textDocument/definition)
                  (when highlights :textDocument/documentHighlight)
                  (when (and references (or workspace (and (not highlights) fallback)))
                    :textDocument/references))))

(defun quiver-lsp--collect (methods dispatch deliver)
  "Collect asynchronous METHODS and call DELIVER exactly once.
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
  "Return non-nil if QUERY still identifies the same document revision.
Compare CONTEXT with the connection returned by CURRENT-CONTEXT."
  (let ((buffer (quiver-query-buffer query)))
    (and (buffer-live-p buffer)
         (with-current-buffer buffer
           (and context
                (eq context (funcall current-context))
                (= (quiver-query-tick query) (buffer-chars-modified-tick)))))))

(defun quiver-lsp--request (query context methods params convert dispatch
                                  current-context status deliver &optional remote-convert)
  "Request binding information for QUERY using CONTEXT and METHODS.
DISPATCH receives each method, PARAMS and a completion callback.  It may
return a cancellation function.  CONVERT decodes ranges in the query
buffer.  CURRENT-CONTEXT identifies the connection, STATUS receives
diagnostics, and DELIVER receives the normalized result.
REMOTE-CONVERT resolves qualified ranges captured before dispatch."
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
                                              responses uri occurrence-method convert
                                              remote-convert)))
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
