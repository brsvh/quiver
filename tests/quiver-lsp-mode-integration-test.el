;;; quiver-lsp-mode-integration-test.el --- Real lsp-mode transport smoke test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'lsp-mode)
(require 'quiver-lsp-mode)

(defconst quiver-test--lsp-fixture
  (expand-file-name "lsp-fixture.py" (file-name-directory load-file-name)))

(define-derived-mode quiver-test-lsp-source-mode prog-mode "Quiver-fixture")

(defun quiver-test--wait (predicate)
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun quiver-test--request-at (position)
  (let* ((result :pending)
         (cancel (quiver-lsp-mode-provider
                  (make-quiver-query
                   :buffer (current-buffer) :position position
                   :tick (buffer-chars-modified-tick)
                   :file buffer-file-name :bounds (cons (point-min) (point-max))
                   :provider quiver-provider-function
                   :context-function quiver-provider-context-function
                   :context (quiver-lsp-mode--context)
                   :document-scope (eq quiver-connection-scope 'frame))
                  (lambda (value) (setq result value)))))
    (unwind-protect
        (progn (quiver-test--wait (lambda () (not (eq result :pending)))) result)
      (when cancel (funcall cancel)))))

(defun quiver-test--open-managed-file (root name text)
  "Open a real fixture file and attach the already registered LSP client."
  (let ((file (expand-file-name name root)))
    (with-temp-file file (insert text))
    (let ((buffer (find-file-noselect file)))
      (with-current-buffer buffer
        (quiver-test-lsp-source-mode)
        (add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode-setup nil t)
        (lsp)
        (quiver-test--wait #'quiver-lsp-mode--context))
      buffer)))

(defun quiver-test--qualified-range (endpoint buffer range)
  (should (quiver-location-p endpoint))
  (should (eq buffer (quiver-document-buffer (quiver-location-document endpoint))))
  (should (equal range (quiver-location-range endpoint)))
  (should (quiver--document-live-p (quiver-location-document endpoint))))

(ert-deftest quiver-lsp-mode-real-stdio-round-trip ()
  (let* ((root (make-temp-file "quiver_lsp_mode_" t))
         (file (expand-file-name "sample.qv" root))
         (default-directory (file-name-as-directory root))
         (lsp-session-file (expand-file-name "session" root))
         (lsp--session nil)
         (lsp-auto-guess-root t)
         (lsp-client-packages nil)
         (lsp-clients (make-hash-table :test 'eq))
         (lsp-language-id-configuration
          (cons '(quiver-test-lsp-source-mode . "quiver-fixture")
                lsp-language-id-configuration))
         (lsp-auto-configure nil)
         (lsp-enable-snippet nil)
         (lsp-enable-file-watchers nil)
         (lsp-enable-symbol-highlighting nil)
         (lsp-enable-links nil)
         (lsp-enable-on-type-formatting nil)
         (lsp-signature-auto-activate nil)
         (lsp-keep-workspace-alive nil)
         (lsp-debounce-full-sync-notifications t)
         (lsp-debounce-full-sync-notifications-interval 60)
         (quiver-backend 'highlight)
         (quiver-idle-delay 60)
         (quiver-connection-scope 'window)
         (buffer nil) (definition nil) (reference nil) (shadow nil))
    (unwind-protect
        (progn
          (should (zerop (call-process "git" nil nil nil "init" "-q" root)))
          (with-temp-file file (insert "😀foo foo\n"))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (quiver-test-lsp-source-mode)
            (lsp-register-client
             (make-lsp-client
              :new-connection (lsp-stdio-connection
                               (list (or (executable-find "python3")
                                         (error "python3 is required"))
                                     quiver-test--lsp-fixture))
              :major-modes '(quiver-test-lsp-source-mode)
              :server-id 'quiver-fixture))
            (add-hook 'lsp-managed-mode-hook #'quiver-lsp-mode-setup nil t)
            (lsp)
            (quiver-test--wait #'quiver-lsp-mode--context)
            (should (eq quiver-provider-function #'quiver-lsp-mode-provider))
            (let ((result (quiver-test--request-at 6)))
              (should (quiver-result-p result))
              (should (equal (quiver-result-definition result) '(2 . 5)))
              (should (equal (quiver-result-references result) '((6 . 9)))))
            ;; Unsaved full-sync edit: flush it before requesting coordinates.
            ;; Unicode shifts the UTF-16 positions.
            (goto-char (point-min))
            (insert "😀")
            (let ((result (quiver-test--request-at 7)))
              (should (quiver-result-p result))
              (should (equal (quiver-result-definition result) '(3 . 6)))
              (should (equal (quiver-result-references result) '((7 . 10)))))
            (should quiver-mode))
          ;; Reuse the real workspace, not a second language server or a
          ;; mock converter. The three documents intentionally contain
          ;; the same spelling but only two share a semantic binding.
          (setq definition (quiver-test--open-managed-file root "definition.qv" "😀linked\n"))
          (setq reference (quiver-test--open-managed-file root "reference.qv" "😀linked linked\n"))
          (setq shadow (quiver-test--open-managed-file root "shadow.qv" "😀linked linked\n"))
          (let ((workspace (with-current-buffer buffer (quiver-lsp-mode--context))))
            (dolist (document (list definition reference shadow))
              (with-current-buffer document
                (should (eq workspace (quiver-lsp-mode--context))))))
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) reference)
            (set-window-buffer (split-window-right) definition)
            (let ((quiver-connection-scope 'frame))
              (with-current-buffer reference
                (let* ((result (quiver-test--request-at 3))
                       (remote (quiver-result-definition result)))
                  (quiver-test--qualified-range remote definition '(2 . 8))
                  (should (equal '((2 . 8) (9 . 15)) (quiver-result-references result)))
                  ;; A delayed, unsaved target edit must be flushed in
                  ;; the target buffer, and invalidate the old result.
                  (with-current-buffer definition
                    (goto-char (point-min)) (insert "😀"))
                  (should-not (quiver--result-live-p result))
                  (let ((new (quiver-test--request-at 3)))
                    (quiver-test--qualified-range (quiver-result-definition new)
                                                  definition '(3 . 9)))))
              (with-current-buffer definition
                (let* ((result (quiver-test--request-at 4))
                       (refs (quiver-result-references result)))
                  (should (equal '(3 . 9) (quiver-result-definition result)))
                  (should (= 2 (length refs)))
                  (quiver-test--qualified-range (car refs) reference '(2 . 8))
                  (quiver-test--qualified-range (cadr refs) reference '(9 . 15))))
              (with-current-buffer shadow
                (let ((result (quiver-test--request-at 3)))
                  (should (equal '(2 . 8) (quiver-result-definition result)))
                  (should (equal '((9 . 15)) (quiver-result-references result)))))))
          ;; Window-only scope retains local highlights, not an external
          ;; definition. The existing local transport assertions still hold.
          (with-current-buffer reference
            (let ((result (quiver-test--request-at 3)))
              (should-not (quiver-result-definition result))
              (should (equal '((2 . 8) (9 . 15)) (quiver-result-references result)))))
          (with-current-buffer buffer
            (lsp-disconnect)
            (should-not quiver-provider-function)
            (should-not quiver-mode)))
      (dolist (document (list shadow reference definition buffer))
        (when (buffer-live-p document)
          (with-current-buffer document
            (when (bound-and-true-p lsp-managed-mode) (ignore-errors (lsp-disconnect)))
            (when quiver-mode (quiver-mode -1))
            (set-buffer-modified-p nil))
          (kill-buffer document)))
      (delete-directory root t))))
