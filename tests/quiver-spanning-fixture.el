;;; quiver-spanning-fixture.el --- Real public same-document spans -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver-mode)
(require 'cl-lib)

(cl-defstruct quiver-span-fixture
  owner other buffer source target expanded-start local-start remote-start hidden-start)

(defvar-local quiver-span-test-binding nil)

(defun quiver-span-test-provider (query deliver)
  "Return only the fixture binding containing QUERY's position."
  (funcall deliver
           (when (quiver--result-contains-p quiver-span-test-binding
                                             (quiver-query-position query))
             quiver-span-test-binding))
  nil)

(defun quiver-span-test-line (fixture line)
  (with-current-buffer (quiver-span-fixture-buffer fixture)
    (save-excursion
      (goto-char (point-min))
      (forward-line line)
      (point))))

(defun quiver-span-test-view (window start position)
  (set-window-point window position)
  (set-window-start window start)
  (set-window-hscroll window 0)
  (set-window-vscroll window 0))

(defun quiver-span-test-layout (fixture kind)
  "Set actual viewports without calling a renderer or querying semantics."
  (let ((owner (quiver-span-fixture-owner fixture))
        (other (quiver-span-fixture-other fixture)))
    (quiver-span-test-view
     owner (if (eq kind 'local)
               (quiver-span-fixture-local-start fixture)
             (quiver-span-fixture-expanded-start fixture))
     (car (quiver-span-fixture-source fixture)))
    (if (eq kind 'hidden)
        (quiver-span-test-view other (quiver-span-fixture-hidden-start fixture)
                               (quiver-span-fixture-hidden-start fixture))
      (quiver-span-test-view other (quiver-span-fixture-remote-start fixture)
                             (car (quiver-span-fixture-target fixture))))
    (redisplay t)))

(defun quiver-span-test-rect (fixture range window)
  "Get actual visible glyph geometry, or nil; do not mock redisplay."
  (let ((marker-range (quiver--make-range range (quiver-span-fixture-buffer fixture)))
        (edges (window-inside-pixel-edges window)))
    (unwind-protect
        (quiver--range-rect marker-range window
                            (quiver--edge-width edges) (quiver--edge-height edges))
      (quiver--free-range marker-range))))

(defun quiver-span-test-assert-layout (fixture kind)
  (let ((owner (quiver-span-fixture-owner fixture))
        (other (quiver-span-fixture-other fixture))
        (source (quiver-span-fixture-source fixture))
        (target (quiver-span-fixture-target fixture)))
    (unless (and (quiver-span-test-rect fixture source owner)
                 (not (quiver-span-test-rect fixture source other))
                 (eq (and (quiver-span-test-rect fixture target owner) t)
                     (eq kind 'local))
                 (eq (and (quiver-span-test-rect fixture target other) t)
                     (not (eq kind 'hidden))))
      (error "Unexpected %S viewport: %S / %S" kind
             (mapcar #'window-start (list owner other))
             (mapcar #'window-end (list owner other))))))

(defun quiver-span-test-setup (side)
  "Create real same-buffer splits with separately visible endpoints."
  (delete-other-windows)
  (let* ((owner (selected-window))
         (other (split-window owner nil side))
         (buffer (generate-new-buffer " *Quiver spanning fixture*"))
         source target)
    (with-current-buffer buffer
      (setq-local mode-line-format nil cursor-type nil truncate-lines t
                  quiver-line-width 3.0 quiver-opacity .65)
      (dotimes (i 160)
        (pcase i
          (80 (insert "    ")
              (setq source (cons (point) (+ (point) 5)))
              (insert "alpha definition\n"))
          (84 (insert "               ")
              (setq target (cons (point) (+ (point) 5)))
              (insert "bravo reference\n"))
          (_ (insert (format "    Native glyphs %03d\n" i)))))
      (setq-local quiver-span-test-binding
                  (make-quiver-result :definition source :references (list target)))
      (set-buffer-modified-p nil))
    (set-window-buffer owner buffer)
    (set-window-buffer other buffer)
    (select-window owner)
    (redisplay t)
    (let* ((height (window-body-height owner))
           (fixture (make-quiver-span-fixture :owner owner :other other :buffer buffer
                                              :source source :target target)))
      (unless (>= height 8) (error "Fixture split too short: %s" height))
      (setf (quiver-span-fixture-expanded-start fixture)
            (quiver-span-test-line fixture (max 0 (- 83 height)))
            (quiver-span-fixture-local-start fixture) (quiver-span-test-line fixture 78)
            (quiver-span-fixture-remote-start fixture) (quiver-span-test-line fixture 82)
            (quiver-span-fixture-hidden-start fixture) (quiver-span-test-line fixture 110))
      (quiver-span-test-layout fixture 'expanded)
      fixture)))

(defun quiver-span-test-enable (fixture)
  "Activate the real public option; no direct native session attachment."
  (setq quiver-window-scope 'selected
        quiver-connection-scope 'frame)
  (with-current-buffer (quiver-span-fixture-buffer fixture)
    (setq-local quiver-provider-function #'quiver-span-test-provider
                quiver-provider-context-function nil
                quiver-backend 'auto quiver-activation 'point
                quiver-highlight-references nil quiver-idle-delay .05
                quiver-cache-size 32 quiver-cache-ttl 300 quiver--requests 0)
    (quiver-mode 1)))

(defun quiver-span-test-session (fixture)
  "Return the automatic session in the currently selected fixture split."
  (when (memq (selected-window)
              (list (quiver-span-fixture-owner fixture) (quiver-span-fixture-other fixture)))
    (let* ((controller (quiver--controller-for-window (selected-window)))
           (session (and controller (quiver--controller-renderer controller))))
      (and session (quiver--session-owned-p session)
           (quiver--session-automatic session)
           (quiver--session-spanning session) session))))

(defun quiver-span-test-ready (fixture kind)
  "Require acknowledged native geometry for KIND and the original query."
  (let* ((session (quiver-span-test-session fixture))
         (state (quiver--controller-for-window (selected-window)))
         (geometry (and session (quiver--session-last-geometry session)))
         (clip (quiver--edges-to-clip
                (if (eq kind 'expanded)
                    (quiver--bounding-edges
                     (mapcar #'window-inside-pixel-edges
                             (list (quiver-span-fixture-owner fixture)
                                   (quiver-span-fixture-other fixture))))
                  (window-inside-pixel-edges (quiver-span-fixture-owner fixture))))))
    (and session state (quiver--controller-native-ready state)
         (not (quiver--controller-render-error state))
         (not (quiver--controller-overlays state))
         (= 1 (with-current-buffer (quiver-span-fixture-buffer fixture) quiver--requests))
         (= 1 (length quiver--sessions))
         (equal clip (plist-get geometry :clip))
         (= 1 (length (plist-get geometry :curves)))
         session)))

(defun quiver-span-test-hidden-p (fixture)
  (let ((session (quiver-span-test-session fixture))
        (state (quiver--controller-for-window (selected-window))))
    (and session state (quiver--controller-result state)
         (not (quiver--controller-render-error state))
         (not (quiver--controller-native-ready state))
         (= 2 (length (quiver--controller-overlays state)))
         (null (plist-get (quiver--session-last-geometry session) :curves))
         (= 1 (with-current-buffer (quiver-span-fixture-buffer fixture) quiver--requests))
         session)))

(defun quiver-span-test-disable (fixture)
  (with-current-buffer (quiver-span-fixture-buffer fixture)
    (when quiver-mode (quiver-mode -1)))
  (setq quiver-connection-scope 'window)
  (unless (and (null quiver--sessions) (null quiver--controllers))
    (error "Spanning fixture leaked drawing or semantic owners")))

(defun quiver-span-test-geometry (fixture)
  "Compute baseline geometry without acquiring a surface or querying."
  (let* ((buffer (quiver-span-fixture-buffer fixture))
         (source (quiver--make-range (quiver-span-fixture-source fixture) buffer))
         (target (quiver--make-range (quiver-span-fixture-target fixture) buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (quiver--session-geometry
           (quiver--session-create :window (quiver-span-fixture-owner fixture)
                                   :buffer buffer :source source :targets (list target)
                                   :spanning t)))
      (quiver--free-range source)
      (quiver--free-range target))))

(provide 'quiver-spanning-fixture)
;;; quiver-spanning-fixture.el ends here
