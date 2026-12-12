;;; quiver-mock.el --- Deterministic semantic demonstration -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Code:
(require 'quiver-mode)

(defvar-local quiver-mock--bindings nil)
(defvar-local quiver-mock--tick nil)

(defun quiver-mock-provider (query deliver)
  "Return an explicitly supplied binding from an unchanged fixture.
This is a test double, not a Scheme parser or a textual search provider."
  (with-current-buffer (quiver-query-buffer query)
    (funcall deliver
             (when (equal quiver-mock--tick (quiver-query-tick query))
               (cl-find-if (lambda (binding)
                             (quiver--result-contains-p binding
                                                                (quiver-query-position query)))
                           quiver-mock--bindings))))
  nil)

;;;###autoload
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

(provide 'quiver-mock)
;;; quiver-mock.el ends here
