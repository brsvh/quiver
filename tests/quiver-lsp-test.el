;;; quiver-lsp-test.el --- Shared LSP protocol and optional adapter tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'quiver-lsp)
(require 'quiver-lsp-mode)
(require 'quiver-eglot-test)

;; Declare the client's dynamic variables in this test file too.  The
;; optional adapter deliberately does not initialize them before lsp-mode
;; is loaded, and a no-initializer defvar only affects its own file.
(defvar lsp-managed-mode)
(defvar lsp--buffer-workspaces)
(defvar lsp--virtual-buffer)
(defvar lsp--cur-workspace)

(defun quiver-test--json-hash (plist)
  (let ((object (make-hash-table :test #'equal)))
    (while plist
      (let ((key (pop plist)) (value (pop plist)))
        (puthash (substring (symbol-name key) 1)
                 (if (quiver-lsp--object-p value)
                     (quiver-test--json-hash value)
                   value)
                 object)))
    object))

(ert-deftest quiver-lsp-hash-table-and-plist-results-match ()
  (quiver-test--eglot-buffer
   (let* ((location (list :targetUri quiver-test--uri
                          :targetSelectionRange (quiver-test--lsp-range 0 3)
                          :targetRange (quiver-test--lsp-range 0 7)))
          (highlight (quiver-test--highlight 4 7))
          (plist-result (quiver-test--normalize
                         (list (cons :textDocument/definition location)
                               (cons :textDocument/documentHighlight (vector highlight)))
                         quiver-test--uri :textDocument/documentHighlight))
          (hash-result (quiver-test--normalize
                        (list (cons :textDocument/definition
                                    (quiver-test--json-hash location))
                              (cons :textDocument/documentHighlight
                                    (vector (quiver-test--json-hash highlight))))
                        quiver-test--uri :textDocument/documentHighlight)))
     (should (equal plist-result hash-result))
     (should (equal (quiver-result-definition hash-result) '(1 . 4)))
     (should (equal (quiver-result-references hash-result) '((5 . 8)))))))

(ert-deftest quiver-lsp-reference-context-is-shared ()
  (let ((params '(:textDocument (:uri "file:///a") :position (:line 0 :character 1))))
    (should (eq params (quiver-lsp--params-for-method params :textDocument/definition)))
    (should (equal (append params '(:context (:includeDeclaration t)))
                   (quiver-lsp--params-for-method params :textDocument/references)))
    (should (equal "textDocument/documentHighlight"
                   (quiver-lsp--method-name :textDocument/documentHighlight)))))

(ert-deftest quiver-lsp-collector-cancels-only-pending-transport ()
  (let (callbacks cancelled)
    (let ((cancel
           (quiver-lsp--collect
            '(:definition :highlight)
            (lambda (method callback)
              (push (cons method callback) callbacks)
              (lambda () (push method cancelled)))
            (lambda (_) (ert-fail "Cancelled request delivered")))))
      (funcall (cdr (assq :highlight callbacks)) 'done)
      (funcall cancel)
      (funcall cancel)
      (funcall (cdr (assq :definition callbacks)) 'late)
      (should (equal cancelled '(:definition))))))

(ert-deftest quiver-lsp-mode-optional-and-preserves-other-providers ()
  (with-temp-buffer
    (let ((lsp-managed-mode nil))
      (quiver-lsp-mode-setup)
      (should-not quiver-mode)
      (should-error (quiver-lsp-mode-enable) :type 'user-error))
    (setq-local quiver-provider-function #'ignore)
    (let ((lsp-managed-mode t))
      (quiver-lsp-mode-setup)
      (quiver-lsp-mode-disable)
      (should (eq quiver-provider-function #'ignore)))))

(ert-deftest quiver-lsp-mode-single-ordinary-workspace-only ()
  (with-temp-buffer
    (let ((lsp-managed-mode t) (lsp--buffer-workspaces '(first))
          (lsp--virtual-buffer nil))
      (cl-letf (((symbol-function 'lsp--workspace-status) (lambda (_) 'initialized)))
        (should (eq (quiver-lsp-mode--context) 'first))
        (let ((lsp--buffer-workspaces '(first second)))
          (should-not (quiver-lsp-mode--context)))
        (let ((lsp--virtual-buffer t))
          (should-not (quiver-lsp-mode--context)))
        (let ((lsp-managed-mode nil))
          (should-not (quiver-lsp-mode--context)))))))

(ert-deftest quiver-lsp-mode-codec-uses-protocol-default ()
  (cl-letf (((symbol-function 'lsp--workspace-server-capabilities)
             (lambda (_) nil)))
    (should (equal (quiver-lsp-mode--encoding-functions 'workspace)
                   '(lsp--utf-16-column . lsp--move-to-utf-16-column))))
  (cl-letf (((symbol-function 'lsp--workspace-server-capabilities)
             (lambda (_) (quiver-test--json-hash '(:positionEncoding "utf-8")))))
    (should (equal (quiver-lsp-mode--encoding-functions 'workspace)
                   '(lsp--utf-8-column . lsp--move-to-utf-8-column)))))

(ert-deftest quiver-lsp-mode-send-cancel-unique-tokens-and-ignore-late-reply ()
  (let (requests cancelled delivered)
    (cl-letf (((symbol-function 'lsp-request-async)
               (lambda (method params callback &rest args)
                 (push (list method params callback args) requests)))
              ((symbol-function 'lsp-cancel-request-by-token)
               (lambda (token) (push token cancelled))))
      (let* ((quiver-lsp-mode-request-timeout 60)
             (a (quiver-lsp-mode--send 'ws :textDocument/definition '(:a 1)
                                        (lambda (x) (push x delivered))))
             (b (quiver-lsp-mode--send 'ws :textDocument/documentHighlight '(:b 2)
                                        (lambda (x) (push x delivered)))))
        (unwind-protect
            (let ((ta (plist-get (nth 3 (cadr requests)) :cancel-token))
                  (tb (plist-get (nth 3 (car requests)) :cancel-token)))
              (should-not (eq ta tb))
              (should (equal (caar requests) "textDocument/documentHighlight"))
              (funcall a)
              (funcall (nth 2 (cadr requests)) 'late)
              (funcall (nth 2 (car requests)) 'ok)
              (funcall b)
              (should (equal cancelled (list ta)))
              (should (equal delivered '(ok))))
          (funcall a)
          (funcall b))))))

(ert-deftest quiver-lsp-mode-timeout-completes-with-transient-failure ()
  (let (callback cancelled delivered)
    (cl-letf (((symbol-function 'lsp-request-async)
               (lambda (_method _params cb &rest _) (setq callback cb)))
              ((symbol-function 'lsp-cancel-request-by-token)
               (lambda (_) (setq cancelled t))))
      (let* ((quiver-lsp-mode-request-timeout 0.01)
             (cancel (quiver-lsp-mode--send 'ws :textDocument/definition nil
                                            (lambda (x) (push x delivered))))
             (deadline (+ (float-time) 2)))
        (unwind-protect
            (progn
              (while (and (not delivered) (< (float-time) deadline)) (accept-process-output nil 0.02))
              (should cancelled)
              (should (equal delivered '(:quiver-request-failed)))
              (funcall callback 'late)
              (should (equal delivered '(:quiver-request-failed))))
          (funcall cancel))))))

(ert-deftest quiver-lsp-request-rejects-stale-context-and-defers-delivery ()
  (quiver-test--eglot-buffer
   (let ((context 'server) (callbacks nil) (result :pending) (status nil))
     (let* ((query (make-quiver-query :buffer (current-buffer)
                                      :position 1 :tick (buffer-chars-modified-tick)))
            (cancel
             (quiver-lsp--request query context
                                  '(:textDocument/definition :textDocument/documentHighlight)
                                  (list :textDocument (list :uri quiver-test--uri))
                                  #'quiver-eglot--range
                                  (lambda (method _params complete)
                                    (push (cons method complete) callbacks) nil)
                                  (lambda () context)
                                  (lambda (value) (setq status value))
                                  (lambda (value) (setq result value))))
            (deadline (+ (float-time) 2)))
       (unwind-protect
           (progn
             (funcall (cdr (assq :textDocument/definition callbacks))
                      (quiver-test--location 0 3))
             (funcall (cdr (assq :textDocument/documentHighlight callbacks))
                      (vector (quiver-test--highlight 0 3) (quiver-test--highlight 4 7)))
             (should (eq result :pending))
             (should (plist-get status :pending))
             (setq context 'replacement)
             (while (and (eq result :pending) (< (float-time) deadline))
               (accept-process-output nil 0.02))
             (should-not result))
         (funcall cancel))))))

(provide 'quiver-lsp-test)
