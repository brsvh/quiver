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
                  (make-quiver-query :buffer (current-buffer) :position position
                                     :tick (buffer-chars-modified-tick))
                  (lambda (value) (setq result value)))))
    (unwind-protect
        (progn (quiver-test--wait (lambda () (not (eq result :pending)))) result)
      (when cancel (funcall cancel)))))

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
         (buffer nil))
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
            (lsp-disconnect)
            (should-not quiver-provider-function)
            (should-not quiver-mode)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (bound-and-true-p lsp-managed-mode) (ignore-errors (lsp-disconnect)))
          (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory root t))))
