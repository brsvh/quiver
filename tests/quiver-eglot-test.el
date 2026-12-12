;;; quiver-eglot-test.el --- Eglot adapter tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'quiver-eglot)

(defun quiver-test--normalize (responses uri method)
  (quiver-lsp--normalize responses uri method #'quiver-eglot--range))
(defun quiver-test--definition (response uri occurrences)
  (quiver-lsp--definition response uri occurrences #'quiver-eglot--range))
(defun quiver-test--occurrences (response method uri)
  (quiver-lsp--occurrences response method uri #'quiver-eglot--range))
(defun quiver-test--methods (definition highlights references)
  (quiver-lsp--methods definition highlights references quiver-eglot-reference-fallback))

(defconst quiver-test--uri "file:///tmp/quiver-example.py")
(defconst quiver-test--external-uri "file:///tmp/external.py")

(defun quiver-test--lsp-range (start end &optional line)
  (list :start (list :line (or line 0) :character start)
        :end (list :line (or line 0) :character end)))

(defun quiver-test--location (start end &optional uri)
  (list :uri (or uri quiver-test--uri)
        :range (quiver-test--lsp-range start end)))

(defun quiver-test--highlight (start end)
  (list :range (quiver-test--lsp-range start end) :kind 1))

(defmacro quiver-test--eglot-buffer (&rest body)
  `(with-temp-buffer
     (let ((eglot-current-linepos-function #'eglot-utf-16-linepos)
           (eglot-move-to-linepos-function #'eglot-move-to-utf-16-linepos))
       (insert "foo foo bar")
       ,@body)))

(ert-deftest quiver-eglot-normalizes-local-definition-and-highlights ()
  (quiver-test--eglot-buffer
   (let* ((response (list (cons :textDocument/definition (quiver-test--location 0 3))
                          (cons :textDocument/documentHighlight
                                (vector (quiver-test--highlight 0 3)
                                        (quiver-test--highlight 4 7)
                                        (quiver-test--highlight 4 7)))))
          (result (quiver-test--normalize response quiver-test--uri
                                                   :textDocument/documentHighlight)))
     (should (equal (quiver-result-definition result) '(1 . 4)))
     (should (equal (quiver-result-references result) '((5 . 8)))))))

(ert-deftest quiver-eglot-locationlink-prefers-selection-range ()
  (quiver-test--eglot-buffer
   (let ((link (list :targetUri quiver-test--uri
                     :targetRange (quiver-test--lsp-range 0 11)
                     :targetSelectionRange (quiver-test--lsp-range 0 3))))
     (should (equal '(1 . 4) (quiver-test--definition (vector link) quiver-test--uri nil))))))

(ert-deftest quiver-eglot-refines-empty-definition-from-occurrence ()
  (quiver-test--eglot-buffer
   (should (equal '(1 . 4) (quiver-test--definition
                           (vector (quiver-test--location 0 0))
                           quiver-test--uri '((1 . 4) (5 . 8)))))
   (should-not (quiver-test--definition
                (vector (quiver-test--location 0 0)) quiver-test--uri '((5 . 8))))))

(ert-deftest quiver-eglot-external-definition-only-highlights ()
  (quiver-test--eglot-buffer
   (let* ((result (quiver-test--normalize
                   (list (cons :textDocument/definition
                               (quiver-test--location 0 3 quiver-test--external-uri))
                         (cons :textDocument/documentHighlight
                               (vector (quiver-test--highlight 0 3) (quiver-test--highlight 4 7))))
                   quiver-test--uri :textDocument/documentHighlight)))
     (should-not (quiver-result-definition result))
     (should (equal '((1 . 4) (5 . 8)) (quiver-result-references result))))))

(ert-deftest quiver-eglot-ambiguous-definitions-are-not-arrows ()
  (quiver-test--eglot-buffer
   (let ((local (quiver-test--location 0 3))
         (remote (quiver-test--location 0 3 quiver-test--external-uri)))
     (should-not (quiver-test--definition (vector local remote) quiver-test--uri nil))
     (should-not (quiver-test--definition (vector local (quiver-test--location 4 7)) quiver-test--uri nil))
     (should (equal '(1 . 4) (quiver-test--definition (vector local local) quiver-test--uri nil))))))

(ert-deftest quiver-eglot-references-filter-other-files ()
  (quiver-test--eglot-buffer
   (should (equal '((1 . 4) (5 . 8))
                  (quiver-test--occurrences
                   (vector (quiver-test--location 0 3)
                           (quiver-test--location 4 7 quiver-test--external-uri)
                           (quiver-test--location 4 7))
                   :textDocument/references quiver-test--uri)))))

(ert-deftest quiver-eglot-unicode-position-conversion ()
  (with-temp-buffer
    (insert "😀foo\n")
    (let ((eglot-current-linepos-function #'eglot-utf-16-linepos)
          (eglot-move-to-linepos-function #'eglot-move-to-utf-16-linepos))
      (should (equal '(2 . 5) (quiver-eglot--range (quiver-test--lsp-range 2 5)))))
    (let ((eglot-current-linepos-function #'eglot-utf-32-linepos)
          (eglot-move-to-linepos-function #'eglot-move-to-utf-32-linepos))
      (should (equal '(2 . 5) (quiver-eglot--range (quiver-test--lsp-range 1 4)))))
    (let ((eglot-current-linepos-function #'eglot-utf-8-linepos)
          (eglot-move-to-linepos-function #'eglot-move-to-utf-8-linepos))
      (should (equal '(2 . 5) (quiver-eglot--range (quiver-test--lsp-range 4 7)))))))

(ert-deftest quiver-eglot-rejects-invalid-ranges ()
  (quiver-test--eglot-buffer
   (should-not (quiver-eglot--range (quiver-test--lsp-range 0 999)))
   (should-not (quiver-eglot--range (quiver-test--lsp-range 0 3 999)))
   (should-not (quiver-eglot--range (quiver-test--lsp-range 3 0)))
   (should-not (quiver-eglot--range (quiver-test--lsp-range 0 0)))
   (should-not (quiver-eglot--range '(:start (:line -1 :character 0))))
   (should-not (quiver-eglot--range nil))))

(ert-deftest quiver-eglot-method-selection ()
  (let ((quiver-eglot-reference-fallback t))
    (should (equal '(:textDocument/definition :textDocument/documentHighlight)
                   (quiver-test--methods t t t)))
    (should (equal '(:textDocument/definition :textDocument/references)
                   (quiver-test--methods t nil t)))
    (should (equal '(:textDocument/documentHighlight) (quiver-test--methods nil t nil)))
    (should-not (quiver-test--methods nil nil nil)))
  (let ((quiver-eglot-reference-fallback nil))
    (should (equal '(:textDocument/definition) (quiver-test--methods t nil t)))))

(ert-deftest quiver-eglot-collects-out-of-order-once ()
  (let ((callbacks nil) (received nil))
    (quiver-lsp--collect
     '(:definition :highlight)
     (lambda (method callback) (push (cons method callback) callbacks))
     (lambda (responses) (push responses received)))
    (funcall (cdr (assq :highlight callbacks)) 'highlights)
    (should-not received)
    (funcall (cdr (assq :definition callbacks)) 'definition)
    (funcall (cdr (assq :definition callbacks)) 'duplicate)
    (should (= 1 (length received)))
    (should (eq 'definition (cdr (assq :definition (car received)))))
    (should (eq 'highlights (cdr (assq :highlight (car received)))))))

(ert-deftest quiver-eglot-collector-cancellation ()
  (let ((callbacks nil) (calls 0))
    (let ((cancel (quiver-lsp--collect
                   '(:definition :highlight)
                   (lambda (_method callback) (push callback callbacks))
                   (lambda (_) (cl-incf calls)))))
      (funcall (car callbacks) 'highlights)
      (funcall cancel)
      (funcall (cadr callbacks) 'definition)
      (should (= 0 calls)))))

(ert-deftest quiver-eglot-collector-partial-failure ()
  (let ((received nil))
    (quiver-lsp--collect
     '(:definition :highlight)
     (lambda (method callback)
       (if (eq method :definition) (error "Connection closed")
         (funcall callback 'highlights)))
     (lambda (responses) (push responses received)))
    (should (= 1 (length received)))
    (should (assq :definition (car received)))
    (should (eq :quiver-request-failed (cdr (assq :definition (car received)))))
    (should (eq 'highlights (cdr (assq :highlight (car received)))))))

(ert-deftest quiver-eglot-params-sync-at-snapshot-point ()
  (with-temp-buffer
    (insert "foo foo")
    (goto-char 1)
    (let ((calls nil) (query (make-quiver-query :buffer (current-buffer) :position 5)))
      (cl-letf (((symbol-function 'eglot--signal-textDocument/didChange)
                 (lambda () (push 'sync calls)))
                ((symbol-function 'eglot--TextDocumentPositionParams)
                 (lambda () (push (point) calls) '(:example t))))
        (should (equal '(:example t) (quiver-eglot--params query)))
        (should (equal '(5 sync) calls))
        (should (= 1 (point)))))))

(ert-deftest quiver-eglot-rejects-stale-document-or-server ()
  (with-temp-buffer
    (let ((query (make-quiver-query :buffer (current-buffer) :tick (buffer-chars-modified-tick))))
      (cl-letf (((symbol-function 'eglot-managed-p) (lambda () t))
                ((symbol-function 'eglot-current-server) (lambda () 'server)))
        (should (quiver-eglot--query-live-p query 'server))
        (should-not (quiver-eglot--query-live-p query 'old-server))
        (insert "changed")
        (should-not (quiver-eglot--query-live-p query 'server))))))

(ert-deftest quiver-eglot-partial-results-are-transient ()
  (quiver-test--eglot-buffer
   (let ((result
          (quiver-test--normalize
           (list (cons :textDocument/definition :quiver-request-failed)
                 (cons :textDocument/documentHighlight
                       (vector (quiver-test--highlight 0 3)
                               (quiver-test--highlight 4 7))))
           quiver-test--uri :textDocument/documentHighlight)))
     (should (quiver-result-uncacheable result))
     (should-not (quiver-result-definition result))
     (should (equal '((1 . 4) (5 . 8)) (quiver-result-references result))))))

(ert-deftest quiver-eglot-context-follows-current-connection ()
  (with-temp-buffer
    (let ((server 'first) (managed t))
      (cl-letf (((symbol-function 'eglot-managed-p) (lambda () managed))
                ((symbol-function 'eglot-current-server) (lambda () server)))
        (should (eq 'first (quiver-eglot--context)))
        (setq server 'second)
        (should (eq 'second (quiver-eglot--context)))
        (setq managed nil)
        (should-not (quiver-eglot--context))))))

(provide 'quiver-eglot-test)
