;;; quiver-lsp-mode.el --- Optional lsp-mode semantic provider -*- lexical-binding: t; -*-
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
;; Reuse lsp-mode's existing connection without loading it as a dependency.
;; Client-private APIs are confined here (inspected lsp-mode 10.0.0).
;;; Code:
(require 'quiver-lsp)

(defvar lsp-managed-mode)
(defvar lsp--buffer-workspaces)
(defvar lsp--cur-workspace)
(defvar lsp--virtual-buffer)
(defvar lsp--position-column-function)
(defvar lsp--move-to-column-function)
(declare-function lsp-feature? "ext:lsp-mode" (method))
(declare-function lsp--workspace-server-capabilities "ext:lsp-mode" (workspace))
(declare-function lsp--workspace-status "ext:lsp-mode" (workspace))
(declare-function lsp--buffer-uri "ext:lsp-mode" ())
(declare-function lsp--point-to-position "ext:lsp-mode" (point))
(declare-function lsp--line-character-to-point "ext:lsp-mode" (line character))
(declare-function lsp--flush-delayed-changes "ext:lsp-mode" ())
(declare-function lsp-request-async "ext:lsp-mode" (method params callback &rest args))
(declare-function lsp-cancel-request-by-token "ext:lsp-mode" (token))
(declare-function lsp--utf-16-column "ext:lsp-mode" ())
(declare-function lsp--utf-32-column "ext:lsp-mode" ())
(declare-function lsp--utf-8-column "ext:lsp-mode" ())
(declare-function lsp--move-to-utf-16-column "ext:lsp-mode" (column))
(declare-function lsp--move-to-utf-32-column "ext:lsp-mode" (column))
(declare-function lsp--move-to-utf-8-column "ext:lsp-mode" (column))

(defcustom quiver-lsp-mode-request-timeout 3.0
  "Maximum seconds to wait for each lsp-mode asynchronous request."
  :type 'number :group 'quiver)

(defcustom quiver-lsp-mode-reference-fallback t
  "Use references when document highlights are unsupported.
Frame connection scope explicitly requests workspace references when supported."
  :type 'boolean :group 'quiver)

(defvar-local quiver-lsp-mode--last-status nil)

(defun quiver-lsp-mode--context ()
  "Return the single initialized workspace for an ordinary managed buffer.
Do not combine answers from different servers or guess virtual coordinates."
  (when (and (bound-and-true-p lsp-managed-mode)
             (not (bound-and-true-p lsp--virtual-buffer))
             (boundp 'lsp--buffer-workspaces)
             (consp lsp--buffer-workspaces)
             (null (cdr lsp--buffer-workspaces)))
    (let ((workspace (car lsp--buffer-workspaces)))
      (and (eq (lsp--workspace-status workspace) 'initialized) workspace))))

(defun quiver-lsp-mode--encoding-functions (workspace)
  "Use WORKSPACE's advertised encoding, defaulting to LSP's UTF-16.
lsp-mode 10 supplies all three codecs, but its buffer default can be
UTF-32 when the server omits positionEncoding.  Bind the codec only for
our conversions; never change the client's buffer-local settings."
  (pcase (quiver-lsp--get (lsp--workspace-server-capabilities workspace)
                          :positionEncoding)
    ("utf-8" (cons #'lsp--utf-8-column #'lsp--move-to-utf-8-column))
    ("utf-32" (cons #'lsp--utf-32-column #'lsp--move-to-utf-32-column))
    ((or "utf-16" 'nil)
     (cons #'lsp--utf-16-column #'lsp--move-to-utf-16-column))
    (_ nil)))

(defun quiver-lsp-mode--methods (workspace &optional documents)
  "Return supported methods for WORKSPACE, including DOCUMENTS if requested."
  (let ((lsp--cur-workspace workspace))
    (quiver-lsp--methods
     (lsp-feature? "textDocument/definition")
     (lsp-feature? "textDocument/documentHighlight")
     (lsp-feature? "textDocument/references")
     quiver-lsp-mode-reference-fallback documents)))

(defun quiver-lsp-mode--params (query workspace codec)
  "Flush pending edits for WORKSPACE and build parameters at QUERY's point.
CODEC supplies the negotiated position conversion functions."
  (let ((lsp--cur-workspace workspace))
    (save-excursion
      (save-restriction
        (widen)
        (lsp--flush-delayed-changes)
        (let ((lsp--position-column-function (car codec))
              (lsp--move-to-column-function (cdr codec)))
          (list :textDocument (list :uri (lsp--buffer-uri))
                :position (lsp--point-to-position (quiver-query-position query))))))))

(defun quiver-lsp-mode--range (range codec &optional allow-empty)
  "Decode RANGE with CODEC; allow zero width if ALLOW-EMPTY is non-nil."
  (let ((lsp--position-column-function (car codec))
        (lsp--move-to-column-function (cdr codec)))
    (quiver-lsp--range
     range
     (lambda (position)
       (lsp--line-character-to-point (plist-get position :line)
                                    (plist-get position :character)))
     #'lsp--point-to-position allow-empty)))

(defun quiver-lsp-mode--send (workspace method params complete)
  "Dispatch METHOD with PARAMS in WORKSPACE and call COMPLETE once.
Use a unique request token and a bounded lifetime.  Return a cancellation
function.  The shared collector discards late replies."
  (let ((token (make-symbol "quiver-lsp-request"))
        (timer nil)
        (finished nil))
    (cl-labels ((finish (value)
                  (unless finished
                    (setq finished t)
                    (when (timerp timer) (cancel-timer timer))
                    (funcall complete value)))
                (abort ()
                  (unless finished
                    (setq finished t)
                    (when (timerp timer) (cancel-timer timer))
                    (ignore-errors (lsp-cancel-request-by-token token)))))
      (setq timer
            (run-at-time quiver-lsp-mode-request-timeout nil
                         (lambda ()
                           (unless finished
                             (abort)
                             (funcall complete :quiver-request-failed)))))
      (condition-case nil
          (let ((lsp--cur-workspace workspace))
            (lsp-request-async
             (quiver-lsp--method-name method) params #'finish
             :mode 'detached
             :cancel-token token
             :error-handler (lambda (_) (finish :quiver-request-failed))
             :cancel-handler (lambda () (finish :quiver-request-failed))))
        (error (unless finished (abort) (funcall complete :quiver-request-failed))))
      #'abort)))

(defun quiver-lsp-mode-provider (query deliver)
  "Request semantic information for QUERY in its lsp-mode managed buffer.
Call DELIVER with the result and return a cancellation function when pending."
  (with-current-buffer (quiver-query-buffer query)
    (let* ((workspace (quiver-lsp-mode--context))
           (codec (and workspace (quiver-lsp-mode--encoding-functions workspace)))
           (methods (and codec (quiver-lsp-mode--methods
                                workspace (quiver-query-document-scope query)))))
      (quiver-lsp--request
       query workspace methods (and methods (quiver-lsp-mode--params query workspace codec))
       (lambda (range allow-empty) (quiver-lsp-mode--range range codec allow-empty))
       (lambda (method params complete)
         (quiver-lsp-mode--send workspace method params complete))
       #'quiver-lsp-mode--context
       (lambda (value) (setq quiver-lsp-mode--last-status value))
       deliver
       (and methods
            (quiver-lsp--remote-converter
             query
             (lambda () (let ((lsp--cur-workspace workspace)) (lsp--buffer-uri)))
             (lambda () (let ((lsp--cur-workspace workspace)) (lsp--flush-delayed-changes)))
             (lambda (range allow-empty)
               (when-let* ((target-workspace (quiver-lsp-mode--context))
                           (target-codec (quiver-lsp-mode--encoding-functions target-workspace)))
                 (quiver-lsp-mode--range range target-codec allow-empty)))))))))

(defun quiver-lsp-mode--available-p ()
  "Return non-nil when the installed client has the required APIs."
  (cl-every #'fboundp
            '(lsp--utf-16-column lsp--utf-8-column lsp--utf-32-column
              lsp--move-to-utf-16-column lsp--move-to-utf-8-column
              lsp--move-to-utf-32-column lsp--line-character-to-point
              lsp--point-to-position lsp--flush-delayed-changes
              lsp--workspace-status lsp--workspace-server-capabilities
              lsp--buffer-uri lsp-feature? lsp-request-async
              lsp-cancel-request-by-token)))

;;;###autoload
(defun quiver-lsp-mode-enable ()
  "Enable arrows in a buffer already managed by lsp-mode.
A different Quiver provider is never replaced automatically."
  (interactive)
  (unless (bound-and-true-p lsp-managed-mode)
    (user-error "Start lsp-mode in this buffer first"))
  (unless (quiver-lsp-mode--available-p)
    (user-error "Quiver's lsp-mode adapter requires the position codecs from lsp-mode 10"))
  (unless (or (null quiver-provider-function)
              (eq quiver-provider-function #'quiver-lsp-mode-provider))
    (user-error "A different Quiver provider is already active"))
  (setq-local quiver-provider-function #'quiver-lsp-mode-provider
              quiver-provider-context-function #'quiver-lsp-mode--context
              quiver--provider-document-aware t)
  ;; Separate disconnect hook: the setup hook may be registered globally.
  (add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode--disconnect nil t)
  (quiver-mode 1))

(defun quiver-lsp-mode--disconnect ()
  "Disable the lsp-mode provider when its managed buffer disconnects."
  (unless (bound-and-true-p lsp-managed-mode)
    (quiver-lsp-mode-disable)))

;;;###autoload
(defun quiver-lsp-mode-disable ()
  "Remove only the lsp-mode provider and its annotations."
  (interactive)
  (remove-hook 'lsp-managed-mode-hook #'quiver-lsp-mode--disconnect t)
  (when (eq quiver-provider-function #'quiver-lsp-mode-provider)
    (quiver-mode -1)
    (kill-local-variable 'quiver-provider-function)
    (kill-local-variable 'quiver--provider-document-aware)
    (when (eq quiver-provider-context-function #'quiver-lsp-mode--context)
      (kill-local-variable 'quiver-provider-context-function)))
  (setq quiver-lsp-mode--last-status nil))

;;;###autoload
(defun quiver-lsp-mode-setup ()
  "Hook for lsp-managed-mode-hook, respecting other providers."
  (if (bound-and-true-p lsp-managed-mode)
      (when (and (or (null quiver-provider-function)
                     (eq quiver-provider-function #'quiver-lsp-mode-provider))
                 (quiver-lsp-mode--available-p))
        (quiver-lsp-mode-enable))
    (quiver-lsp-mode-disable)))

;;;###autoload
(defun quiver-lsp-mode-diagnostics ()
  "Report the adapter's last request and current single-workspace eligibility."
  (interactive)
  (let ((status (format "lsp-mode binding arrows: %S; eligible: %s"
                        quiver-lsp-mode--last-status
                        (if (quiver-lsp-mode--context) "yes" "no"))))
    (message "%s" status)
    status))

(provide 'quiver-lsp-mode)
;;; quiver-lsp-mode.el ends here
