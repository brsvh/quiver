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

(defun quiver-test--session-registry (session)
  "Make an isolated registry containing SESSION for a unit test."
  (list (cons (quiver--session-window session) session)))

(ert-deftest quiver-clear-is-idempotent-and-releases-markers ()
  (with-temp-buffer
    (insert "abc def")
    (let* ((source (quiver--make-range '(1 . 4) (current-buffer)))
           (target (quiver--make-range '(5 . 8) (current-buffer)))
           (quiver--sessions (quiver-test--session-registry (quiver--session-create
                                     :buffer (current-buffer) :source source :targets (list target)))))
      (quiver-clear)
      (quiver-clear)
      (should-not (quiver--current-session))
      (should-not (marker-buffer (quiver--range-start source)))
      (should-not (marker-buffer (quiver--range-end target))))))

(ert-deftest quiver-spanning-geometry-preserves-local-curves-and-budget ()
  (dolist (side '(right below))
    (save-window-excursion
      (delete-other-windows)
      (with-temp-buffer
        (insert "aaa bbb ccc ddd")
        (let* ((owner (selected-window))
               (sibling (split-window owner nil side))
               (buffer (current-buffer))
               (source (quiver--make-range '(1 . 4) buffer))
               (targets (mapcar (lambda (range) (quiver--make-range range buffer))
                                '((5 . 8) (9 . 12) (13 . 16) (9 . 12))))
               (session (quiver--session-create :window owner :buffer buffer
                                                :source source :targets targets
                                                :spanning t))
               (sibling-edges (if (eq side 'right) '(230 40 430 240)
                                '(20 250 220 450)))
               (remote-visible t)
               (quiver-routing 'adaptive)
               (quiver-arrow-gap 3.0)
               (quiver-line-width 1.8)
               (quiver-lane-spacing 8.0)
               (quiver-max-arrows 20))
          (set-window-buffer owner buffer)
          (set-window-buffer sibling buffer)
          (unwind-protect
              (cl-letf (((symbol-function 'window-inside-pixel-edges)
                         (lambda (&optional window)
                           (if (eq window owner) '(20 40 220 240) sibling-edges)))
                        ((symbol-function 'quiver--range-rect)
                         (lambda (range window _width _height)
                           (pcase (car (quiver--range-positions range))
                             (1 (when (eq window owner) '(40 40 65 54)))
                             ;; Visible in both views: use the owner once.
                             (5 '(100 80 125 94))
                             (9 (when (and remote-visible (eq window sibling))
                                  '(50 120 75 134)))
                             (_ nil)))))
                (let* ((geometry (quiver--session-geometry session))
                       (curves (plist-get geometry :curves))
                       (clip (plist-get geometry :clip))
                       (expected-local (car (quiver--route-curves
                                             '(40 40 65 54) '((100 80 125 94))
                                             200 200 20)))
                       (remote-rect (if (eq side 'right)
                                        '(260 120 285 134)
                                      '(50 330 75 344)))
                       (expected-remote
                        (car (quiver--route-curves
                              '(40 40 65 54) (list remote-rect)
                              (aref clip 2) (aref clip 3) 19))))
                  (should (equal clip (if (eq side 'right)
                                         [20.0 40.0 410.0 200.0]
                                       [20.0 40.0 200.0 410.0])))
                  (should (= 2 (length curves)))
                  (should (equal (car curves) expected-local))
                  (should (equal (cadr curves) expected-remote))
                  (should (eq (selected-window) owner))
                  (let ((quiver-max-arrows 1))
                    (should (equal (quiver--session-geometry session)
                                   (list :clip [20.0 40.0 200.0 200.0]
                                         :curves (list expected-local)
                                         :source '(40 40 65 54)))))
                  (setq remote-visible nil)
                  (should (equal (quiver--session-geometry session)
                                 (list :clip [20.0 40.0 200.0 200.0]
                                       :curves (list expected-local)
                                       :source '(40 40 65 54))))
                  (setq remote-visible t)
                  (should (equal geometry (quiver--session-geometry session)))))
            (quiver--free-range source)
            (mapc #'quiver--free-range targets)))))))

(ert-deftest quiver-spanning-geometry-can-find-definition-in-another-view ()
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (insert "aaa bbb")
      (let* ((owner (selected-window))
             (sibling (split-window-right))
             (buffer (current-buffer))
             (source (quiver--make-range '(1 . 4) buffer))
             (target (quiver--make-range '(5 . 8) buffer))
             (session (quiver--session-create :window owner :buffer buffer
                                              :source source :targets (list target)
                                              :spanning t))
             (quiver-routing 'adaptive)
             (quiver-max-arrows 20))
        (set-window-buffer owner buffer)
        (set-window-buffer sibling buffer)
        (unwind-protect
            (cl-letf (((symbol-function 'window-inside-pixel-edges)
                       (lambda (&optional window)
                         (if (eq window owner) '(230 40 430 240) '(20 40 220 240))))
                      ((symbol-function 'quiver--range-rect)
                       (lambda (range window _width _height)
                         (cond
                          ((and (eq range source) (eq window sibling)) '(30 50 60 64))
                          ((and (eq range target) (eq window owner)) '(80 70 110 84))))))
              (let ((geometry (quiver--session-geometry session)))
                (should (equal (plist-get geometry :clip) [20.0 40.0 410.0 200.0]))
                (should (equal (plist-get geometry :source) '(30 50 60 64)))
                (should (= 1 (length (plist-get geometry :curves))))
                ;; A local-only session must not adopt another window.
                (setf (quiver--session-spanning session) nil)
                (should-not (plist-get (quiver--session-geometry session) :curves))
                (setf (quiver--session-spanning session) t)
                (with-temp-buffer
                  (set-window-buffer sibling (current-buffer))
                  (should-not (plist-get (quiver--session-geometry session) :curves)))
                (should (eq (selected-window) owner))))
          (quiver--free-range source)
          (quiver--free-range target))))))

(ert-deftest quiver-native-bind-restores-original-title-on-error ()
  ;; Use a real Emacs frame; mocking built-in subrs triggers native trampolines.
  (let* ((frame (selected-frame))
         (original (frame-parameter frame 'title))
         (seen-title nil))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title "Original")
          (cl-letf (((symbol-function 'quiver-native-bind)
                     (lambda (handle token)
                       (should (eq handle 'test-handle))
                       (setq seen-title (frame-parameter frame 'title))
                       (unless (equal token seen-title)
                         (error "Unexpected frame title"))
                       (error "Failed"))))
            (should-error (quiver--ns-bind 'test-handle frame))
            (should (string-prefix-p "quiver-" seen-title))
            (should (equal (frame-parameter frame 'title) "Original"))))
      (set-frame-parameter frame 'title original))))

(ert-deftest quiver-ns-factory-isolates-native-handles ()
  (let ((created 0) (cleared nil) (updated nil)
        (a (quiver--ns-instantiate nil))
        (b (quiver--ns-instantiate nil)))
    (cl-letf (((symbol-function 'quiver-native-create)
               (lambda () (cl-incf created)))
              ((symbol-function 'quiver--ns-bind) #'ignore)
              ((symbol-function 'quiver-native-clear)
               (lambda (handle) (push handle cleared)))
              ((symbol-function 'quiver-native-update)
               (lambda (handle &rest _) (push handle updated) t))
              ((symbol-function 'quiver-native-state)
               (lambda (handle) (list :bound t :width handle :scale 2.0))))
      (funcall (quiver--renderer-bind a) nil)
      (funcall (quiver--renderer-bind b) nil)
      (should (= 2 created))
      (funcall (quiver--renderer-update a) [] [] [] nil)
      (funcall (quiver--renderer-update b) [] [] [] nil)
      (should (equal updated '(2 1)))
      (funcall (quiver--renderer-clear a))
      (funcall (quiver--renderer-clear a))
      (should (equal cleared '(1)))
      (should-not (plist-get (funcall (quiver--renderer-inspect a)) :bound))
      (should (= (plist-get (funcall (quiver--renderer-inspect b)) :width) 2))
      (should-error (funcall (quiver--renderer-geometry-key a)))
      (should (equal (funcall (quiver--renderer-geometry-key b))
                     '(2 nil nil nil nil 2.0 nil nil)))
      (funcall (quiver--renderer-clear b))
      (should (equal cleared '(2 1))))))

(ert-deftest quiver-renderer-releases-session-when-window-changes-buffer ()
  (save-window-excursion
    (with-temp-buffer
      (insert "abc def")
      (let* ((window (selected-window))
             (buffer (current-buffer))
             (source (quiver--make-range '(1 . 4) buffer))
             (target (quiver--make-range '(5 . 8) buffer))
             (quiver--sessions (quiver-test--session-registry (quiver--session-create
                               :window window :buffer buffer
                               :source source :targets (list target)))))
        (set-window-buffer window buffer)
        (should (quiver--window-valid-p (quiver--current-session)))
        (with-temp-buffer
          (set-window-buffer window (current-buffer))
          (should-not (quiver--session-ready-p (quiver--current-session)))
          (should-not (quiver--current-session))
          (should-not (marker-buffer (quiver--range-start source)))
          (should-not (marker-buffer (quiver--range-end target))))))))

(ert-deftest quiver-renderer-ignores-retired-redraw ()
  (let* ((old (quiver--session-create))
         (new (quiver--session-create :timer (run-at-time 3600 nil #'ignore)))
         (quiver--sessions (list (cons nil new))))
    (unwind-protect
        (let ((timer (quiver--session-timer new)))
          (quiver--refresh old)
          (should (eq (quiver--current-session) new))
          (should (eq (quiver--session-timer new) timer)))
      (quiver--cancel-redraw new))))

(ert-deftest quiver-geometry-watch-queues-only-changed-current-session ()
  (let* ((key '(t t 800 600 1 0))
         (renderer (quiver--renderer-create :name 'test :clear #'ignore
                                            :geometry-key (lambda () key)))
         (session (quiver--session-create :renderer renderer))
         (retired (quiver--session-create :renderer renderer))
         (quiver--sessions (quiver-test--session-registry session))
         (queued 0))
    (unwind-protect
        (cl-letf (((symbol-function 'quiver--queue-session)
                   (lambda (&rest _) (cl-incf queued))))
          (quiver--watch-geometry session)
          (should (timerp (quiver--session-geometry-timer session)))
          (should (equal (quiver--session-geometry-key session) key))
          (quiver--poll-geometry session)
          (should (= queued 0))
          ;; The logical dimensions are unchanged, but the backing scale is not.
          (setq key '(t t 800 600 2 1))
          (quiver--poll-geometry retired)
          (should (= queued 0))
          (quiver--poll-geometry session)
          (should (= queued 1))
          (quiver--poll-geometry session)
          (should (= queued 1))
          ;; Native invalidation can matter even if the dimensions and scale
          ;; are unchanged by the time the main thread samples them again.
          (setq key '(t t 800 600 2 2))
          (quiver--poll-geometry session)
          (should (= queued 2))
          (quiver-clear)
          (should-not (quiver--session-geometry-timer session))
          (quiver--poll-geometry session)
          (should (= queued 2)))
      (quiver-clear))))

(ert-deftest quiver-geometry-watch-reports-inspection-failure ()
  (let* ((notifications nil)
         (renderer (quiver--renderer-create
                    :name 'test :hide #'ignore :clear #'ignore
                    :geometry-key (lambda () (error "Lost widget"))))
         (session (quiver--session-create
                   :renderer renderer
                   :status-function (lambda (owner err)
                                      (push (cons owner err) notifications))))
         (quiver--sessions (quiver-test--session-registry session)))
    (unwind-protect
        (progn
          (quiver--poll-geometry session)
          (should (equal (quiver--session-last-error session) '(error "Lost widget")))
          (should (equal notifications (list (cons session '(error "Lost widget")))))
          (quiver--poll-geometry (quiver--session-create :renderer renderer))
          (should (= 1 (length notifications))))
      (quiver-clear))))

(ert-deftest quiver-geometry-watch-is-opt-in ()
  (let* ((renderer (quiver--renderer-create :name 'test :clear #'ignore))
         (session (quiver--session-create :renderer renderer))
         (quiver--sessions (quiver-test--session-registry session)))
    (quiver--watch-geometry session)
    (should-not (quiver--session-geometry-timer session))
    (quiver-clear)))

(ert-deftest quiver-renderer-manual-pinned-automatic-selected-only ()
  (save-window-excursion
    (with-temp-buffer
      (let* ((first (selected-window))
             (buffer (current-buffer))
             (second (split-window-below))
             (quiver--sessions (quiver-test--session-registry (quiver--session-create
                               :window first :buffer buffer)))
             (hidden 0))
        (set-window-buffer first buffer)
        (set-window-buffer second buffer)
        (select-window second)
        (cl-letf (((symbol-function 'quiver--hide-surface)
                   (lambda (&optional _) (cl-incf hidden))))
          (should (quiver--session-ready-p (quiver--current-session)))
          (setf (quiver--session-automatic (quiver--current-session)) t)
          (should-not (quiver--session-ready-p (quiver--current-session)))
          (should (= hidden 1))
          (should (quiver--current-session)))))))

(ert-deftest quiver-paint-counts-native-updates-and-skips ()
  (let ((quiver--native-updates 0)
        (quiver--native-skips 0)
        (quiver--sessions (quiver-test--session-registry (quiver--session-create :renderer (quiver--ns-instantiate nil))))
        (outcomes '(t :unchanged t)))
    (cl-letf (((symbol-function 'quiver-native-update)
               (lambda (&rest _) (pop outcomes))))
      (dotimes (_ 3) (quiver--paint [0.0 0.0 10.0 10.0] '([0.0])
                                    [0.0 0.0 0.0 1.0 1.0] nil))
      (should (= quiver--native-updates 2))
      (should (= quiver--native-skips 1)))))

(defmacro quiver-test--adaptive (&rest body)
  `(let ((quiver-routing 'adaptive)
         (quiver-arrow-gap 3.0)
         (quiver-line-width 1.8)
         (quiver-lane-spacing 8.0))
     ,@body))

(ert-deftest quiver-adaptive-same-row-compact-curve ()
  (quiver-test--adaptive
   (let ((curve (car (quiver--route-curves
                      '(40 40 70 56) '((80 40 110 56)) 400 300 20))))
     (should (= (aref curve 0) 55.0))
     (should (= (aref curve 1) 37.0))
     (should (= (aref curve 6) 95.0))
     (should (= (aref curve 7) 37.0))
     (should (< 17.0 (aref curve 3) 37.0))
     (should (= (aref curve 3) (aref curve 5))))))

(ert-deftest quiver-adaptive-switches-side-near-edges ()
  (quiver-test--adaptive
   (let ((top (car (quiver--route-curves
                    '(40 2 70 18) '((80 2 110 18)) 400 300 20)))
         (right (car (quiver--route-curves
                      '(330 40 370 56) '((360 80 399 96)) 400 300 20))))
     (should (= (aref top 1) 21.0))
     (should (> (aref top 5) (aref top 7)))
     (should (= (aref right 0) 327.0))
     (should (< (aref right 4) (aref right 6))))))

(ert-deftest quiver-adaptive-fans-and-separates-side-lanes ()
  (quiver-test--adaptive
   (let* ((curves (quiver--route-curves
                   '(100 40 150 56)
                   '((100 80 120 96) (90 110 120 126) (80 140 110 156))
                   400 300 20))
          (a (nth 0 curves)) (b (nth 1 curves)) (c (nth 2 curves)))
     (should (= 3 (length curves)))
     (should (< (aref a 1) (aref b 1) (aref c 1)))
     (should (> (aref a 2) (aref b 2) (aref c 2)))
     (dolist (curve curves)
       (should (= (aref curve 0) 97.0))
       (should (< (aref curve 4) (aref curve 6)))))))

(ert-deftest quiver-adaptive-nearest-budget-is-order-independent ()
  (quiver-test--adaptive
   (let* ((source '(100 40 150 56))
          (near '(160 40 180 56))
          (far '(200 200 240 216))
          (a (quiver--route-curves source (list far near near) 400 300 1))
          (b (quiver--route-curves source (list near far) 400 300 1)))
     (should (= 1 (length a)))
     (should (equal a b))
     (should (equal a (quiver--route-curves source (list near) 400 300 1))))))

(ert-deftest quiver-adaptive-compresses-lanes-in-a-narrow-corridor ()
  (quiver-test--adaptive
   (let* ((source '(12 20 40 36))
          (targets '((12 60 30 76) (12 95 30 111) (12 130 30 146)))
          (curves (quiver--route-curves source targets 46 200 20))
          (a (nth 0 curves)) (b (nth 1 curves)) (c (nth 2 curves)))
     (should (= 3 (length curves)))
     (should (> (aref a 2) (aref b 2) (aref c 2) 0.0))
     (should (< (- (aref a 2) (aref b 2)) quiver-lane-spacing))
     (dolist (curve curves)
       (dotimes (i 4)
         (should (<= 0 (aref curve (* i 2)) 46))
         (should (<= 0 (aref curve (1+ (* i 2))) 200)))))))

(ert-deftest quiver-adaptive-omits-overlaps-and-impossible-routes ()
  (quiver-test--adaptive
   (should-not (quiver--route-curves '(2 10 10 26)
                                    '((2 10 10 26) (3 12 9 24))
                                    100 200 20))
   (should-not (quiver--route-curves '(1 10 11 26) '((1 40 11 56))
                                    12 100 20))
   (should-not (quiver--route-curves '(10 10 20 26) '((30 10 40 26))
                                    100 100 0))))

(ert-deftest quiver-adaptive-respects-gap-and-lane-spacing ()
  (quiver-test--adaptive
   (let* ((quiver-arrow-gap 4.0)
          (quiver-lane-spacing 2.0)
          (curves (quiver--route-curves '(100 40 150 56)
                                        '((90 80 120 96) (90 110 120 126))
                                        400 300 20)))
     (should (= 2 (length curves)))
     (should (= 96.0 (aref (car curves) 0)))
     (should (= 86.0 (aref (car curves) 6)))
     (should (= 2.0 (- (aref (car curves) 2)
                        (aref (cadr curves) 2)))))))

(ert-deftest quiver-adaptive-uses-independent-lanes-for-each-side ()
  (quiver-test--adaptive
   (let* ((source '(100 40 150 56))
          (left '(40 80 80 96))
          (right '(180 80 220 96))
          (both (quiver--route-curves source (list right left) 400 300 20)))
     (should (= 2 (length both)))
     (should (equal (car both)
                    (car (quiver--route-curves source (list left) 400 300 20))))
     (should (equal (cadr both)
                    (car (quiver--route-curves source (list right) 400 300 20)))))))

(ert-deftest quiver-classic-routing-preserves-original-geometry ()
  (let* ((quiver-routing 'classic)
         (source '(100 30 150 42))
         (targets '((70 60 120 72) (170 60 220 72))))
    (should (equal (quiver--route-curves source targets 400 300 20)
                   (list (quiver--curve source (car targets) 400 300 0)
                         (quiver--curve source (cadr targets) 400 300 1))))))

(ert-deftest quiver-renderer-selects-only-registered-window-systems ()
  (should (eq quiver--ns-renderer (quiver--renderer-for-system 'ns)))
  (should (eq quiver--x11-renderer (quiver--renderer-for-system 'x)))
  (should (eq quiver--pgtk-renderer (quiver--renderer-for-system 'pgtk)))
  (should (eq (quiver--renderer-for-system 'w32) quiver--w32-renderer))
  (should-not (quiver--renderer-for-system nil)))

(ert-deftest quiver-pgtk-bind-restores-title-on-error ()
  (let* ((frame (selected-frame))
         (original (frame-parameter frame 'title))
         (seen-title nil))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title "Original")
          (cl-letf (((symbol-function 'quiver-pgtk-bind)
                     (lambda (handle token)
                       (should (eq handle 'test-handle))
                       (setq seen-title (frame-parameter frame 'title))
                       (should (equal token seen-title))
                       (error "Missing Wayland widget"))))
            (should-error (quiver--pgtk-bind 'test-handle frame))
            (should (string-prefix-p "quiver-pgtk-" seen-title))
            (should (equal (frame-parameter frame 'title) "Original"))))
      (set-frame-parameter frame 'title original))))

(ert-deftest quiver-pgtk-factory-isolates-native-handles ()
  (let ((created 0) (cleared nil) (updated nil)
        (a (quiver--pgtk-instantiate nil))
        (b (quiver--pgtk-instantiate nil)))
    (cl-letf (((symbol-function 'quiver-pgtk-create)
               (lambda () (cl-incf created)))
              ((symbol-function 'quiver--pgtk-bind) #'ignore)
              ((symbol-function 'quiver-pgtk-clear)
               (lambda (handle) (push handle cleared)))
              ((symbol-function 'quiver-pgtk-update)
               (lambda (handle &rest _) (push handle updated) t))
              ((symbol-function 'quiver-pgtk-inspect)
               (lambda (handle) (list :bound t :width handle))))
      (funcall (quiver--renderer-bind a) nil)
      (funcall (quiver--renderer-bind b) nil)
      (should (= 2 created))
      (funcall (quiver--renderer-update a) [] [] [] nil)
      (funcall (quiver--renderer-update b) [] [] [] nil)
      (should (equal updated '(2 1)))
      (funcall (quiver--renderer-clear a))
      (funcall (quiver--renderer-clear a))
      (should (equal cleared '(1)))
      (should-not (plist-get (funcall (quiver--renderer-inspect a)) :bound))
      (should (equal (plist-get (funcall (quiver--renderer-inspect b)) :width) 2))
      (should-error (funcall (quiver--renderer-geometry-key a)))
      (funcall (quiver--renderer-clear b))
      (should (equal cleared '(2 1))))))

(ert-deftest quiver-pgtk-rejects-terminal-frame ()
  (unless (display-graphic-p)
    (should-error (quiver--pgtk-load (selected-frame) quiver--directory)
                  :type 'user-error)))

(ert-deftest quiver-renderer-dispatches-and-clears-its-own-backend ()
  (save-window-excursion
    (with-temp-buffer
      (insert "abc def")
      (let* ((window (selected-window))
             (events nil)
             (backend (quiver--renderer-create
                       :name 'fake
                       :load (lambda (&rest _) (push 'load events))
                       :bind (lambda (_) (push 'bind events))
                       :update (lambda (&rest _) (push 'update events) :unchanged)
                       :hide (lambda () (push 'hide events))
                       :clear (lambda () (push 'clear events))))
             (quiver--renderers (list (cons (window-system) backend)))
             (quiver--sessions nil))
        (set-window-buffer window (current-buffer))
        (unwind-protect
            (progn
              (quiver-draw window '(1 . 4) '((5 . 8)))
              (should (eq backend (quiver--session-renderer (quiver--current-session))))
              ;; The session continues to own its original backend even
              ;; if the registry changes after binding.
              (setq quiver--renderers nil)
              (quiver--paint [0.0 0.0 10.0 10.0] '([0.0])
                             [0.0 0.0 0.0 1.0 1.0] nil)
              (quiver--hide-surface)
              (quiver-clear)
              (quiver-clear)
              (should (equal (reverse events) '(load bind update hide clear))))
          (quiver-clear))))))

(ert-deftest quiver-renderer-cleans-up-partial-bind-failure ()
  (save-window-excursion
    (with-temp-buffer
      (insert "abc def")
      (let* ((window (selected-window))
             (cleared 0)
             (backend (quiver--renderer-create
                       :name 'fake :load #'ignore
                       :bind (lambda (_) (error "Partial bind"))
                       :clear (lambda () (cl-incf cleared))))
             (quiver--renderers (list (cons (window-system) backend)))
             (quiver--sessions nil))
        (set-window-buffer window (current-buffer))
        (unwind-protect
            (progn
              (should-error (quiver-draw window '(1 . 4) '((5 . 8))))
              (should (= cleared 1))
              (should-not (quiver--current-session)))
          (quiver-clear))))))

(ert-deftest quiver-renderer-unsupported-frame-does-not-retire-live-session ()
  (save-window-excursion
    (with-temp-buffer
      (insert "abc def")
      (let* ((window (selected-window))
             (backend (quiver--renderer-create :name 'fake :clear #'ignore))
             (old (quiver--session-create :window window :buffer (current-buffer)
                                          :renderer backend))
             (quiver--renderers nil)
             (quiver--sessions (quiver-test--session-registry old)))
        (set-window-buffer window (current-buffer))
        (unwind-protect
            (progn
              (should-error (quiver-draw window '(1 . 4) '((5 . 8))) :type 'user-error)
              (should (eq old (quiver--current-session))))
          (quiver-clear))))))

;; Load the optional Lisp adapter explicitly for protocol-only unit tests.
;; No X server, compiler or helper executable is needed.
(require 'quiver-x11-alpha)

(ert-deftest quiver-alpha-acknowledgement-ignores-retired-generations ()
  (let* ((process (make-pipe-process :name "quiver-test-alpha" :noquery t))
         (worker (quiver-alpha--worker-create :process process :serial 3
                                               :status 'pending)))
    (unwind-protect
        (progn
          (quiver-alpha--filter worker process "ready\ndrawn 2 88 0 0\n")
          (should (eq (quiver-alpha--worker-status worker) 'pending))
          (should-not (quiver-alpha--worker-info worker))
          (quiver-alpha--filter worker process "drawn 3 99")
          (should-not (quiver-alpha--worker-info worker))
          (quiver-alpha--filter worker process " 10 20\n")
          (should (eq (quiver-alpha--worker-status worker) 'drawn))
          (should (= (plist-get (quiver-alpha--worker-info worker) :window) 99))
          (quiver-alpha--filter worker process "hidden 2\n")
          (should (quiver-alpha--worker-info worker))
          (quiver-alpha--filter worker process "hidden 3\n")
          (should-not (quiver-alpha--worker-info worker)))
      (quiver-alpha--stop worker))))

(ert-deftest quiver-alpha-timeout-does-not-retire-newer-command ()
  (let ((worker (quiver-alpha--worker-create
                 :process 'worker :serial 4 :key '(current) :status 'pending)))
    (unwind-protect
        (progn
          (quiver-alpha--arm-timeout worker)
          (quiver-alpha--timed-out worker 'old-worker 4)
          (quiver-alpha--timed-out worker 'worker 3)
          (should (eq (quiver-alpha--worker-process worker) 'worker))
          (quiver-alpha--timed-out worker 'worker 4)
          (should-not (quiver-alpha--worker-process worker))
          (should-not (quiver-alpha--worker-key worker))
          (should (eq (quiver-alpha--worker-status worker) 'fallback)))
      (quiver-alpha--stop worker))))

(ert-deftest quiver-alpha-missing-helper-uses-its-own-child ()
  (let* ((directory (make-temp-file "quiver-no-helper-" t))
         (bound nil) (painted nil) (cleared 0)
         (child (quiver--renderer-create
                 :bind (lambda (frame) (setq bound frame))
                 :update (lambda (&rest args) (setq painted args) t)
                 :clear (lambda () (cl-incf cleared))))
         (worker (quiver-alpha--worker-create
                  :helper (expand-file-name "missing" directory) :child child)))
    (unwind-protect
        (progn
          (quiver-alpha--bind worker (selected-frame))
          (should (eq bound (selected-frame)))
          (should (eq (quiver-alpha--worker-status worker) 'fallback))
          (should (quiver-alpha--update worker [0.0 0.0 10.0 10.0] []
                                        [0.0 0.0 1.0 1.0 1.0] nil))
          (should (equal painted '([0.0 0.0 10.0 10.0] []
                                   [0.0 0.0 1.0 1.0 1.0] nil)))
          (quiver-alpha--clear worker)
          (should (= cleared 1)))
      (delete-directory directory t))))

(ert-deftest quiver-x11-compositor-replies-preserve-binary-mode ()
  (let ((binary (quiver-alpha--worker-create :mode 'binary :serial 1 :status 'pending))
        (alpha (quiver-alpha--worker-create :mode 'alpha :serial 1 :status 'pending)))
    (quiver-alpha--accept-line binary "drawn 1 11 10 20")
    (quiver-alpha--accept-line alpha "drawn 1 22 10 20")
    (should (eq (plist-get (quiver-alpha--worker-info binary) :opacity-mode) 'binary))
    (should (eq (plist-get (quiver-alpha--worker-info alpha) :opacity-mode) 'alpha))
    (should (eq (plist-get (quiver-alpha--worker-info binary) :placement) 'sibling))
    (should (eq (plist-get (quiver-alpha--worker-info alpha) :placement) 'sibling))))

(ert-deftest quiver-alpha-workers-isolate-acknowledgements-and-fallback ()
  (let* ((p (make-pipe-process :name "quiver-alpha-a" :noquery t))
         (q (make-pipe-process :name "quiver-alpha-b" :noquery t))
         (a (quiver-alpha--worker-create :process p :serial 1 :status 'pending))
         (b (quiver-alpha--worker-create :process q :serial 1 :status 'pending)))
    (unwind-protect
        (progn
          (quiver-alpha--arm-timeout a)
          (quiver-alpha--arm-timeout b)
          (quiver-alpha--filter a p "drawn 1 11")
          (quiver-alpha--filter b q "drawn 1 22 10 20\n")
          (should (eq (quiver-alpha--worker-status a) 'pending))
          (should (eq (quiver-alpha--worker-status b) 'drawn))
          (quiver-alpha--filter a p " 0 0\n")
          (should (= (plist-get (quiver-alpha--worker-info a) :window) 11))
          (should (= (plist-get (quiver-alpha--worker-info b) :window) 22))
          (quiver-alpha--filter a p "invalid\n")
          (should (eq (quiver-alpha--worker-status a) 'fallback))
          (should (quiver-alpha--worker-failure a))
          (quiver-alpha--filter a p "drawn 1 33 0 0\n")
          (should-not (quiver-alpha--worker-info a))
          (should (quiver-alpha--live-p b))
          (should (eq (quiver-alpha--worker-status b) 'drawn))
          (should (= (plist-get (quiver-alpha--worker-info b) :window) 22)))
      (quiver-alpha--stop a)
      (quiver-alpha--stop b))))
