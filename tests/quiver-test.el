;;; quiver-test.el --- Geometry and lifecycle tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'quiver)

(ert-deftest quiver-route-left-for-lower-left-reference ()
  (let ((p (quiver--curve '(100 30 150 42) '(70 60 120 72) 400 300)))
    (should (equal p [98.0 36.0 48.0 36.0 48.0 66.0 68.0 66.0]))))

(ert-deftest quiver-route-right-for-lower-right-reference ()
  (let ((p (quiver--curve '(100 30 150 42) '(170 60 220 72) 400 300)))
    (should (equal p [152.0 36.0 242.0 36.0 242.0 66.0 222.0 66.0]))))

(ert-deftest quiver-routes-separate-shared-source ()
  (let ((a (quiver--curve '(100 30 150 42) '(170 60 220 72) 400 300 0))
        (b (quiver--curve '(100 30 150 42) '(170 60 220 72) 400 300 1)))
    (should (> (aref b 2) (aref a 2)))
    (should (= (aref b 6) (aref a 6)))))

(ert-deftest quiver-same-line-arcs-upwards ()
  (let ((p (quiver--curve '(20 40 50 52) '(70 40 100 52) 400 300)))
    (should (= (aref p 1) 38.0))
    (should (< (aref p 3) (aref p 1)))
    (should (= (aref p 7) 38.0))))

(ert-deftest quiver-same-line-near-top-arcs-downwards ()
  (let ((p (quiver--curve '(20 2 50 14) '(70 2 100 14) 400 300)))
    (should (= (aref p 1) 16.0))
    (should (> (aref p 3) (aref p 1)))))

(ert-deftest quiver-route-clamped-to-clip ()
  (let ((p (quiver--curve '(2 5 10 15) '(1 25 11 35) 30 40 5)))
    (dotimes (i 4)
      (should (<= 0 (aref p (* i 2)) 30))
      (should (<= 0 (aref p (1+ (* i 2))) 40)))))

(ert-deftest quiver-no-self-arrow ()
  (should-not (quiver--curve '(20 20 40 40) '(20 20 40 40) 400 300)))

(ert-deftest quiver-range-tracks-surrounding-edits ()
  (with-temp-buffer
    (insert "abc result def")
    (let ((range (quiver--make-range '(5 . 11) (current-buffer))))
      (unwind-protect
          (progn
            (goto-char 5) (insert "before ")
            (should (equal (quiver--range-positions range) '(12 . 18)))
            (goto-char 18) (insert " after")
            (should (equal (quiver--range-positions range) '(12 . 18)))
            (delete-region 12 18)
            (should-not (quiver--range-positions range)))
        (quiver--free-range range)))))

(ert-deftest quiver-invalid-ranges ()
  (with-temp-buffer
    (insert "abc")
    (should-error (quiver--make-range '(2 . 2) (current-buffer)))
    (should-error (quiver--make-range '(1 . 5) (current-buffer)))
    (should-error (quiver--make-range '(0 . 2) (current-buffer)))))

(ert-deftest quiver-range-does-not-modify-buffer-or-undo ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "result")
    (set-buffer-modified-p nil)
    (let* ((undo buffer-undo-list)
           (point-before (point))
           (range (quiver--make-range '(1 . 7) (current-buffer))))
      (quiver--free-range range)
      (should (equal (buffer-string) "result"))
      (should (eq buffer-undo-list undo))
      (should (= (point) point-before))
      (should-not (buffer-modified-p)))))

(ert-deftest quiver-clear-is-idempotent-and-releases-markers ()
  (with-temp-buffer
    (insert "abc def")
    (let* ((source (quiver--make-range '(1 . 4) (current-buffer)))
           (target (quiver--make-range '(5 . 8) (current-buffer)))
           (quiver--session (quiver--session-create
                                     :buffer (current-buffer) :source source :targets (list target)))
           (quiver--timer nil))
      (quiver-clear)
      (quiver-clear)
      (should-not quiver--session)
      (should-not quiver--timer)
      (should-not (marker-buffer (quiver--range-start source)))
      (should-not (marker-buffer (quiver--range-end target))))))

(ert-deftest quiver-native-bind-restores-original-title-on-error ()
  ;; Use a real Emacs frame; mocking built-in subrs triggers native trampolines.
  (let* ((frame (selected-frame))
         (original (frame-parameter frame 'title))
         (seen-title nil))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title "Original")
          (cl-letf (((symbol-function 'quiver-native-bind)
                     (lambda (token)
                       (setq seen-title (frame-parameter frame 'title))
                       (unless (equal token seen-title)
                         (error "Unexpected frame title"))
                       (error "Failed"))))
            (should-error (quiver--bind-frame frame))
            (should (string-prefix-p "quiver-" seen-title))
            (should (equal (frame-parameter frame 'title) "Original"))))
      (set-frame-parameter frame 'title original))))

(ert-deftest quiver-renderer-releases-session-when-window-changes-buffer ()
  (save-window-excursion
    (with-temp-buffer
      (insert "abc def")
      (let* ((window (selected-window))
             (buffer (current-buffer))
             (source (quiver--make-range '(1 . 4) buffer))
             (target (quiver--make-range '(5 . 8) buffer))
             (quiver--session (quiver--session-create
                               :window window :buffer buffer
                               :source source :targets (list target)))
             (quiver--timer nil))
        (set-window-buffer window buffer)
        (should (quiver--window-valid-p quiver--session))
        (with-temp-buffer
          (set-window-buffer window (current-buffer))
          (should-not (quiver--session-ready-p quiver--session))
          (should-not quiver--session)
          (should-not (marker-buffer (quiver--range-start source)))
          (should-not (marker-buffer (quiver--range-end target))))))))

(ert-deftest quiver-renderer-ignores-retired-redraw ()
  (let* ((old (quiver--session-create))
         (new (quiver--session-create))
         (quiver--session new)
         (quiver--timer (run-at-time 3600 nil #'ignore)))
    (unwind-protect
        (let ((timer quiver--timer))
          (quiver--refresh old)
          (should (eq quiver--session new))
          (should (eq quiver--timer timer)))
      (cancel-timer quiver--timer))))

(ert-deftest quiver-renderer-manual-pinned-automatic-selected-only ()
  (save-window-excursion
    (with-temp-buffer
      (let* ((first (selected-window))
             (buffer (current-buffer))
             (second (split-window-below))
             (quiver--session (quiver--session-create
                               :window first :buffer buffer))
             (hidden 0))
        (set-window-buffer first buffer)
        (set-window-buffer second buffer)
        (select-window second)
        (cl-letf (((symbol-function 'quiver--native-hide)
                   (lambda () (cl-incf hidden))))
          (should (quiver--session-ready-p quiver--session))
          (setf (quiver--session-selected-only quiver--session) t)
          (should-not (quiver--session-ready-p quiver--session))
          (should (= hidden 1))
          (should quiver--session))))))

(ert-deftest quiver-paint-counts-native-updates-and-skips ()
  (let ((quiver--native-updates 0)
        (quiver--native-skips 0)
        (outcomes '(t :unchanged t)))
    (cl-letf (((symbol-function 'quiver-native-update)
               (lambda (&rest _) (pop outcomes))))
      (dotimes (_ 3) (quiver--paint [0.0 0.0 10.0 10.0] '([0.0])
                                    [0.0 0.0 0.0 1.0 1.0] nil))
      (should (= quiver--native-updates 2))
      (should (= quiver--native-skips 1)))))
