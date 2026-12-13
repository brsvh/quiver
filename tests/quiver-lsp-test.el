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


(defvar-local quiver-test-lsp-document-context nil)
(defun quiver-test-lsp-document-uri ()
  (concat "file://" buffer-file-name))

(defun quiver-test-lsp-document-setup (file provider context-function token)
  (setq-local buffer-file-name file
              quiver-mode t
              quiver-provider-function provider
              quiver-provider-context-function context-function
              quiver-test-lsp-document-context token)
  (set-buffer-modified-p nil))

(defun quiver-test-lsp-document-query (position)
  (make-quiver-query
   :buffer (current-buffer) :position position
   :tick (buffer-chars-modified-tick) :file buffer-file-name
   :provider quiver-provider-function
   :context-function quiver-provider-context-function
   :context (funcall quiver-provider-context-function)
   :bounds (cons (point-min) (point-max)) :document-scope t))

(defun quiver-test-lsp-await-result (predicate)
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil .01))
    (should (funcall predicate))))

(ert-deftest quiver-eglot-cross-file-transport-preserves-uri-and-target-codec ()
  (dolist (codec '((eglot-utf-8-linepos eglot-move-to-utf-8-linepos 4)
                   (eglot-utf-16-linepos eglot-move-to-utf-16-linepos 2)
                   (eglot-utf-32-linepos eglot-move-to-utf-32-linepos 1)))
    (with-temp-buffer
      (let* ((source (current-buffer))
             (remote (generate-new-buffer " *Quiver Eglot definition*"))
             (decoy (generate-new-buffer " *Quiver other server*"))
             (quiver--managed-buffers (list source remote decoy))
             (quiver-connection-scope 'frame)
             (callbacks nil) (syncs nil)
             (result :pending) (cancel nil))
        (unwind-protect
            (cl-letf (((symbol-function 'eglot-managed-p) (lambda () t))
                      ((symbol-function 'eglot-current-server)
                       (lambda () quiver-test-lsp-document-context))
                      ((symbol-function 'eglot-server-capable) (lambda (&rest _) t))
                      ((symbol-function 'eglot--TextDocumentIdentifier)
                       (lambda () (list :uri (quiver-test-lsp-document-uri))))
                      ((symbol-function 'eglot--TextDocumentPositionParams)
                       (lambda () (list :textDocument (eglot--TextDocumentIdentifier)
                                        :position '(:line 0 :character 1))))
                      ((symbol-function 'eglot--signal-textDocument/didChange)
                       (lambda () (push (current-buffer) syncs)))
                      ((symbol-function 'quiver-eglot--send)
                       (lambda (_server method _params complete)
                         (push (cons method complete) callbacks) nil)))
              (dolist (spec (list (list source "/tmp/use.qv" "foo" 'server)
                                  (list remote "/tmp/def.qv" "😀foo" 'server)
                                  (list decoy "/tmp/decoy.qv" "foo" 'other)))
                (with-current-buffer (nth 0 spec)
                  (insert (nth 2 spec))
                  (quiver-test-lsp-document-setup
                   (nth 1 spec) #'quiver-eglot-provider #'quiver-eglot--context (nth 3 spec))
                  (setq-local eglot-current-linepos-function (car codec)
                              eglot-move-to-linepos-function (cadr codec))))
              (setq cancel
                    (quiver-eglot-provider (quiver-test-lsp-document-query 2)
                                           (lambda (value) (setq result value))))
              (should (= 3 (length callbacks)))
              (should (memq source syncs))
              (should (memq remote syncs))
              (should-not (memq decoy syncs))
              (let* ((start (nth 2 codec))
                     (range (quiver-test--lsp-range start (+ start 3)))
                     (definition (list :targetUri "file:///tmp/def.qv"
                                       :targetRange (quiver-test--lsp-range 0 (+ start 3))
                                       :targetSelectionRange range))
                     (reference (list :uri "file:///tmp/def.qv" :range range)))
                (funcall (cdr (assq :textDocument/references callbacks))
                         (vector (quiver-test--location 0 3 "file:///tmp/use.qv")
                                 reference reference
                                 (quiver-test--location 0 3 "file:///tmp/decoy.qv")
                                 (quiver-test--location 0 3 "untitled:fake")))
                (funcall (cdr (assq :textDocument/definition callbacks)) definition)
                (funcall (cdr (assq :textDocument/documentHighlight callbacks))
                         (vector (quiver-test--highlight 0 3)))
                (quiver-test-lsp-await-result (lambda () (not (eq result :pending))))
                (let ((endpoint (quiver-result-definition result)))
                  (should (quiver-location-p endpoint))
                  (should (eq remote (quiver-document-buffer
                                      (quiver-location-document endpoint))))
                  (should (equal '(2 . 5) (quiver-location-range endpoint)))
                  (should (equal '((1 . 4)) (quiver-result-references result))))))
          (when cancel (funcall cancel))
          (dolist (buffer (list source remote decoy))
            (with-current-buffer buffer
              (setq-local quiver-mode nil)
              (set-buffer-modified-p nil)))
          (kill-buffer remote)
          (kill-buffer decoy))))))

(ert-deftest quiver-lsp-cross-document-catalog-rejects-stale-and-ambiguous-targets ()
  (with-temp-buffer
    (let* ((source (current-buffer))
           (remote (generate-new-buffer " *Quiver target snapshot*"))
           (duplicate (generate-new-buffer " *Quiver ambiguous target*"))
           (quiver--managed-buffers (list source remote))
           (context-function (lambda () 'server)))
      (unwind-protect
          (progn
            (dolist (spec (list (cons source "/tmp/use.qv")
                                (cons remote "/tmp/def.qv")
                                (cons duplicate "/tmp/def.qv")))
              (with-current-buffer (car spec)
                (insert "foo")
                (quiver-test-lsp-document-setup
                 (cdr spec) #'ignore context-function 'server)
                (setq-local eglot-current-linepos-function #'eglot-utf-16-linepos
                            eglot-move-to-linepos-function #'eglot-move-to-utf-16-linepos)))
            (let* ((query (quiver-test-lsp-document-query 2))
                   (convert (quiver-lsp--remote-converter
                             query #'quiver-test-lsp-document-uri #'ignore #'quiver-eglot--range))
                   (range (quiver-test--lsp-range 0 3))
                   (local (quiver-test--location 0 3 "file:///tmp/use.qv"))
                   (external (quiver-test--location 0 3 "file:///tmp/def.qv")))
              (should (quiver-location-p (funcall convert "file:///tmp/def.qv" range nil)))
              (should-not (quiver-lsp--definition
                           (vector local external) "file:///tmp/use.qv" nil
                           #'quiver-eglot--range convert))
              (with-current-buffer remote (goto-char (point-min)) (insert "edit "))
              (should-not (funcall convert "file:///tmp/def.qv" range nil))
              (let ((quiver--managed-buffers (list source remote duplicate)))
                (should-not (funcall (quiver-lsp--remote-converter
                                      query #'quiver-test-lsp-document-uri #'ignore #'quiver-eglot--range)
                                     "file:///tmp/def.qv" range nil)))))
        (dolist (buffer (list source remote duplicate))
          (with-current-buffer buffer
            (setq-local quiver-mode nil)
            (set-buffer-modified-p nil)))
        (kill-buffer remote)
        (kill-buffer duplicate)))))

(ert-deftest quiver-lsp-methods-request-workspace-references-only-when-opted-in ()
  (should (equal '(:textDocument/definition :textDocument/documentHighlight)
                 (quiver-lsp--methods t t t t)))
  (should (equal '(:textDocument/definition :textDocument/documentHighlight
                   :textDocument/references)
                 (quiver-lsp--methods t t t nil t))))

(provide 'quiver-lsp-test)
