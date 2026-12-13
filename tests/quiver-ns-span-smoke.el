;;; quiver-ns-span-smoke.el --- Interactive public spanning NS smoke -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver-mode)
(load (expand-file-name "tests/quiver-spanning-fixture.el" quiver--directory) nil t)

(defvar quiver-ns-span-fixture nil)
(defvar quiver-ns-span-sides '(right below))
(defvar quiver-ns-span-stage nil)
(defvar quiver-ns-span-deadline nil)
(defvar quiver-ns-span-session nil)
(defvar quiver-ns-span-renderer nil)
(defvar quiver-ns-span-original nil)

(defun quiver-ns-span-state (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-ns-span-check (session)
  "Check the actual native clip and path, independently of the prompt."
  (let* ((info (quiver-ns-span-state session))
         (geometry (quiver--session-last-geometry session))
         (clip (plist-get geometry :clip))
         (x (+ (plist-get info :origin-x) (aref clip 0)))
         (y (+ (plist-get info :origin-y)
               (if (plist-get info :flipped) (aref clip 1)
                 (- (plist-get info :height) (aref clip 1) (aref clip 3))))))
    (unless (and (plist-get info :bound) (plist-get info :attached)
                 (= 1 (plist-get info :curves))
                 (= x (plist-get info :x)) (= y (plist-get info :y))
                 (= (aref clip 2) (plist-get info :clip-width))
                 (= (aref clip 3) (plist-get info :clip-height))
                 (= (plist-get info :scale) (plist-get info :layer-scale)))
      (error "NS spanning layer does not match geometry: %S / %S" info geometry))
    info))

(defun quiver-ns-span-await (stage)
  (setq quiver-ns-span-stage 'waiting
        quiver-ns-span-deadline (+ (float-time) 10))
  (run-at-time .25 nil #'quiver-ns-span-poll stage))

(defun quiver-ns-span-poll (stage)
  (let* ((fixture quiver-ns-span-fixture)
         (session (if (eq stage 'hidden) (quiver-span-test-hidden-p fixture)
                    (quiver-span-test-ready fixture (if (eq stage 'local) 'local 'expanded)))))
    (cond
     (session
      (if (eq stage 'hidden)
          (let ((info (quiver-ns-span-state session)))
            (unless (and (plist-get info :bound) (not (plist-get info :attached)))
              (error "Hidden NS spanning layer still attached: %S" info)))
        (quiver-ns-span-check session))
      (pcase stage
        ('expanded
         (setq quiver-ns-span-original (quiver--session-last-geometry session)
               quiver-ns-span-session session)
         (message "NS span: verify crossing; click bravo in the other split, then F8"))
        ('local
         (setq quiver-ns-span-session session
               quiver-ns-span-renderer (quiver--session-renderer session))
         (message "Verify the arrow is confined to the original split; F8 hides it"))
        ('hidden
         (unless (and (eq session quiver-ns-span-session)
                      (eq (quiver--session-renderer session) quiver-ns-span-renderer))
           (error "Hide replaced the NS session"))
         (message "Verify no arrow remains (definition highlight is expected); F8 restores"))
        ('restored
         (unless (and (eq session quiver-ns-span-session)
                      (eq (quiver--session-renderer session) quiver-ns-span-renderer)
                      (equal quiver-ns-span-original (quiver--session-last-geometry session)))
           (error "Restore changed NS ownership or geometry"))
         (message "Verify the original spanning arrow returned; F8 clears it")))
      (setq quiver-ns-span-stage stage))
     ((< (float-time) quiver-ns-span-deadline)
      (run-at-time .25 nil #'quiver-ns-span-poll stage))
     (t (error "NS spanning %S timed out: %S" stage quiver--controllers)))))

(defun quiver-ns-span-start-next ()
  (if (null quiver-ns-span-sides)
      (progn
        (setq quiver-ns-span-stage nil)
        (message "NS spanning smoke passed in both orientations; starting frame smoke")
        (load (expand-file-name "tests/quiver-frame-smoke.el" quiver--directory) nil t))
    (let ((previous quiver-ns-span-fixture))
      (setq quiver-ns-span-fixture (quiver-span-test-setup (pop quiver-ns-span-sides)))
      (when previous (kill-buffer (quiver-span-fixture-buffer previous))))
    (with-current-buffer (quiver-span-fixture-buffer quiver-ns-span-fixture)
      (use-local-map (make-sparse-keymap))
      (local-set-key [f8] #'quiver-ns-span-next))
    (quiver-span-test-assert-layout quiver-ns-span-fixture 'expanded)
    (quiver-span-test-enable quiver-ns-span-fixture)
    (quiver-ns-span-await 'expanded)))

(defun quiver-ns-span-next ()
  "Advance using F8 after checking the actual arrows and physical input."
  (interactive)
  (let ((fixture quiver-ns-span-fixture))
    (pcase quiver-ns-span-stage
      ('expanded
       (unless (and (eq (selected-window) (quiver-span-fixture-other fixture))
                    (quiver--contains-p (quiver-span-fixture-target fixture) (point)))
         (user-error "Click the bravo glyph in the other split before F8"))
       (let ((peer (quiver-span-test-ready fixture 'expanded)))
         (unless peer (user-error "Wait for the cached reference drawing, then press F8"))
         (quiver-ns-span-check peer)
         (unless (and (not (quiver--session-owned-p quiver-ns-span-session))
                      (not (plist-get (quiver-ns-span-state quiver-ns-span-session) :bound)))
           (error "Old selected split retained its layer")))
       (select-window (quiver-span-fixture-owner fixture))
       (quiver-span-test-layout fixture 'local)
       (quiver-ns-span-await 'local))
      ('local
       (quiver-span-test-layout fixture 'hidden)
       (quiver-ns-span-await 'hidden))
      ('hidden
       (quiver-span-test-layout fixture 'expanded)
       (quiver-ns-span-await 'restored))
      ('restored
       (quiver-span-test-disable fixture)
       (unless (not (plist-get (quiver-ns-span-state quiver-ns-span-session) :bound))
         (error "NS spanning layer remained bound after disable"))
       (setq quiver-ns-span-stage 'cleared)
       (message "Verify all arrows are gone; F8 continues to the next orientation"))
      ('cleared (quiver-ns-span-start-next))
      (_ (user-error "Wait for the graphical stage prompt")))))

(run-at-time .5 nil #'quiver-ns-span-start-next)
;;; quiver-ns-span-smoke.el ends here
