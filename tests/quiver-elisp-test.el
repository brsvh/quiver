;;; quiver-elisp-test.el --- Optional Lisp provider tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'quiver-elisp)

(defmacro quiver-test--with-elisp (source &rest body)
  "Use an actual lexical Lisp buffer and the real Emacs 31 analyzer."
  `(progn
     (skip-unless (quiver-elisp-available-p))
     (with-temp-buffer
       (emacs-lisp-mode)
       (setq-local lexical-binding t)
       (insert ,source)
       ,@body)))

(defun quiver-test--elisp-ranges (token)
  "Return the written TOKEN ranges in this simple test fixture."
  (save-excursion
    (goto-char (point-min))
    (let (ranges)
      (while (re-search-forward
              (concat "\\_<" (regexp-quote token) "\\_>") nil t)
        (push (cons (match-beginning 0) (match-end 0)) ranges))
      (nreverse ranges))))

(defun quiver-test--elisp-result (range)
  "Request a binding at the first character of RANGE."
  (let ((result :not-delivered) (calls 0))
    (should-not
     (quiver-elisp-provider
      (make-quiver-query :buffer (current-buffer)
                         :position (car range)
                         :tick (buffer-chars-modified-tick))
      (lambda (value)
        (cl-incf calls)
        (setq result value))))
    (should (= calls 1))
    result))

(ert-deftest quiver-elisp-optional-provider-unavailable ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (cl-letf (((symbol-function 'quiver-elisp-available-p) (lambda () nil)))
      (quiver-elisp-setup)
      (should-not quiver-provider-function)
      (should-not quiver-mode)
      (should-error (quiver-elisp-enable) :type 'user-error)
      (should-not (quiver-test--elisp-result '(1 . 2))))))

(ert-deftest quiver-elisp-does-not-replace-another-provider ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (setq-local quiver-provider-function #'ignore)
    (setq-local quiver-provider-context-function #'ignore)
    (cl-letf (((symbol-function 'quiver-elisp-available-p) (lambda () t)))
      (quiver-elisp-setup)
      (quiver-elisp-disable)
      (should-error (quiver-elisp-enable) :type 'user-error)
      (should (eq quiver-provider-function #'ignore))
      (should (eq quiver-provider-context-function #'ignore)))))

(ert-deftest quiver-elisp-enable-and-disable-own-provider ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (cl-letf (((symbol-function 'quiver-elisp-available-p) (lambda () t)))
      (unwind-protect
          (progn
            (quiver-elisp-enable)
            (should quiver-mode)
            (should (eq quiver-provider-function #'quiver-elisp-provider))
            (should (eq quiver-provider-context-function #'quiver-elisp--context))
            (quiver-elisp-disable)
            (should-not quiver-mode)
            (should-not quiver-provider-function)
            (should-not quiver-provider-context-function))
        (quiver-elisp-disable)))))

(ert-deftest quiver-elisp-arguments-and-lexical-closure ()
  (quiver-test--with-elisp
   "(defun example (value) (lambda (delta) (+ value delta value)))"
   (let* ((values (quiver-test--elisp-ranges "value"))
          (deltas (quiver-test--elisp-ranges "delta"))
          (outer (quiver-test--elisp-result (nth 1 values)))
          (inner (quiver-test--elisp-result (nth 1 deltas))))
     (should (equal (quiver-result-definition outer) (car values)))
     (should (equal (quiver-result-references outer) (cdr values)))
     (should (equal (quiver-result-definition inner) (car deltas)))
     (should (equal (quiver-result-references inner) (cdr deltas))))))

(ert-deftest quiver-elisp-let-star-shadowing-and-writes ()
  (quiver-test--with-elisp
   "(let* ((value 1) (other value) (value (+ value other))) (setq value (+ value 1)) value)"
   (let* ((ranges (quiver-test--elisp-ranges "value"))
          (outer (quiver-test--elisp-result (nth 1 ranges)))
          (inner (quiver-test--elisp-result (nth 4 ranges))))
     (should (equal (quiver-result-definition outer) (nth 0 ranges)))
     (should (equal (quiver-result-references outer)
                    (list (nth 1 ranges) (nth 3 ranges))))
     (should (equal (quiver-result-definition inner) (nth 2 ranges)))
     (should (equal (quiver-result-references inner) (nthcdr 4 ranges))))))

(ert-deftest quiver-elisp-parallel-let-initializer-uses-outer-binding ()
  (quiver-test--with-elisp
   "(let ((value 1)) (let ((value (+ value 1))) value) value)"
   (let* ((ranges (quiver-test--elisp-ranges "value"))
          (outer (quiver-test--elisp-result (nth 2 ranges)))
          (inner (quiver-test--elisp-result (nth 3 ranges))))
     (should (equal (quiver-result-definition outer) (nth 0 ranges)))
     (should (equal (quiver-result-references outer)
                    (list (nth 2 ranges) (nth 4 ranges))))
     (should (equal (quiver-result-definition inner) (nth 1 ranges)))
     (should (equal (quiver-result-references inner) (list (nth 3 ranges)))))))

(ert-deftest quiver-elisp-local-function-is-not-global-or-variable ()
  (quiver-test--with-elisp
   "(let ((helper 1)) (cl-flet ((helper (value) (+ value 1))) (helper helper)))"
   (let* ((ranges (quiver-test--elisp-ranges "helper"))
          (function (quiver-test--elisp-result (nth 2 ranges)))
          (variable (quiver-test--elisp-result (nth 3 ranges))))
     (should (equal (quiver-result-definition function) (nth 1 ranges)))
     (should (equal (quiver-result-references function) (list (nth 2 ranges))))
     (should (equal (quiver-result-definition variable) (nth 0 ranges)))
     (should (equal (quiver-result-references variable) (list (nth 3 ranges)))))))

(ert-deftest quiver-elisp-ignores-global-and-quoted-or-comment-text ()
  (quiver-test--with-elisp
   "(defun example (value)\n  (list value 'value \"value\" global-name))\n;; value\n'(let ((value 1)) value)"
   (let ((ranges (quiver-test--elisp-ranges "value")))
     (should (quiver-test--elisp-result (nth 1 ranges)))
     (dolist (range (nthcdr 2 ranges))
       (should-not (quiver-test--elisp-result range)))
     (should-not (quiver-test--elisp-result
                  (car (quiver-test--elisp-ranges "global-name")))))))

(ert-deftest quiver-elisp-indented-forms-and-escaped-reader-symbols ()
  (quiver-test--with-elisp
   "  (let ((foo\\ bar 1)) (+ foo\\ bar foo\\ bar))"
   (let* ((start (save-excursion (goto-char (point-min))
                                 (search-forward "foo\\ bar")
                                 (- (point) 8)))
          (result (quiver-test--elisp-result (cons start (+ start 8)))))
     (should (equal (quiver-result-definition result) (cons start (+ start 8))))
     (should (= 2 (length (quiver-result-references result))))
     (dolist (range (quiver-result-references result))
       (should (equal (buffer-substring-no-properties (car range) (cdr range))
                      "foo\\ bar"))))))

(ert-deftest quiver-elisp-preserves-point-narrowing-text-and-undo ()
  (quiver-test--with-elisp
   "(let ((value 1)) (+ value value))"
   (buffer-enable-undo)
   (set-buffer-modified-p nil)
   (let* ((ranges (quiver-test--elisp-ranges "value"))
          (text (buffer-string))
          (undo buffer-undo-list))
     (narrow-to-region (caar (cdr ranges)) (point-max))
     (goto-char (point-max))
     (let ((before (point)) (lo (point-min)) (hi (point-max))
           (result (quiver-test--elisp-result (nth 1 ranges))))
       (should (equal (quiver-result-definition result) (car ranges)))
       (should (= before (point)))
       (should (= lo (point-min)))
       (should (= hi (point-max)))
       (should (eq undo buffer-undo-list))
       (should-not (buffer-modified-p)))
     (widen)
     (should (equal text (buffer-string))))))

(ert-deftest quiver-elisp-incomplete-or-oversized-form-fails-closed ()
  (quiver-test--with-elisp
   "(let ((value 1)) (+ value"
   (should-not (quiver-test--elisp-result
                (car (quiver-test--elisp-ranges "value"))))
   (insert "))")
   (let ((quiver-elisp-max-form-size 5))
     (should-not (quiver-test--elisp-result
                  (car (quiver-test--elisp-ranges "value")))))))

(ert-deftest quiver-elisp-special-or-dynamic-variables-are-not-lexical ()
  (quiver-test--with-elisp
   "(let ((case-fold-search nil) (value 1)) (list case-fold-search value))"
   (should-not (quiver-test--elisp-result
                (car (quiver-test--elisp-ranges "case-fold-search"))))
   (setq-local lexical-binding nil)
   (should-not (quiver-test--elisp-result
                (car (quiver-test--elisp-ranges "value"))))))

(ert-deftest quiver-elisp-normalization-rejects-ambiguous-or-generated-definitions ()
  (should-not (quiver-elisp--binding-result
               '((1 1 (1 . 3)) (2 5 (5 . 7)) (1 1 (9 . 11)) (2 5 (9 . 11))) 9))
  (let ((result (quiver-elisp--binding-result
                 '((1 1 (1 . 3)) (2 5 (5 . 7)) (1 1 (9 . 11))
                   (2 5 (9 . 11)) (1 1 (13 . 15))) 1)))
    (should (equal '(1 . 3) (quiver-result-definition result)))
    (should (equal '((13 . 15)) (quiver-result-references result))))
  (should-not (quiver-elisp--binding-result
               '(((gen . 1) nil (1 . 3)) ((gen . 1) nil (5 . 7))) 1))
  (should-not (quiver-elisp--binding-result '((1 1 (5 . 7))) 5)))

(ert-deftest quiver-elisp-rejects-stale-buffer-tick ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (let ((query (make-quiver-query :buffer (current-buffer)
                                    :position 1 :tick (buffer-chars-modified-tick))))
      (insert "changed")
      (cl-letf (((symbol-function 'quiver-elisp-available-p) (lambda () t))
                ((symbol-function 'quiver-elisp--analyze)
                 (lambda (_) (ert-fail "Analyzed a stale snapshot"))))
        (let ((result :pending))
          (quiver-elisp-provider query (lambda (value) (setq result value)))
          (should-not result))))))
