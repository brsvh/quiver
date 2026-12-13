;;; quiver-frame-smoke.el --- Real independent graphical frames -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(require 'json)

(defvar quiver-frame-test-a nil)
(defvar quiver-frame-test-b nil)
(defvar quiver-frame-test-wa nil)
(defvar quiver-frame-test-wb nil)
(defvar quiver-frame-test-shared nil)
(defvar quiver-frame-test-other nil)
(defvar quiver-frame-test-sa nil)
(defvar quiver-frame-test-sb nil)
(defvar quiver-frame-test-ra nil)
(defvar quiver-frame-test-rb nil)
(defvar quiver-frame-test-focus-timer nil)
(defvar quiver-frame-test-scope-survivor nil)
(defvar quiver-frame-test-exposure-session nil)
(defvar quiver-frame-test-exposure-retired nil)
(defvar quiver-frame-test-exposure-cover nil)
(defvar quiver-frame-test-deadline nil)
(defvar quiver-frame-test-output (getenv "QUIVER_PROBE_OUTPUT"))
(defvar quiver-frame-test-client nil)

(defconst quiver-frame-test-parameters
  '((menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
    (cursor-type . nil) (vertical-scroll-bars . nil)
    (horizontal-scroll-bars . nil) (background-color . "#20242c")
    (foreground-color . "#eeeeee")))

(defun quiver-frame-test-log (format-string &rest args)
  (let ((line (concat (apply #'format format-string args) "\n")))
    (princ line #'external-debugging-output)
    (when quiver-frame-test-output
      (make-directory quiver-frame-test-output t)
      (write-region line nil
                    (expand-file-name "frame-smoke.log" quiver-frame-test-output)
                    'append 'silent))))

(defun quiver-frame-test-buffer (name)
  "Create a real displayed definition/reference fixture."
  (let ((buffer (generate-new-buffer name))
        source target)
    (with-current-buffer buffer
      (setq-local mode-line-format nil cursor-type nil truncate-lines t
                  quiver-line-width 3.0 quiver-opacity .65)
      (insert name "\n\n    ")
      (setq source (cons (point) (+ (point) 5)))
      (insert "alpha   definition\n\n      text under the route\n\n                 ")
      (setq target (cons (point) (+ (point) 5)))
      (insert "bravo   reference\n\n")
      (dotimes (i 80) (insert (format "Fixture line %02d\n" i)))
      (set-buffer-modified-p nil))
    (list buffer source target)))

(defun quiver-frame-test-view (window spec)
  (set-window-buffer window (car spec))
  (set-window-start window 1)
  (set-window-point window (car (nth 1 spec))))

(defun quiver-frame-test-info (session)
  (funcall (quiver--renderer-inspect (quiver--session-renderer session))))

(defun quiver-frame-test-ready (window &optional configured-only)
  "Return WINDOW's real acknowledged native drawing with its own clip.
CONFIGURED-ONLY permits a mapped PGTK drawing awaiting its first paint.
Use this only to check a kiosk-occluded frame before actually exposing it;
all final paint checks must use the ordinary, strict readiness predicate."
  (when-let* ((session (quiver-visible-test-ready window)))
    (let* ((info (quiver-frame-test-info session))
           (frame (window-frame window))
           (geometry (quiver--session-last-geometry session))
           (clip (plist-get geometry :clip)))
      (when (and (equal clip (quiver--edges-to-clip (window-inside-pixel-edges window)))
                 (pcase (window-system frame)
                   ('pgtk (and (plist-get info :bound) (plist-get info :active)
                               (plist-get info :mapped)
                               (or configured-only
                                   (> (plist-get info :paints) 0))))
                   ('ns (and (plist-get info :bound) (plist-get info :attached)
                             (= 1 (plist-get info :curves))
                             (= (aref clip 2) (plist-get info :clip-width))
                             (= (aref clip 3) (plist-get info :clip-height))))
                   ('x (and (plist-get info :mapped)
                            (> (or (plist-get info :window) 0) 0)
                            (= 0 (or (plist-get info :input-rectangles) -1))))
                   ('w32 (and (plist-get info :bound) (plist-get info :mapped)
                              (eq (plist-get info :status) 'drawn)
                              (> (or (plist-get info :window) 0) 0)))))
        session))))

(defun quiver-frame-test-pair (&optional configured-only)
  (let ((a (quiver-frame-test-ready quiver-frame-test-wa configured-only))
        (b (quiver-frame-test-ready quiver-frame-test-wb configured-only)))
    (when (and a b)
      (unless (and (= 2 (length quiver--sessions)) (= 2 (length quiver--controllers))
                   (not (eq (quiver--session-renderer a) (quiver--session-renderer b))))
        (error "Expected two independent native frame owners"))
      (when (memq window-system '(x w32))
        (when (equal (plist-get (quiver-frame-test-info a) :window)
                     (plist-get (quiver-frame-test-info b) :window))
          (error "Frames share a native surface")))
      (list a b))))

(defun quiver-frame-test-kiosk-p ()
  "Whether this lab uses Weston's explicitly fullscreen kiosk shell."
  (and (eq window-system 'pgtk)
       (equal (getenv "QUIVER_WAYLAND_COMPOSITOR") "weston")))

(defun quiver-frame-test-expose-kiosk-peer (pair)
  "Check PAIR's restored owner, then expose it by deleting its cover.
The Weston kiosk shell forces both top-level windows to fill the output.
The newly restored background layer can be configured and mapped without
receiving a GTK draw callback.  Verify that it owns the accepted binding
before deleting the covering frame, then require that exact same native
session to paint on exposure.  This is the final independent-frame
deletion test, not an exception to the paint requirement."
  (let* ((cover quiver-frame-test-scope-survivor)
         (peer (if (eq cover (car pair)) (cadr pair) (car pair)))
         (cover-window (quiver--session-window cover))
         (peer-window (quiver--session-window peer))
         (cover-frame (window-frame cover-window)))
    (quiver-frame-test-assert-owner cover-window cover)
    (quiver-frame-test-assert-owner peer-window peer)
    (unless (and (eq cover (quiver-frame-test-ready cover-window))
                 (eq peer (quiver-frame-test-ready peer-window t))
                 (= 0 (plist-get (quiver-frame-test-info peer) :paints))
                 (eq t (frame-focus-state cover-frame)))
      (error "Expected a painted kiosk cover and configured occluded peer: %S"
             (quiver-frame-test-state)))
    (quiver-frame-test-assert-requests)
    (setq quiver-frame-test-exposure-session peer
          quiver-frame-test-exposure-retired cover
          quiver-frame-test-exposure-cover cover-frame)
    (quiver-frame-test-log
     "Weston kiosk: restored peer configured behind its painted cover; exposing it for mandatory paint verification")
    (quiver-frame-test-shot "scope-restored-configured")
    (delete-frame cover-frame)
    (quiver-frame-test-next 'kiosk-exposed)))

(defun quiver-frame-test-requests (spec)
  (with-current-buffer (car spec) quiver--requests))

(defun quiver-frame-test-assert-requests ()
  (unless (and (= (quiver-frame-test-requests quiver-frame-test-shared) quiver-frame-test-ra)
               (= (quiver-frame-test-requests quiver-frame-test-other) quiver-frame-test-rb))
    (error "Frame geometry/focus change repeated a provider query")))

(defun quiver-frame-test-state ()
  "Describe the actual ownership, focus and native acknowledgement of each frame."
  (list :selection (selected-frame)
        :focus (mapcar (lambda (frame)
                         (when (and frame (frame-live-p frame))
                           (list frame (frame-focus-state frame) (frame-visible-p frame))))
                       (list quiver-frame-test-a quiver-frame-test-b))
        :raw-admission (quiver--compute-admitted-frames)
        :focus-admission quiver--frame-focus-admission
        :focus-watch quiver--focus-watch-state
        :owners
        (mapcar
         (lambda (window)
           (when (window-live-p window)
             (let* ((state (quiver--controller-for-window window))
                    (session (quiver--session-for-window window)))
               (list :window window :point (window-point window)
                     :query (and state (quiver--controller-query state))
                     :completed (and state (quiver--controller-completed state))
                     :native-ready (and state (quiver--controller-native-ready state))
                     :error (and state (quiver--controller-render-error state))
                     :original-a (and session (eq session quiver-frame-test-sa))
                     :original-b (and session (eq session quiver-frame-test-sb))
                     :geometry (and session (quiver--session-last-geometry session))
                     :native (and session (ignore-errors (quiver-frame-test-info session)))))))
         (list quiver-frame-test-wa quiver-frame-test-wb))))

(defun quiver-frame-test-assert-owner (window expected)
  "Require WINDOW to retain EXPECTED, independently of asynchronous paint."
  (let ((state (quiver--controller-for-window window)))
    (unless (and expected state
                 (eq expected (quiver--session-for-window window))
                 (eq expected (quiver--controller-renderer state)))
      (error "Frame owner was replaced or retired: %S" (quiver-frame-test-state)))))

(defun quiver-frame-test-assert-a ()
  ;; A focus event can queue a new acknowledgement without replacing a
  ;; native owner. Allow that acknowledgement to settle; never allow a
  ;; different session to satisfy this assertion.
  (let ((deadline (+ (float-time) 3)))
    (quiver-frame-test-assert-owner quiver-frame-test-wa quiver-frame-test-sa)
    (while (and (not (eq quiver-frame-test-sa
                         (quiver-frame-test-ready quiver-frame-test-wa)))
                (< (float-time) deadline))
      (accept-process-output nil .05)
      (redisplay t)
      (quiver-frame-test-assert-owner quiver-frame-test-wa quiver-frame-test-sa))
    (unless (eq quiver-frame-test-sa (quiver-frame-test-ready quiver-frame-test-wa))
      (error "Frame A's retained drawing did not acknowledge: %S"
             (quiver-frame-test-state)))))

(defun quiver-frame-test-trace-retirement (state)
  "Record why a live controller is being released, before native cleanup."
  (let ((query (quiver--controller-query state)))
    (quiver-frame-test-log
     "Retiring controller: window=%S query-point=%S state=%S"
     (quiver-query-window query) (quiver-query-position query)
     (quiver-frame-test-state))))

(defun quiver-frame-test-focus (frame)
  "Request actual graphical activation, without modifying either point."
  (select-frame-set-input-focus frame)
  (when (eq window-system 'x)
    (unless (= 0 (call-process "xdotool" nil nil nil "windowactivate" "--sync"
                               (format "%s" (frame-parameter frame 'outer-window-id))))
      (error "Could not activate X11 frame"))))

(defun quiver-frame-test-focus-p (frame)
  ;; Wayland compositors may decline client-requested activation of
  ;; an already mapped toplevel. Verify selected ownership and group
  ;; focus there; X11/NS/Win32 also require the requested frame active.
  (and (eq (selected-frame) frame)
       (if (eq window-system 'pgtk)
           (quiver--frame-group-active-p (quiver--frame-group))
         (quiver--frame-active-p frame))))

(defun quiver-frame-test-shot (name)
  "Capture real X11/Wayland presentation, retaining native state separately."
  (when (and quiver-frame-test-output (memq window-system '(x pgtk)))
    (let ((process-environment (copy-sequence process-environment)))
      (when (eq window-system 'pgtk)
        (setenv "DISPLAY" (getenv "QUIVER_CAPTURE_DISPLAY")))
      (unless (= 0 (call-process "scrot" nil nil nil "-o"
                                 (expand-file-name (concat name ".png")
                                                   quiver-frame-test-output)))
        (error "Could not capture graphical frame evidence")))))

(defun quiver-frame-test-next (stage)
  (setq quiver-frame-test-deadline (+ (float-time) 12))
  (redisplay t)
  (run-at-time .4 nil #'quiver-frame-test-step stage))

(defun quiver-frame-test-retry (stage)
  (if (< (float-time) quiver-frame-test-deadline)
      (run-at-time .15 nil #'quiver-frame-test-step stage)
    (error "Timed out at %S: %S" stage (quiver-frame-test-state))))

(defun quiver-frame-test-external-id ()
  (with-temp-buffer
    (when (= 0 (call-process "xdotool" nil t nil "search" "--name"
                             "^Quiver external frame focus$"))
      (car (split-string (buffer-string) "\n" t)))))

(defun quiver-frame-test-win32-evidence (pair)
  "Publish native identities so the Windows harness can inspect the live desktop."
  (unless quiver-frame-test-output (error "Missing Windows evidence directory"))
  (let ((records
         (mapcar
          (lambda (session)
            (let* ((window (quiver--session-window session))
                   (frame (window-frame window))
                   (owner (frame-parameter frame 'window-id))
                   (info (quiver-frame-test-info session)))
              (unless (and (plist-get info :application-focus)
                           (= (plist-get info :protocol) 2))
                (error "Expected application-focus capable worker: %S" info))
              (list :owner (if (integerp owner) owner (string-to-number owner))
                    :overlay (plist-get info :window)
                    :clip (plist-get (quiver--session-last-geometry session) :clip)
                    :pid (emacs-pid))))
          pair)))
    (let ((file (expand-file-name "frame-native-ready.json" quiver-frame-test-output)))
      (with-temp-file (concat file ".tmp")
        (insert (json-serialize (vconcat records))))
      (rename-file (concat file ".tmp") file t))))

(defun quiver-frame-test-cleanup ()
  (when (and quiver-frame-test-client
             (process-live-p quiver-frame-test-client))
    (delete-process quiver-frame-test-client))
  (dolist (spec (list quiver-frame-test-shared quiver-frame-test-other))
    (when spec (quiver-visible-test-disable (car spec))))
  ;; The kiosk exposure check may delete A instead of B.  Do not
  ;; attempt to delete the last live frame during fixture cleanup.
  (when (and quiver-frame-test-a (frame-live-p quiver-frame-test-a)
             quiver-frame-test-b (frame-live-p quiver-frame-test-b))
    (delete-frame quiver-frame-test-b))
  (advice-remove 'quiver--release-controller #'quiver-frame-test-trace-retirement)
  (setq quiver-frame-scope 'selected quiver-connection-scope 'window
        quiver-window-scope 'selected)
  (unless (and (null quiver--sessions) (null quiver--controllers))
    (error "Frame fixture retained native/semantic resources")))

(defun quiver-frame-test-finish ()
  (quiver-frame-test-cleanup)
  (quiver-frame-test-log "Independent native frames: same/different documents, frame handoff, recovery, visibility, scope and deletion passed")
  (when quiver-frame-test-output
    (with-temp-file (expand-file-name "frame-smoke-passed.txt" quiver-frame-test-output)
      (insert "passed\n")))
  (if (eq window-system 'ns)
      (message "Quiver native multi-frame smoke passed")
    (kill-emacs 0)))

(defun quiver-frame-test-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (memq window-system '(x pgtk w32 ns))
           (error "Expected a real native graphical Emacs"))
         (when quiver-frame-test-output (make-directory quiver-frame-test-output t))
         (setq quiver-frame-scope 'visible quiver-connection-scope 'frame
               quiver-window-scope 'selected quiver-activation 'point
               quiver-routing 'adaptive
               quiver-x11-rendering
               (if (equal (getenv "QUIVER_MULTI_RENDERER") "alpha") 'alpha 'binary)
               quiver-frame-test-a (selected-frame))
         (delete-other-windows)
         (advice-add 'quiver--release-controller :before
                     #'quiver-frame-test-trace-retirement)
         ;; Two fullscreen Wayland toplevels completely occlude each
         ;; other. Use ordinary windows, and paint A before mapping B,
         ;; so initial background readiness cannot depend on compositor
         ;; scheduling for an entirely covered surface.
         (modify-frame-parameters
          quiver-frame-test-a
          (append '((name . "Quiver frame A") (title . "Quiver frame A")
                    (fullscreen . nil))
                  quiver-frame-test-parameters))
         (set-frame-size quiver-frame-test-a 42 18)
         (unless (eq window-system 'pgtk)
           (set-frame-position quiver-frame-test-a 35 80))
         (setq quiver-frame-test-wa (frame-selected-window quiver-frame-test-a)
               quiver-frame-test-shared (quiver-frame-test-buffer "*Shared source*")
               quiver-frame-test-other (quiver-frame-test-buffer "*Other source*"))
         (quiver-frame-test-view quiver-frame-test-wa quiver-frame-test-shared)
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-frame-test-a)
         (quiver-frame-test-next 'first-mapped))
        ('first-mapped
         (if (not (eq (frame-visible-p quiver-frame-test-a) t))
             (quiver-frame-test-retry stage)
           (quiver-frame-test-focus quiver-frame-test-a)
           (quiver-visible-test-enable
            (list (cons quiver-frame-test-wa (cdr quiver-frame-test-shared))))
           (setq quiver-window-scope 'selected)
           (quiver-frame-test-next 'first-ready)))
        ('first-ready
         (if-let* ((session (quiver-frame-test-ready quiver-frame-test-wa)))
             (progn
               (setq quiver-frame-test-sa session
                     quiver-frame-test-focus-timer quiver--focus-watch-timer)
               (unless (timerp quiver-frame-test-focus-timer)
                 (error "Missing initial shared focus watcher"))
               (quiver-frame-test-log "First frame drawn: %S" (quiver-frame-test-state))
               (setq quiver-frame-test-b
                     (make-frame
                      (append '((name . "Quiver frame B") (title . "Quiver frame B")
                                (fullscreen . nil) (width . 42) (height . 18))
                              (unless (eq window-system 'pgtk)
                                '((left . 540) (top . 110)))
                              quiver-frame-test-parameters)))
               (setq quiver-frame-test-wb (frame-selected-window quiver-frame-test-b))
               (quiver-frame-test-view quiver-frame-test-wb quiver-frame-test-shared)
               (set-face-foreground 'quiver-stroke "#00ffff" quiver-frame-test-b)
               (quiver-frame-test-next 'mapped))
           (quiver-frame-test-retry stage)))
        ('mapped
         (quiver-frame-test-assert-owner quiver-frame-test-wa quiver-frame-test-sa)
         (if (not (and (eq (frame-visible-p quiver-frame-test-a) t)
                       (eq (frame-visible-p quiver-frame-test-b) t)))
             (quiver-frame-test-retry stage)
           (quiver-frame-test-focus quiver-frame-test-b)
           ;; A's buffer already has the public provider enabled. Mapping
           ;; the same document in B must not disable A's controller.
           (quiver-frame-test-next 'same)))
        ('same
         (quiver-frame-test-assert-owner quiver-frame-test-wa quiver-frame-test-sa)
         (let ((pair (quiver-frame-test-pair)))
           (if (not pair) (quiver-frame-test-retry stage)
             (setq quiver-frame-test-sb (cadr pair)
                   quiver-frame-test-ra (quiver-frame-test-requests quiver-frame-test-shared))
             (unless (and (= 1 quiver-frame-test-ra)
                          (eq quiver-frame-test-focus-timer quiver--focus-watch-timer))
               (error "Mapping the same document repeated a query or replaced the focus watcher"))
             (quiver-frame-test-log "Both frames draw the identical semantic binding independently")
             (quiver-frame-test-log "Before focus handoff: %S" (quiver-frame-test-state))
             (quiver-frame-test-shot "same-document")
             (quiver-frame-test-focus quiver-frame-test-a)
             (quiver-frame-test-next 'handoff))))
        ('handoff
         (quiver-frame-test-assert-owner quiver-frame-test-wa quiver-frame-test-sa)
         (quiver-frame-test-assert-owner quiver-frame-test-wb quiver-frame-test-sb)
         (if (not (and (quiver-frame-test-focus-p quiver-frame-test-a)
                       (quiver-frame-test-pair)))
             (quiver-frame-test-retry stage)
           (unless (and (= quiver-frame-test-ra
                           (quiver-frame-test-requests quiver-frame-test-shared))
                        (eq quiver-frame-test-focus-timer quiver--focus-watch-timer))
             (error "Frame focus handoff repeated semantic/focus work"))
           (quiver-frame-test-log "After focus handoff: %S" (quiver-frame-test-state))
           (quiver-frame-test-view quiver-frame-test-wb quiver-frame-test-other)
           (quiver-visible-test-enable
            (list (cons quiver-frame-test-wb (cdr quiver-frame-test-other))))
           (setq quiver-window-scope 'selected)
           (quiver-frame-test-next 'distinct)))
        ('distinct
         (let ((pair (quiver-frame-test-pair)))
           (if (not pair) (quiver-frame-test-retry stage)
             (quiver-frame-test-assert-a)
             (when (quiver--session-owned-p quiver-frame-test-sb)
               (error "Replaced document retained its old frame session"))
             (setq quiver-frame-test-sb (cadr pair)
                   quiver-frame-test-rb (quiver-frame-test-requests quiver-frame-test-other))
             (unless (= quiver-frame-test-rb 1) (error "Unexpected second-document queries"))
             (quiver-frame-test-assert-requests)
             (quiver-frame-test-shot "different-documents")
             ;; Wayland's compositor owns toplevel placement. Other
             ;; backends can exercise an actual background frame move/resize.
             (unless (eq window-system 'pgtk)
               (set-frame-position quiver-frame-test-b 490 135)
               (set-frame-size quiver-frame-test-b 45 20))
             (quiver-frame-test-next 'resized))))
        ('resized
         (let ((pair (quiver-frame-test-pair)))
           (if (not pair) (quiver-frame-test-retry stage)
             (quiver-frame-test-assert-a)
             (quiver-frame-test-assert-requests)
             (setq quiver-frame-test-sb (cadr pair))
             ;; Inject a renderer failure through the installed native
             ;; session. The real backend clear and retry must be isolated.
             (quiver--render-failed quiver-frame-test-sb '(error "Injected frame renderer loss"))
             (quiver-frame-test-assert-a)
             (let ((controller (quiver--controller-for-window quiver-frame-test-wb)))
               (unless (and controller (not (quiver--controller-native-ready controller))
                            (= 2 (length (quiver--controller-overlays controller))))
                 (error "Failed frame did not fall back to its own highlights")))
             (quiver-frame-test-next 'recovered))))
        ('recovered
         (let ((pair (quiver-frame-test-pair)))
           (if (not pair) (quiver-frame-test-retry stage)
             (quiver-frame-test-assert-a)
             (quiver-frame-test-assert-requests)
             (when (eq (cadr pair) quiver-frame-test-sb)
               (error "Native retry reused retired frame session"))
             (setq quiver-frame-test-sb (cadr pair))
             (quiver-frame-test-focus quiver-frame-test-a)
             (make-frame-invisible quiver-frame-test-b)
             (quiver-frame-test-next 'hidden))))
        ('hidden
         (if (or (frame-visible-p quiver-frame-test-b)
                 (quiver--controller-for-window quiver-frame-test-wb))
             (quiver-frame-test-retry stage)
           (quiver-frame-test-assert-a)
           (when (quiver--session-owned-p quiver-frame-test-sb)
             (error "Invisible frame retained its native drawing"))
           (make-frame-visible quiver-frame-test-b)
           (quiver-frame-test-focus quiver-frame-test-a)
           (quiver-frame-test-next 'restored)))
        ('restored
         (let ((pair (quiver-frame-test-pair)))
           (if (not pair) (quiver-frame-test-retry stage)
             (quiver-frame-test-assert-a)
             (quiver-frame-test-assert-requests)
             (setq quiver-frame-test-sb (cadr pair))
             (quiver-frame-test-focus quiver-frame-test-a)
             (quiver-frame-test-next 'scope-selected))))
        ('scope-selected
         ;; Wayland may leave focus on the newly mapped frame. Switch
         ;; policy in the frame actually admitted by the default policy,
         ;; rather than asserting that the compositor granted our request.
         (let ((focused (if (eq window-system 'pgtk)
                            (cl-find-if #'quiver--frame-active-p
                                        (list quiver-frame-test-a quiver-frame-test-b))
                          (and (quiver-frame-test-focus-p quiver-frame-test-a)
                               quiver-frame-test-a))))
           (if (not focused) (quiver-frame-test-retry stage)
             (select-frame focused)
             (setq quiver-frame-test-scope-survivor
                   (quiver-frame-test-ready (frame-selected-window focused)))
             (unless quiver-frame-test-scope-survivor
               (error "Focused frame had no acknowledged drawing"))
             (setq quiver-frame-scope 'selected)
             (quiver--observe)
             (quiver-frame-test-next 'scope-one))))
        ('scope-one
         (let ((window (quiver--session-window quiver-frame-test-scope-survivor)))
           (quiver-frame-test-assert-owner window quiver-frame-test-scope-survivor)
           (if (not (and (= 1 (length quiver--sessions))
                         (= 1 (length quiver--controllers))
                         (eq quiver-frame-test-scope-survivor
                             (quiver-frame-test-ready window))))
               (quiver-frame-test-retry stage)
             (setq quiver-frame-scope 'visible)
             (quiver--observe)
             (quiver-frame-test-next 'scope-both))))
        ('scope-both
         (let* ((painted (quiver-frame-test-pair))
                ;; Only the kiosk-shell lab needs deferred exposure.
                ;; Keep all ownership/geometry checks for the configured
                ;; pair; require its actual first paint before success.
                (configured (and (not painted)
                                 (quiver-frame-test-kiosk-p)
                                 (quiver-frame-test-pair t)))
                (pair (or painted configured)))
           (cond
            ((not pair) (quiver-frame-test-retry stage))
            ((not (memq quiver-frame-test-scope-survivor pair))
             (error "Restoring frame scope replaced the surviving owner"))
            ((and configured
                  (not (eq quiver-frame-test-scope-survivor
                           (quiver-frame-test-ready
                            (quiver--session-window quiver-frame-test-scope-survivor)))))
             (quiver-frame-test-retry stage))
            (t
             (quiver-frame-test-assert-requests)
             (setq quiver-frame-test-sa (car pair)
                   quiver-frame-test-sb (cadr pair))
             (if configured
                 (quiver-frame-test-expose-kiosk-peer pair)
               (pcase window-system
                 ('x
                  (setq quiver-frame-test-client
                        (make-process :name "quiver-frame-external" :buffer nil
                                      :command '("xmessage" "-title" "Quiver external frame focus"
                                                 "-geometry" "200x80+1100+30" "External focus")
                                      :noquery t))
                  (quiver-frame-test-next 'external))
                 ('w32
                  (quiver-frame-test-win32-evidence pair)
                  (quiver-frame-test-next 'win32-focus-lost))
                 (_ (quiver-frame-test-next 'delete))))))))
        ('kiosk-exposed
         (let* ((session quiver-frame-test-exposure-session)
                (window (quiver--session-window session)))
           (quiver-frame-test-assert-owner window session)
           (if (not (and (eq session (quiver-frame-test-ready window))
                         (eq t (frame-focus-state (window-frame window)))))
               (quiver-frame-test-retry stage)
             (quiver-frame-test-assert-requests)
             (unless (and (not (frame-live-p quiver-frame-test-exposure-cover))
                          (not (quiver--session-owned-p quiver-frame-test-exposure-retired))
                          (not (plist-get
                                (quiver-frame-test-info quiver-frame-test-exposure-retired)
                                :bound))
                          (= 1 (length quiver--sessions))
                          (= 1 (length quiver--controllers)))
               (error "Kiosk cover deletion retained stale native or semantic ownership"))
             (quiver-frame-test-shot "scope-restored-exposed")
             (quiver-frame-test-log
              "Weston kiosk: the exact restored native session painted after cover deletion (%d callbacks), with no new provider request"
              (plist-get (quiver-frame-test-info session) :paints))
             (quiver-frame-test-finish))))
        ('win32-focus-lost
         ;; The Python harness checks the real HWNDs, activates an
         ;; external process, and waits for this retirement marker before
         ;; restoring foreground focus. Never simulate a Lisp focus event.
         (if (or quiver--controllers quiver--sessions)
             (quiver-frame-test-retry stage)
           (unless (timerp quiver--focus-watch-timer)
             (error "Lost shared focus watcher while external client was active"))
           (with-temp-file (expand-file-name "frame-focus-lost.txt"
                                            quiver-frame-test-output)
             (insert "retired\n"))
           (quiver-frame-test-next 'focus-return)))
        ('external
         (if-let* ((id (quiver-frame-test-external-id)))
             (progn
               (unless (= 0 (call-process "xdotool" nil nil nil "windowactivate" "--sync" id))
                 (error "Could not focus external client"))
               (quiver-frame-test-next 'focus-lost))
           (quiver-frame-test-retry stage)))
        ('focus-lost
         (if (or quiver--controllers quiver--sessions)
             (quiver-frame-test-retry stage)
           (unless (timerp quiver--focus-watch-timer)
             (error "Lost shared focus watcher while external client was active"))
           (quiver-frame-test-focus quiver-frame-test-a)
           (delete-process quiver-frame-test-client)
           (setq quiver-frame-test-client nil)
           (quiver-frame-test-next 'focus-return)))
        ('focus-return
         (if-let* ((pair (quiver-frame-test-pair)))
             (progn
               (quiver-frame-test-assert-requests)
               (setq quiver-frame-test-sa (car pair) quiver-frame-test-sb (cadr pair))
               (quiver-frame-test-next 'delete))
           (quiver-frame-test-retry stage)))
        ('delete
         (quiver-frame-test-focus quiver-frame-test-a)
         (delete-frame quiver-frame-test-b)
         (quiver-frame-test-next 'deleted))
        ('deleted
         (quiver-frame-test-assert-a)
         (quiver-frame-test-assert-requests)
         (unless (and (not (frame-live-p quiver-frame-test-b))
                      (not (quiver--session-owned-p quiver-frame-test-sb))
                      (= 1 (length quiver--sessions)) (= 1 (length quiver--controllers)))
           (error "Frame deletion left stale ownership"))
         (quiver-frame-test-shot "surviving-frame")
         (quiver-frame-test-finish))
        (_ (error "Unknown frame test stage %S" stage)))
    (error
     (quiver-frame-test-log "Frame smoke failed at %S: %S" stage err)
     (ignore-errors (quiver-frame-test-log "Final state: %S" (quiver-frame-test-state)))
     (ignore-errors (quiver-frame-test-shot "failure"))
     (ignore-errors (quiver-frame-test-cleanup))
     (kill-emacs 1))))

(run-at-time .75 nil #'quiver-frame-test-step 'start)
;;; quiver-frame-smoke.el ends here
