;;; quiver-mock.el --- Deterministic semantic demonstration -*- lexical-binding: t; -*-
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
;; Deterministic demonstrations for the renderer and semantic controller.
;;; Code:
(require 'quiver-mode)

(defvar-local quiver-mock--bindings nil)
(defvar-local quiver-mock--tick nil)

(defun quiver-mock-provider (query deliver)
  "Call DELIVER with a fixture binding for QUERY if the text is unchanged.
This is a test double, not a Scheme parser or a textual search provider."
  (with-current-buffer (quiver-query-buffer query)
    (funcall deliver
             (when (equal quiver-mock--tick (quiver-query-tick query))
               (cl-find-if (lambda (binding)
                             (quiver--result-contains-p binding
                                                                (quiver-query-position query)))
                           quiver-mock--bindings))))
  nil)

(defun quiver-semantic-demo ()
  "Demonstrate semantic selection using two independent fixture bindings."
  (interactive)
  (require 'scheme)
  (let ((buffer (generate-new-buffer "*quiver-semantic-demo*")))
    (switch-to-buffer buffer)
    (scheme-mode)
    (insert ";; Move point onto result or x, then onto unrelated text.\n"
            ";; The two result bindings are unrelated.\n"
            ";; The fixture is read-only; real providers will handle edits.\n\n")
    ;; Build ranges while inserting tokens, so identities are explicit even
    ;; when different bindings share exactly the same spelling.
    (let ((groups (make-hash-table :test 'eq)))
      (cl-labels ((token (identity spelling)
                    (let ((start (point)))
                      (insert spelling)
                      (push (cons start (point)) (gethash identity groups)))))
        (insert "(define (calculate ") (token 'x "x") (insert ")\n  (let ((")
        (token 'outer "result") (insert " (* ") (token 'x "x") (insert " 2)))\n    (+ ")
        (token 'outer "result") (insert "\n       (let ((") (token 'inner "result")
        (insert " 10))\n         (+ ") (token 'inner "result") (insert " ")
        (token 'inner "result") (insert "))\n       ") (token 'outer "result") (insert ")))\n\n"))
      (maphash (lambda (_ ranges)
                 (let ((ordered (nreverse ranges)))
                   (push (make-quiver-result :definition (car ordered) :references (cdr ordered))
                         quiver-mock--bindings)))
               groups))
    (dotimes (i 60) (insert (format ";; Scroll test %02d\n" (1+ i))))
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil
          quiver-mock--tick (buffer-chars-modified-tick)
          quiver-provider-function #'quiver-mock-provider
          buffer-read-only t)
    (goto-char (point-min))
    (search-forward "(calculate ")
    (search-forward "result")
    (backward-char 3)
    (quiver-mode 1)))

(defun quiver-routing-demo ()
  "Open a deterministic dense-binding fixture for comparing arrow routing.
No language server or evaluation of the Scheme source is required."
  (interactive)
  (require 'scheme)
  (let ((buffer (generate-new-buffer "*quiver-routing-demo*"))
        definition references)
    (switch-to-buffer buffer)
    (scheme-mode)
    (insert ";; Dense binding: compare adaptive and classic routing.\n"
            ";; M-: (setq quiver-routing 'classic) RET, then M-x quiver-refresh.\n"
            ";; Try adaptive again, narrow the window, or lower quiver-max-arrows.\n\n")
    (cl-labels ((token (&optional defining)
                  (let ((start (point)))
                    (insert "result")
                    (if defining
                        (setq definition (cons start (point)))
                      (push (cons start (point)) references)))))
      (insert "(define (earlier)\n  (+ ") (token) (insert " ") (token)
      (insert " (* 2 ") (token) (insert ")))\n\n")
      (insert "(define ") (token t) (insert " 10)\n\n")
      (insert "(define (later x)\n  (list ") (token)
      (insert " (+ x ") (token) (insert ")\n        ") (token)
      (insert " (* ") (token) (insert " ") (token) (insert ")\n        ")
      (token) (insert " (+ 1 ") (token) (insert ")))\n\n")
      (insert "(display ") (token) (insert ")\n"))
    (setq quiver-mock--bindings
          (list (make-quiver-result :definition definition
                                    :references (nreverse references)))
          quiver-mock--tick (buffer-chars-modified-tick)
          quiver-provider-function #'quiver-mock-provider
          buffer-read-only t)
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (goto-char (car definition))
    (quiver-mode 1)))

(provide 'quiver-mock)
;;; quiver-mock.el ends here
