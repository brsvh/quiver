;;; quiver-ns-ci.el --- Unattended real NS visual lab -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver-mode)
(require 'json)
(require 'cl-lib)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(load (expand-file-name "tests/quiver-spanning-fixture.el" quiver--directory) nil t)

(defvar quiver-ns-ci-output (getenv "QUIVER_PROBE_OUTPUT"))
(defvar quiver-ns-ci-python (getenv "QUIVER_NS_PYTHON"))
(defvar quiver-ns-ci-window-list (getenv "QUIVER_NS_WINDOW_LIST"))
(defvar quiver-ns-ci-deadline nil)
(defvar quiver-ns-ci-windows nil)
(defvar quiver-ns-ci-specs nil)
(defvar quiver-ns-ci-sessions nil)
(defvar quiver-ns-ci-span nil)
(defvar quiver-ns-ci-sides '(right below))
(defvar quiver-ns-ci-side nil)
(defvar quiver-ns-ci-original nil)

(defun quiver-ns-ci-log (format-string &rest args)
  (princ (concat (apply #'format format-string args) "\n") #'external-debugging-output))

(defun quiver-ns-ci-state (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-ns-ci-drawing (session)
  (let* ((info (quiver-ns-ci-state session))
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
      (error "Unexpected native clip/state: %S / %S" info geometry))
    (list :clip clip :curves (vconcat (plist-get geometry :curves))
          :scale (plist-get info :scale))))

(defun quiver-ns-ci-shot (label frame sessions)
  "Capture real NS window pixels with independently computed expected routes."
  (let ((record (list :pid (emacs-pid) :title (frame-parameter frame 'title)
                      :outer (vconcat (frame-edges frame 'outer-edges))
                      :native (vconcat (frame-edges frame 'native-edges))
                      :drawings (vconcat (mapcar #'quiver-ns-ci-drawing sessions)))))
    (with-temp-buffer
      (let ((status (call-process quiver-ns-ci-python nil t nil
                                  (expand-file-name "dev/macos/pixels.py" quiver--directory)
                                  quiver-ns-ci-output quiver-ns-ci-window-list
                                  label (json-serialize record))))
        (quiver-ns-ci-log "%s" (buffer-string))
        (unless (eql status 0) (error "NS screenshot %s failed: %S" label status))))))

(defun quiver-ns-ci-next (stage)
  ;; Return to the AppKit event loop before taking evidence; redisplay
  ;; and native attachment alone do not establish actual presentation.
  (setq quiver-ns-ci-deadline (+ (float-time) 15))
  (redisplay t)
  (run-at-time .6 nil #'quiver-ns-ci-step stage))

(defun quiver-ns-ci-retry (stage)
  (if (< (float-time) quiver-ns-ci-deadline)
      (run-at-time .2 nil #'quiver-ns-ci-step stage)
    (error "Timed out at %S: %S" stage quiver--controllers)))

(defun quiver-ns-ci-span-shot (stage &optional session)
  (quiver-ns-ci-shot (format "span-%s-%s" quiver-ns-ci-side stage)
                     (selected-frame) (and session (list session))))

(defun quiver-ns-ci-frame-shot (name)
  "Add pixel evidence to the common real-frame test, without changing its assertions."
  (unless (equal name "failure")
    (dolist (entry (list (list "a" quiver-frame-test-a quiver-frame-test-wa)
                         (list "b" quiver-frame-test-b quiver-frame-test-wb)))
      (pcase-let ((`(,suffix ,frame ,window) entry))
        (when (and (frame-live-p frame) (eq (frame-visible-p frame) t))
          (let ((session (quiver-frame-test-ready window)))
            (unless session (error "Frame %s has no native drawing" suffix))
            (quiver-ns-ci-shot (concat name "-" suffix) frame (list session))))))))

(defun quiver-ns-ci-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (display-graphic-p) (eq window-system 'ns)
                      quiver-ns-ci-output quiver-ns-ci-python quiver-ns-ci-window-list)
           (error "Expected real NS graphical Emacs and probe environment"))
         (setq quiver-frame-scope 'selected quiver-connection-scope 'window
               quiver-routing 'adaptive)
         (modify-frame-parameters
          (selected-frame)
          '((title . "Quiver NS visual lab") (name . "Quiver NS visual lab")
            (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
            (cursor-type . nil) (vertical-scroll-bars . nil)
            (horizontal-scroll-bars . nil) (background-color . "#20242c")
            (foreground-color . "#eeeeee") (fullscreen . nil)))
         ;; Reserve cyan exclusively for the arrows. In particular, the
         ;; startup echo-area message contains colored help-key-binding
         ;; glyphs even in -Q (observed in the hosted baseline screenshot).
         ;; Keep the entire native view in the pixel oracle, rather than
         ;; masking out the minibuffer or raising its stray-pixel tolerance.
         (set-face-foreground 'quiver-stroke "#00ffff")
         (dolist (face '(quiver-definition quiver-reference help-key-binding
                         minibuffer-prompt link link-visited))
           (when (facep face)
             (set-face-attribute face nil :inherit nil :foreground "#eeeeee"
                                 :background "#444444")))
         (message nil)
         (set-frame-size (selected-frame) 80 28)
         (set-frame-position (selected-frame) 40 65)
         (select-frame-set-input-focus (selected-frame))
         (delete-other-windows)
         (setq quiver-ns-ci-windows (list (selected-window) (split-window-right)))
         (setq quiver-ns-ci-specs
               (cl-loop for window in quiver-ns-ci-windows for index from 0
                        collect
                        (let ((buffer (generate-new-buffer (format " *NS split %s*" index)))
                              source target)
                          (with-current-buffer buffer
                            (setq-local mode-line-format nil cursor-type nil truncate-lines t
                                        quiver-line-width 3.0 quiver-opacity .8)
                            (insert "Independent split\n\n    ")
                            (setq source (cons (point) (+ (point) 5)))
                            (insert "alpha definition\n\n      text\n\n               ")
                            (setq target (cons (point) (+ (point) 5)))
                            (insert "bravo reference\n")
                            (set-buffer-modified-p nil))
                          (set-window-buffer window buffer)
                          (set-window-start window 1)
                          (set-window-point window (car source))
                          (list window source target))))
         (message nil)
         (quiver-ns-ci-next 'split-before))
        ('split-before
         (quiver-ns-ci-shot "split-before" (selected-frame) nil)
         (quiver-visible-test-enable quiver-ns-ci-specs)
         (quiver-ns-ci-next 'split-both))
        ('split-both
         (let ((sessions (mapcar #'quiver-visible-test-ready quiver-ns-ci-windows)))
           (if (not (cl-every #'identity sessions))
               (quiver-ns-ci-retry stage)
             (setq quiver-ns-ci-sessions sessions)
             (mapc (lambda (s) (quiver-visible-test-assert s 1)) sessions)
             (quiver-ns-ci-shot "split-both" (selected-frame) sessions)
             (quiver-visible-test-disable (quiver--session-buffer (car sessions)))
             (quiver-ns-ci-next 'split-left-cleared))))
        ('split-left-cleared
         (let ((left (car quiver-ns-ci-sessions)) (right (cadr quiver-ns-ci-sessions)))
           (quiver-visible-test-assert right 1)
           (when (plist-get (quiver-ns-ci-state left) :bound)
             (error "Cleared left split retained native binding"))
           (quiver-ns-ci-shot "split-left-cleared" (selected-frame) (list right))
           (quiver-visible-test-disable (quiver--session-buffer right))
           (quiver-ns-ci-next 'split-cleared)))
        ('split-cleared
         (unless (and (null quiver--controllers) (null quiver--sessions))
           (error "Split teardown leaked owners"))
         (quiver-ns-ci-shot "split-cleared" (selected-frame) nil)
         (quiver-ns-ci-next 'span-start))
        ('span-start
         (if (null quiver-ns-ci-sides)
             (progn
               (with-temp-file (expand-file-name "ns-pixels-passed.txt" quiver-ns-ci-output)
                 (insert "passed\n"))
               (load (expand-file-name "tests/quiver-frame-smoke.el" quiver--directory) nil t)
               (advice-add 'quiver-frame-test-shot :after #'quiver-ns-ci-frame-shot)
               (advice-add 'quiver-frame-test-finish :after (lambda () (kill-emacs 0))))
           (let ((previous quiver-ns-ci-span))
             (setq quiver-ns-ci-side (pop quiver-ns-ci-sides)
                   quiver-ns-ci-span (quiver-span-test-setup quiver-ns-ci-side))
             (when previous (kill-buffer (quiver-span-fixture-buffer previous))))
           (quiver-span-test-assert-layout quiver-ns-ci-span 'expanded)
           (quiver-ns-ci-next 'span-before)))
        ('span-before
         (quiver-ns-ci-span-shot "before")
         (quiver-span-test-enable quiver-ns-ci-span)
         (quiver-ns-ci-next 'span-expanded))
        ((or 'span-expanded 'span-local 'span-restored)
         (let* ((kind (if (eq stage 'span-local) 'local 'expanded))
                (session (quiver-span-test-ready quiver-ns-ci-span kind)))
           (if (not session) (quiver-ns-ci-retry stage)
             (quiver-ns-ci-span-shot (substring (symbol-name stage) 5) session)
             (pcase stage
               ('span-expanded
                (setq quiver-ns-ci-original (quiver--session-last-geometry session))
                (quiver-span-test-layout quiver-ns-ci-span 'local)
                (quiver-span-test-assert-layout quiver-ns-ci-span 'local)
                (quiver-ns-ci-next 'span-local))
               ('span-local
                (quiver-span-test-layout quiver-ns-ci-span 'hidden)
                (quiver-span-test-assert-layout quiver-ns-ci-span 'hidden)
                (quiver-ns-ci-next 'span-hidden))
               ('span-restored
                (unless (equal quiver-ns-ci-original (quiver--session-last-geometry session))
                  (error "Restored span geometry changed"))
                (quiver-span-test-disable quiver-ns-ci-span)
                (quiver-ns-ci-next 'span-cleared))))))
        ('span-hidden
         (if-let* ((session (quiver-span-test-hidden-p quiver-ns-ci-span)))
             (progn
               (when (plist-get (quiver-ns-ci-state session) :attached)
                 (error "Hidden span still attached"))
               (quiver-ns-ci-span-shot "hidden")
               (quiver-span-test-layout quiver-ns-ci-span 'expanded)
               (quiver-span-test-assert-layout quiver-ns-ci-span 'expanded)
               (quiver-ns-ci-next 'span-restored))
           (quiver-ns-ci-retry stage)))
        ('span-cleared
         (quiver-ns-ci-span-shot "cleared")
         (quiver-ns-ci-next 'span-start))
        (_ (error "Unexpected NS stage %S" stage)))
    (error
     (quiver-ns-ci-log "NS lab failed at %S: %S" stage err)
     (kill-emacs 1))))

(run-at-time 1 nil #'quiver-ns-ci-step 'start)
;;; quiver-ns-ci.el ends here
