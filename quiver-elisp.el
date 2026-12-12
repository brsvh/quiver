;;; quiver-elisp.el --- Native Emacs Lisp semantic provider -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; Optional adapter for Emacs 31's elisp-scope.  Never vendor or require
;; the analyzer at load time, so the rest of Quiver works on Emacs 30.
;;; Code:

(require 'quiver-mode)

(declare-function elisp-scope-analyze-form "elisp-scope" (callback &optional stream))

(defcustom quiver-elisp-max-form-size 65536
  "Maximum size in characters of a top-level form to analyze.
The analysis runs synchronously after Quiver's normal input debounce.
Very large or incomplete forms are skipped."
  :type 'natnum
  :group 'quiver)

(defun quiver-elisp-available-p ()
  "Return non-nil when Emacs supplies the required semantic analyzer."
  (condition-case nil
      (and (require 'elisp-scope nil t)
           (fboundp 'elisp-scope-analyze-form))
    (error nil)))

(defun quiver-elisp--form-bounds (position)
  "Return the bounds of the enclosing complete top-level form.
POSITION must be in code rather than in a comment or string.  Keep
reader prefixes so a quoted form is not mistaken for evaluated code.
The caller widens the buffer before finding bounds."
  (when (and (<= (point-min) position) (< position (point-max)))
    (let* ((state (syntax-ppss position))
           (opening (car (nth 9 state))))
      (when (and opening (not (nth 3 state)) (not (nth 4 state)))
        (save-excursion
          (goto-char opening)
          (backward-prefix-chars)
          (let* ((start (point))
                 (parse-sexp-ignore-comments t)
                 (end (scan-sexps start 1)))
            (when (and end (<= start position) (< position end)
                       (<= (- end start) quiver-elisp-max-form-size))
              (cons start end))))))))

(defun quiver-elisp--symbol-range (position symbol bounds)
  "Verify that SYMBOL is actually written at POSITION within BOUNDS.
Use the Lisp reader, as Emacs's semantic fontifier does, rather than
guessing the length from the interned symbol's name (reader escapes
and symbol shorthands can change the written spelling)."
  (when (and (integerp position) (symbolp symbol)
             (<= (car bounds) position) (< position (cdr bounds)))
    (save-excursion
      (goto-char position)
      ;; Reject whitespace, strings, lists and comments as symbol starts.
      (when (memq (char-syntax (char-after)) '(119 95 92))
        (let ((state (syntax-ppss position)))
          (unless (or (nth 3 state) (nth 4 state))
            (goto-char position)
            (condition-case nil
                (let ((read-circle nil))
                  (when (and (eq (read (current-buffer)) symbol)
                             (< position (point)) (<= (point) (cdr bounds)))
                    (cons position (point))))
              (error nil))))))))

(defun quiver-elisp--local-role-p (role symbol)
  "Whether ROLE denotes a written local binding that Quiver supports.
Do not imply lexical identity for dynamically scoped variable bindings."
  (or (memq role '(function macro))
      (and lexical-binding
           (memq role '(binding-variable bound-variable))
           (not (special-variable-p symbol)))))

(defun quiver-elisp--binding-result (events position)
  "Normalize EVENTS (ID DEF RANGE) from one analyzer invocation.
IDs are meaningful only within that invocation.  A written definition
must exist, and a source token reported with conflicting IDs is omitted."
  (let ((ids-at (make-hash-table :test 'equal))
        (groups (make-hash-table :test 'equal))
        selected)
    (dolist (event events)
      (pcase-let ((`(,id ,_ ,range) event))
        (cl-pushnew id (gethash range ids-at) :test #'equal)
        (push event (gethash id groups))
        (when (quiver--contains-p range position)
          (cl-pushnew id selected :test #'equal))))
    (when (= (length selected) 1)
      (let* ((id (car selected))
             (group (gethash id groups))
             (definitions (delete-dups (mapcar #'cadr group)))
             (ranges
              (sort
               (delete-dups
                (cl-loop for event in group
                         for range = (nth 2 event)
                         when (= (length (gethash range ids-at)) 1)
                         collect range))
               (lambda (a b) (< (car a) (car b)))))
             (definition
              (and (= (length definitions) 1)
                   (integerp (car definitions))
                   (cl-find (car definitions) ranges :key #'car :test #'=))))
        (when (and definition
                   (cl-some (lambda (range) (quiver--contains-p range position))
                            ranges))
          (make-quiver-result :definition definition
                              :references (remove definition ranges)))))))

(defun quiver-elisp--analyze (position)
  "Find the written local binding at POSITION using Emacs's own analyzer.
Do not widen the analyzer's macro trust policy, evaluate buffer forms or
load the code being inspected.  Preserve point, narrowing and match data."
  (save-match-data
    (save-excursion
      (save-restriction
        (widen)
        (when-let ((bounds (quiver-elisp--form-bounds position)))
          (let ((events nil)
                ;; Circular reader data has no useful written scope here.
                (read-circle nil))
            (goto-char (car bounds))
            (elisp-scope-analyze-form
             (lambda (role pos symbol id def)
               (when (and id (quiver-elisp--local-role-p role symbol))
                 (when-let ((range (quiver-elisp--symbol-range pos symbol bounds)))
                   (push (list id def range) events)))))
            ;; The reader and syntax parser must agree about the form.
            (when (= (point) (cdr bounds))
              (quiver-elisp--binding-result events position))))))))

(defun quiver-elisp-provider (query deliver)
  "Deliver a local Emacs Lisp binding for QUERY, or nil, exactly once.
This synchronous provider runs after the controller's normal debounce.
No server is needed.  Incomplete forms and analyzer errors fail closed."
  (let ((buffer (quiver-query-buffer query)))
    (funcall deliver
             (and (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (and (quiver-elisp-available-p)
                         (equal (quiver-query-tick query)
                                (buffer-chars-modified-tick))
                         (condition-case nil
                             (quiver-elisp--analyze (quiver-query-position query))
                           (error nil)))))))
  nil)

(defun quiver-elisp--context ()
  "Invalidate cached local variable results if lexical binding changes."
  (and lexical-binding t))

;;;###autoload
(defun quiver-elisp-enable ()
  "Use Emacs's built-in Lisp scope analyzer in the current buffer.
Do not replace an existing semantic provider."
  (interactive)
  (unless (derived-mode-p 'emacs-lisp-mode 'lisp-interaction-mode)
    (user-error "Quiver's Lisp provider requires an Emacs Lisp buffer"))
  (unless (quiver-elisp-available-p)
    (user-error "Quiver's Lisp provider requires elisp-scope (Emacs 31 or newer)"))
  (unless (or (null quiver-provider-function)
              (eq quiver-provider-function #'quiver-elisp-provider))
    (user-error "A different Quiver provider is already active"))
  (setq-local quiver-provider-function #'quiver-elisp-provider
              quiver-provider-context-function #'quiver-elisp--context)
  (quiver-mode 1))

;;;###autoload
(defun quiver-elisp-disable ()
  "Disable only the built-in Lisp provider, leaving other providers alone."
  (interactive)
  (when (eq quiver-provider-function #'quiver-elisp-provider)
    (quiver-mode -1)
    (kill-local-variable 'quiver-provider-function)
    (when (eq quiver-provider-context-function #'quiver-elisp--context)
      (kill-local-variable 'quiver-provider-context-function))))

;;;###autoload
(defun quiver-elisp-setup ()
  "Mode hook enabling the optional Lisp provider when available.
On older Emacs versions or with another provider, do nothing."
  (when (and (derived-mode-p 'emacs-lisp-mode 'lisp-interaction-mode)
             (or (null quiver-provider-function)
                 (eq quiver-provider-function #'quiver-elisp-provider))
             (quiver-elisp-available-p))
    (quiver-elisp-enable)))

;;;###autoload
(defun quiver-elisp-demo ()
  "Show real local scope analysis in an editable Lisp buffer."
  (interactive)
  (unless (quiver-elisp-available-p)
    (user-error "This demo requires elisp-scope (Emacs 31 or newer)"))
  (let ((buffer (generate-new-buffer "*quiver-elisp-demo*")))
    (switch-to-buffer buffer)
    (emacs-lisp-mode)
    (setq-local lexical-binding t)
    (insert ";; -*- lexical-binding: t; -*-\n"
            ";; Move point or hover over value, result, or adjust.\n"
            ";; The inner result is independent of the outer binding.\n\n"
            "(defun quiver-example (value)\n"
            "  (let* ((result (* value 2))\n"
            "         (adjust (lambda (delta) (+ result delta))))\n"
            "    (list result\n"
            "          (funcall adjust value)\n"
            "          (let ((result 10))\n"
            "            (setq result (+ result 1))\n"
            "            result)\n"
            "          result)))\n")
    (goto-char (point-min))
    (search-forward "(result ")
    (backward-char 4)
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (quiver-elisp-enable)))

(provide 'quiver-elisp)
;;; quiver-elisp.el ends here
