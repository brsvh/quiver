;;; quiver-mode-test.el --- Semantic controller tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'quiver-mock)

(defmacro quiver-test--with-buffer (&rest body)
  `(save-window-excursion
     (with-temp-buffer
       (let ((quiver-backend 'highlight)
             (quiver--active nil)
             (quiver--managed-buffers nil)
             (quiver--observe-timer nil))
         (set-window-buffer (selected-window) (current-buffer))
         (insert "foo foo bar foo foo")
         (goto-char 2)
         (set-window-point (selected-window) 2)
         (unwind-protect (progn ,@body)
           (quiver-mode -1)
           (quiver--dispose))))))

(defun quiver-test--request-now ()
  (let ((state quiver--active))
    (when (timerp (quiver--controller-timer state))
      (cancel-timer (quiver--controller-timer state)))
    (quiver--request state)))

(defun quiver-test--move (position)
  (goto-char position)
  (set-window-point (selected-window) position)
  (quiver--observe))

(ert-deftest quiver-mode-normalizes-ranges ()
  (quiver-test--with-buffer
   (let* ((query (make-quiver-query :buffer (current-buffer) :position 2))
          (result (quiver--valid-result
                   (make-quiver-result :definition '(1 . 4)
                                               :references '((1 . 4) (5 . 8) (5 . 8) (0 . 3) (8 . 8) (9 . 999)))
                   query)))
     (should (equal (quiver-result-definition result) '(1 . 4)))
     (should (equal (quiver-result-references result) '((5 . 8)))))))

(ert-deftest quiver-mode-rejects-unrelated-results ()
  (quiver-test--with-buffer
   (should-not (quiver--valid-result
                (make-quiver-result :definition '(13 . 16) :references '((17 . 20)))
                (make-quiver-query :buffer (current-buffer) :position 2)))))

(ert-deftest quiver-mode-shadowing-and-cache ()
  (quiver-test--with-buffer
   (let ((requests 0))
     (setq quiver-provider-function
           (lambda (query deliver)
             (cl-incf requests)
             (quiver-mock-provider query deliver))
           quiver-mock--tick (buffer-chars-modified-tick)
           quiver-mock--bindings
           (list (make-quiver-result :definition '(1 . 4) :references '((5 . 8)))
                 (make-quiver-result :definition '(13 . 16) :references '((17 . 20)))))
     (quiver-mode 1)
     (quiver-test--request-now)
     (should (= 1 requests))
     (should (= 2 (length (quiver--controller-overlays quiver--active))))
     (let ((state quiver--active))
       (quiver-test--move 6)
       (should (eq state quiver--active))
       (should (= 1 requests)))
     (quiver-test--move 14)
     (quiver-test--request-now)
     (should (= 2 requests))
     (should (equal '(13 . 16)
                    (quiver-result-definition (quiver--controller-result quiver--active))))
     (quiver-test--move 10)
     (quiver-test--request-now)
     (should-not (quiver--controller-result quiver--active))
     (should-not (quiver--controller-overlays quiver--active)))))

(ert-deftest quiver-mode-rejects-out-of-order-callbacks ()
  (quiver-test--with-buffer
   (let ((callbacks nil) (cancellations 0))
     (setq quiver-provider-function
           (lambda (_query deliver)
             (push deliver callbacks)
             (lambda () (cl-incf cancellations))))
     (quiver-mode 1)
     (quiver-test--request-now)
     (quiver-test--move 14)
     (should (= 1 cancellations))
     (quiver-test--request-now)
     (funcall (car callbacks) (make-quiver-result :definition '(13 . 16) :references '((17 . 20))))
     (funcall (cadr callbacks) (make-quiver-result :definition '(1 . 4) :references '((5 . 8))))
     (should (equal '(13 . 16)
                    (quiver-result-definition (quiver--controller-result quiver--active))))
     (should (= 2 (length (quiver--controller-overlays quiver--active)))))))

(ert-deftest quiver-mode-rejects-callback-after-edit ()
  (quiver-test--with-buffer
   (let ((callback nil))
     (setq quiver-provider-function (lambda (_query deliver) (setq callback deliver) nil))
     (quiver-mode 1)
     (quiver-test--request-now)
     (insert "!")
     (funcall callback (make-quiver-result :definition '(1 . 4) :references '((5 . 8))))
     (should-not quiver--active)
     (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest quiver-mode-references-without-definition ()
  (quiver-test--with-buffer
   (setq quiver-provider-function
         (lambda (_query deliver)
           (funcall deliver (make-quiver-result :references '((1 . 4) (5 . 8))))
           nil))
   (quiver-mode 1)
   (quiver-test--request-now)
   (should (= 2 (length (quiver--controller-overlays quiver--active))))
   (should-not (quiver--controller-renderer quiver--active))))

(ert-deftest quiver-mode-cleanup-does-not-modify-buffer ()
  (quiver-test--with-buffer
   (buffer-enable-undo)
   (set-buffer-modified-p nil)
   (let ((text (buffer-string)) (undo buffer-undo-list) (position (point)))
     (setq quiver-provider-function
           (lambda (_query deliver)
             (funcall deliver (make-quiver-result :definition '(1 . 4) :references '((5 . 8)))) nil))
     (quiver-mode 1)
     (quiver-test--request-now)
     (let ((overlays (quiver--controller-overlays quiver--active)))
       (should (= 2 (length overlays)))
       (quiver-mode -1)
       (should-not quiver--active)
       (dolist (overlay overlays) (should-not (overlay-buffer overlay))))
     (should (equal text (buffer-string)))
     (should (eq undo buffer-undo-list))
     (should (= position (point)))
     (should-not (buffer-modified-p)))))

(ert-deftest quiver-mode-falls-back-on-native-error ()
  (quiver-test--with-buffer
   (let ((quiver-backend 'auto)
         (quiver-highlight-references nil))
     (setq quiver-provider-function
           (lambda (_query deliver)
             (funcall deliver (make-quiver-result :definition '(1 . 4) :references '((5 . 8)))) nil))
     (cl-letf (((symbol-function 'quiver-draw)
                (lambda (&rest _) (error "Native unavailable"))))
       (quiver-mode 1)
       (quiver-test--request-now)
       (should (= 2 (length (quiver--controller-overlays quiver--active))))
       (should (quiver--controller-render-error quiver--active))
       (should-not (quiver--controller-renderer quiver--active))))))
