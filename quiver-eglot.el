;;; quiver-eglot.el --- Eglot semantic provider -*- lexical-binding: t; -*-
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
;; Uses Eglot's existing connection and position encoding.  No second server.
;; The two private Eglot functions used for parameter construction and pending
;; change synchronization are isolated here (Emacs 30.2 / Eglot 1.17.30).
;;; Code:
(require 'quiver-lsp)
(require 'eglot)
(require 'jsonrpc)

(defcustom quiver-eglot-request-timeout 3.0
  "Maximum seconds to wait for each asynchronous language-server request."
  :type 'number :group 'quiver)

(defcustom quiver-eglot-reference-fallback t
  "Use references when the server does not support document highlights.
In window connection scope only current-document locations are retained.
Frame scope explicitly requests workspace references when supported."
  :type 'boolean :group 'quiver)

(defvar-local quiver-eglot--last-status nil)

(defun quiver-eglot--range (range &optional allow-empty)
  "Decode RANGE with Eglot's negotiated position encoding.
Non-nil ALLOW-EMPTY permits a zero-width definition."
  (quiver-lsp--range
   range
   (lambda (position)
     (car (eglot-range-region (list :start position :end position))))
   (lambda (point)
     (save-excursion
       (goto-char point)
       (list :line (1- (line-number-at-pos nil t))
             :character (funcall eglot-current-linepos-function))))
   allow-empty))

(defun quiver-eglot--query-live-p (query server)
  "Return non-nil if QUERY still belongs to the same live SERVER."
  (quiver-lsp--query-live-p query server #'quiver-eglot--context))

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
  "Send METHOD with PARAMS on SERVER's existing JSON-RPC connection.
Call COMPLETE with the reply or failure marker."
  (jsonrpc-async-request
   server method params
   :success-fn complete
   :error-fn (lambda (_error) (funcall complete :quiver-request-failed))
   :timeout-fn (lambda () (funcall complete :quiver-request-failed))
   :timeout quiver-eglot-request-timeout)
  ;; The public JSON-RPC async API does not return a cancellation ID.
  nil)

(defun quiver-eglot-provider (query deliver)
  "Request semantic information for QUERY from its managed Eglot buffer.
Call DELIVER with a normalized result and return a cancellation function
when requests are outstanding."
  (with-current-buffer (quiver-query-buffer query)
    (let* ((server (quiver-eglot--context))
           (methods (and server
                         (quiver-lsp--methods
                          (eglot-server-capable :definitionProvider)
                          (eglot-server-capable :documentHighlightProvider)
                          (eglot-server-capable :referencesProvider)
                          quiver-eglot-reference-fallback
                          (quiver-query-document-scope query)))))
      (quiver-lsp--request
       query server methods (and methods (quiver-eglot--params query))
       #'quiver-eglot--range
       (lambda (method params complete) (quiver-eglot--send server method params complete))
       #'quiver-eglot--context
       (lambda (value) (setq quiver-eglot--last-status value))
       deliver
       (and methods
            (quiver-lsp--remote-converter
             query
             (lambda () (quiver-lsp--get (eglot--TextDocumentIdentifier) :uri))
             #'eglot--signal-textDocument/didChange
             #'quiver-eglot--range))))))

(defun quiver-eglot--context ()
  "Identify the current Eglot connection for semantic cache invalidation."
  (and (eglot-managed-p) (eglot-current-server)))

(defun quiver-eglot--disconnect ()
  "Disable the Eglot provider when its managed buffer disconnects."
  (unless (eglot-managed-p)
    (quiver-eglot-disable)))

;;;###autoload
(defun quiver-eglot-enable ()
  "Enable semantic arrows in the current Eglot-managed buffer."
  (interactive)
  (unless (eglot-managed-p) (user-error "Start Eglot in this buffer first"))
  (setq-local quiver-provider-function #'quiver-eglot-provider
              quiver-provider-context-function #'quiver-eglot--context
              quiver--provider-document-aware t)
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
    (kill-local-variable 'quiver--provider-document-aware)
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
