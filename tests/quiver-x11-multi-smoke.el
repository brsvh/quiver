;;; quiver-x11-multi-smoke.el --- Real X11 split surface isolation -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(require 'json)
(require 'cl-lib)

(defvar quiver-multi-output (or (getenv "QUIVER_PROBE_OUTPUT")
                                (make-temp-file "quiver-x11-multi-" t)))
(defvar quiver-multi-expected
  (if (equal (getenv "QUIVER_PROBE_EXPECT") "alpha") 'alpha 'binary))
(defvar quiver-multi-frame nil)
(defvar quiver-multi-entries nil)
(defvar quiver-multi-deadline nil)
(defvar quiver-multi-document-specs nil)
(defvar quiver-multi-document-sessions nil)
(defvar quiver-multi-document-left-id nil)
(defvar quiver-multi-focus-client nil)
(defvar quiver-multi-focus-window nil)
(defvar quiver-multi-pre-focus-ids nil)

(cl-defstruct quiver-multi-entry
  window buffer source target session original)

(defun quiver-multi-run (program &rest args)
  (with-temp-buffer
    (unless (eq 0 (apply #'call-process program nil t nil args))
      (error "%s failed: %s" program (buffer-string)))
    (string-trim (buffer-string))))

(defun quiver-multi-log (format-string &rest args)
  (princ (concat (apply #'format format-string args) "\n")
         #'external-debugging-output))

(defun quiver-multi-shot (name)
  (quiver-multi-run "scrot" "-o"
                    (expand-file-name (concat name ".png") quiver-multi-output)))

(defun quiver-multi-await (predicate description)
  (let ((deadline (+ (float-time) 8)) value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil .05)
      (redisplay t))
    (or value (error "Timed out: %s" description))))

(defun quiver-multi-native (entry)
  (funcall (quiver--renderer-inspect
            (quiver--session-renderer (quiver-multi-entry-session entry)))))

(defun quiver-multi-drawn (entry mode)
  (let ((info (quiver-multi-native entry)))
    (when (and (plist-get info :mapped)
               (eq (plist-get info :opacity-mode) mode)
               (eq (plist-get info :placement)
                   (if (equal (getenv "QUIVER_COMPOSITOR") "1")
                       'sibling 'child))
               (= 0 (or (plist-get info :input-rectangles) -1))
               (> (or (plist-get info :window) 0) 0))
      info)))

(defun quiver-multi-same-owner (entry)
  (let ((original (quiver-multi-entry-original entry))
        (now (quiver-multi-drawn entry quiver-multi-expected)))
    (unless (and now
                 (equal (plist-get original :window) (plist-get now :window))
                 (equal (plist-get original :worker) (plist-get now :worker))
                 (equal (plist-get original :serial) (plist-get now :serial)))
      (error "Sibling surface changed: %S -> %S" original now))
    (quiver-visible-test-assert (quiver-multi-entry-session entry) 1)
    now))

(defun quiver-multi-window-exists-p (id)
  (eq 0 (call-process "xwininfo" nil nil nil "-id" (number-to-string id))))

(defun quiver-multi-prepare-buffer (window index)
  (let ((buffer (get-buffer-create (format "*Quiver X11 split %d*" index)))
        source target)
    (with-current-buffer buffer
      (erase-buffer)
      (setq-local mode-line-format nil)
      (setq-local cursor-type nil)
      (setq-local truncate-lines t)
      (setq-local quiver-line-width (if (= index 0) 3.0 2.5))
      (setq-local quiver-opacity (if (eq quiver-x11-rendering 'alpha) .65 1.0))
      (insert (format "Independent X11 surface %d\n\n" index)
              (if (= index 0) "    " "                   "))
      (setq source (cons (point) (+ (point) 5)))
      (insert (if (= index 0) "alpha" "gamma")
              "     definition\n       visible text underneath\n"
              (if (= index 0) "                   " "    "))
      (setq target (cons (point) (+ (point) 5)))
      (insert (if (= index 0) "bravo" "delta")
              "     reference\n\nEach split has its own native lifetime.\n")
      (goto-char (car source))
      (set-buffer-modified-p nil))
    (set-window-buffer window buffer)
    (set-window-start window 1)
    (set-window-point window (car source))
    (make-quiver-multi-entry :window window :buffer buffer
                             :source source :target target)))

(defun quiver-multi-state-summary ()
  "Record actual input and semantic state without modifying it."
  (list :focus (frame-focus-state quiver-multi-frame)
        :wm-active (quiver--x11-active-client-p quiver-multi-frame)
        :selected-frame (eq (selected-frame) quiver-multi-frame)
        :minibuffer (and (active-minibuffer-window) t)
        :scope quiver-window-scope
        :current-buffer (buffer-name)
        :command this-command
        :tracking track-mouse
        :generation quiver--workspace-generation
        :controller-count (length quiver--controllers)
        :session-count (length quiver--sessions)
        :focus-watch quiver--focus-watch-state
        :focus-watch-timer (timerp quiver--focus-watch-timer)
        :windows
        (mapcar
         (lambda (entry)
           (let* ((window (quiver-multi-entry-window entry))
                  (state (quiver--controller-for-window window))
                  (query (and state (quiver--controller-query state))))
             (list :window window
                   :point (and (window-live-p window) (window-point window))
                   :query-position (and query (quiver-query-position query))
                   :definition (and state (quiver--controller-result state)
                                    (quiver-result-definition
                                     (quiver--controller-result state)))
                   :target (quiver-multi-entry-target entry)
                   :controller (and state t)
                   :old-session-owned (quiver--session-owned-p
                                       (quiver-multi-entry-session entry)))))
         quiver-multi-entries)))

(defun quiver-multi-trace-match (function state query)
  "Log a failed reconciliation, preserving the original predicate."
  (let ((matched (funcall function state query)))
    (unless matched
      (let ((old (quiver--controller-query state)))
        (quiver-multi-log "Semantic retirement: old position=%S tick=%S generation=%S; new position=%S tick=%S generation=%S; %S"
                          (quiver-query-position old) (quiver-query-tick old)
                          (quiver-query-generation old)
                          (and query (quiver-query-position query))
                          (and query (quiver-query-tick query))
                          (and query (quiver-query-generation query))
                          (quiver-multi-state-summary))))
    matched))

(defun quiver-multi-click (entry next-stage)
  (let* ((window (quiver-multi-entry-window entry))
         (buffer (quiver-multi-entry-buffer entry))
         (edges (window-inside-pixel-edges window))
         (range (quiver--make-range (quiver-multi-entry-target entry) buffer)))
    (unwind-protect
        (let ((rect (quiver--range-rect range window
                                        (- (nth 2 edges) (nth 0 edges))
                                        (- (nth 3 edges) (nth 1 edges)))))
          (unless rect (error "Target glyph not visible"))
          (quiver-multi-run
           "xdotool" "mousemove" "--window"
           (format "%s" (frame-parameter quiver-multi-frame 'window-id))
           (number-to-string (+ (car edges) (floor (+ (car rect) 2))))
           (number-to-string (+ (cadr edges) (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))))
      (quiver--free-range range))
    ;; Allow the window manager and Emacs to process motion before press,
    ;; as in the nested Wayland physical input fixture.
    (run-at-time .2 nil #'quiver-multi-step (list 'pointer-down next-stage))))

(defun quiver-multi-check-click (entry)
  (let ((window (quiver-multi-entry-window entry))
        (target (quiver-multi-entry-target entry)))
    (unless (and (eq window (selected-window))
                 (<= (car target) (window-point window))
                 (< (window-point window) (cdr target)))
      (error "Physical click did not reach split %S: selected=%S point=%S target=%S"
             window (selected-window) (window-point window) target))))

(defun quiver-multi-record (entry)
  (let* ((session (quiver-multi-entry-session entry))
         (geometry (quiver--session-last-geometry session))
         (info (quiver-multi-entry-original entry))
         (curves (plist-get geometry :curves)))
    (unless (= (length curves) 1)
      (error "Expected one real cubic: %S" geometry))
    (list :window (plist-get info :window)
          :parent (string-to-number (frame-parameter quiver-multi-frame 'window-id))
          :root_x (plist-get info :root-x)
          :root_y (plist-get info :root-y)
          :clip (plist-get geometry :clip)
          :curve (car curves)
          :style (with-current-buffer (quiver-multi-entry-buffer entry)
                   (quiver--style quiver-multi-frame))
          :mode (symbol-name quiver-multi-expected)
          :placement (symbol-name (plist-get info :placement)))))

(defun quiver-multi-prepare-same-document ()
  "Show separate bindings in two views of one actual document."
  (let* ((a (car quiver-multi-entries))
         (b (cadr quiver-multi-entries))
         (left (quiver-multi-entry-window a))
         (right (quiver-multi-entry-window b))
         (buffer (quiver-multi-entry-buffer a))
         (text (with-current-buffer (quiver-multi-entry-buffer b)
                 (buffer-substring-no-properties (point-min) (point-max))))
         offset)
    (with-current-buffer buffer
      (save-excursion
        (goto-char (point-max))
        (insert "\n\n")
        (setq offset (1- (point)))
        (insert text))
      (set-buffer-modified-p nil))
    (cl-labels ((shift (range)
                  (cons (+ offset (car range)) (+ offset (cdr range)))))
      (setq quiver-multi-document-specs
            (list (list left (quiver-multi-entry-source a)
                        (quiver-multi-entry-target a))
                  (list right (shift (quiver-multi-entry-source b))
                        (shift (quiver-multi-entry-target b))))))
    (set-window-buffer right buffer)
    (set-window-point right (car (nth 1 (cadr quiver-multi-document-specs))))
    (set-window-start right (1+ offset))
    (set-window-point left (car (quiver-multi-entry-source a)))
    (set-window-start left 1)
    (select-window right)
    (redisplay t)
    (quiver-visible-test-enable quiver-multi-document-specs)
    (setq quiver-multi-deadline (+ (float-time) 10))
    (run-at-time .25 nil #'quiver-multi-step 'same-document)))

(defun quiver-multi-document-ready ()
  (mapcar (lambda (spec) (quiver-visible-test-ready (car spec)))
          quiver-multi-document-specs))

(defun quiver-multi-document-assert (sessions)
  "Check both accepted identities and the shared document request count."
  (unless (and (cl-every #'identity sessions)
               (= 2 (length quiver--sessions))
               (= 2 (length quiver--controllers))
               (not (eq (car sessions) (cadr sessions))))
    (error "Same-document split ownership is not independent"))
  (cl-mapc
   (lambda (session spec)
     (quiver-visible-test-assert session 2)
     (let* ((state (quiver--controller-for-window (car spec)))
            (result (quiver--controller-result state))
            (info (funcall (quiver--renderer-inspect
                            (quiver--session-renderer session)))))
       (unless (and (equal (quiver-result-definition result) (nth 1 spec))
                    (equal (quiver-result-references result) (list (nth 2 spec)))
                    (plist-get info :mapped)
                    (> (or (plist-get info :window) 0) 0))
         (error "Wrong same-document binding or surface: %S %S" result info))))
   sessions quiver-multi-document-specs)
  (unless (eq (selected-window) (car (cadr quiver-multi-document-specs)))
    (error "Acquiring another drawing selected its window")))

(defun quiver-multi-native-id (session)
  "Return SESSION's actual X window identity."
  (plist-get (funcall (quiver--renderer-inspect
                        (quiver--session-renderer session))) :window))

(defun quiver-multi-stop-focus-client ()
  "Clean up only the external client started by this test."
  (when (and quiver-multi-focus-client
             (process-live-p quiver-multi-focus-client))
    (delete-process quiver-multi-focus-client))
  (setq quiver-multi-focus-client nil))

(defun quiver-multi-step (stage)
  (condition-case err
      (pcase stage
        ('start
         (unless (and (display-graphic-p) (eq window-system 'x))
           (error "Expected native X11 Emacs"))
         (make-directory quiver-multi-output t)
         (setq quiver-x11-rendering
               (if (equal (getenv "QUIVER_MULTI_RENDERER") "alpha") 'alpha 'binary)
               quiver-multi-frame (selected-frame))
         (modify-frame-parameters
          quiver-multi-frame
          '((name . "Quiver independent X11 splits")
            (menu-bar-lines . 0) (tool-bar-lines . 0)
            (tab-bar-lines . 0) (cursor-type . nil)
            (background-color . "#20242c") (foreground-color . "#eeeeee")))
         (set-face-foreground 'quiver-stroke "#00ffff" quiver-multi-frame)
         (delete-other-windows)
         (set-frame-size quiver-multi-frame 90 32)
         (set-frame-position quiver-multi-frame 100 100)
         (run-at-time .5 nil #'quiver-multi-step 'setup))
        ('setup
         (let* ((a (selected-window)) (b (split-window-below)))
           (setq quiver-multi-entries
                 (list (quiver-multi-prepare-buffer a 0)
                       (quiver-multi-prepare-buffer b 1))))
         (redisplay t)
         (run-at-time .5 nil #'quiver-multi-step 'draw))
        ('draw
         ;; Automatic rendering is focus-sensitive. Activate the actual
         ;; WM client before taking the baseline and enabling the mode.
         (quiver-multi-run "xdotool" "windowactivate" "--sync"
                           (format "%s" (frame-parameter quiver-multi-frame 'outer-window-id)))
         (quiver-multi-run "xdotool" "mousemove" "10" "10")
         (advice-add 'quiver--controller-matches-query-p :around #'quiver-multi-trace-match)
         (quiver-multi-shot "before")
         (quiver-visible-test-enable
          (mapcar (lambda (entry)
                    (list (quiver-multi-entry-window entry)
                          (quiver-multi-entry-source entry)
                          (quiver-multi-entry-target entry)))
                  quiver-multi-entries))
         (setq quiver-multi-deadline (+ (float-time) 10))
         (run-at-time .2 nil #'quiver-multi-step 'await-semantic))
        ('await-semantic
         (let ((sessions (mapcar (lambda (entry)
                                  (quiver-visible-test-ready
                                   (quiver-multi-entry-window entry)))
                                quiver-multi-entries)))
           (cond
            ((cl-every #'identity sessions)
             (cl-mapc (lambda (entry session)
                        (setf (quiver-multi-entry-session entry) session)
                        (quiver-visible-test-assert session 1))
                      quiver-multi-entries sessions)
             (quiver-multi-log "Public visible scope acquired two semantic X11 drawings")
             (run-at-time .5 nil #'quiver-multi-step 'both))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'await-semantic))
            (t (error "Public semantic activation timed out: %S" quiver--controllers)))))
        ('both
         (dolist (entry quiver-multi-entries)
           (setf (quiver-multi-entry-original entry)
                 (quiver-multi-await
                  (lambda () (quiver-multi-drawn entry quiver-multi-expected))
                  "two independent mapped surfaces")))
         (let ((ids (mapcar (lambda (entry)
                              (plist-get (quiver-multi-entry-original entry) :window))
                            quiver-multi-entries)))
           (unless (= 2 (length (delete-dups ids)))
             (error "Both sessions used the same X11 surface")))
         (with-temp-file (expand-file-name "multi-geometry.json" quiver-multi-output)
           (insert (json-serialize (vconcat (mapcar #'quiver-multi-record
                                                    quiver-multi-entries)))))
         (quiver-multi-log "%s" (quiver-multi-run "python3"
                                                 "tests/quiver-x11-multi-pixels.py"
                                                 quiver-multi-output "--stack"))
         (quiver-multi-shot "overlay")
         (quiver-multi-click (car quiver-multi-entries) 'clicked-a))
        (`(pointer-down ,next-stage)
         (quiver-multi-log "Before physical press: %S" (quiver-multi-state-summary))
         (quiver-multi-run "xdotool" "mousedown" "1")
         (run-at-time .12 nil #'quiver-multi-step (list 'pointer-up next-stage)))
        (`(pointer-up ,next-stage)
         (quiver-multi-run "xdotool" "mouseup" "1")
         (run-at-time .5 nil #'quiver-multi-step next-stage))
        ('clicked-a
         (quiver-multi-check-click (car quiver-multi-entries))
         (quiver-multi-log "After first click: %S" (quiver-multi-state-summary))
         (mapc #'quiver-multi-same-owner quiver-multi-entries)
         (quiver-multi-click (cadr quiver-multi-entries) 'clicked-b))
        ('clicked-b
         (quiver-multi-check-click (cadr quiver-multi-entries))
         (quiver-multi-log "After second click: %S" (quiver-multi-state-summary))
         (mapc #'quiver-multi-same-owner quiver-multi-entries)
         (quiver-multi-log "X11 simultaneous physical clicks passed")
         (quiver-multi-run "xdotool" "mousemove" "10" "10")
         (quiver-multi-shot "before-change")
         (let ((a (car quiver-multi-entries)))
           (with-current-buffer (quiver-multi-entry-buffer a)
             (setq-local quiver-line-width 1.5))
           (quiver--refresh (quiver-multi-entry-session a)))
         (run-at-time .5 nil #'quiver-multi-step 'narrowed))
        ('narrowed
         (let ((a (car quiver-multi-entries))
               (b (cadr quiver-multi-entries)))
           (quiver-multi-await (lambda () (quiver-multi-drawn a quiver-multi-expected))
                               "first split style update")
           (quiver-multi-same-owner b)
           (quiver-multi-shot "narrow")
           (with-current-buffer (quiver-multi-entry-buffer a)
             (setq-local quiver-line-width 3.0))
           (quiver--refresh (quiver-multi-entry-session a)))
         (run-at-time .5 nil #'quiver-multi-step 'restored))
        ('restored
         (let* ((a (car quiver-multi-entries))
                (b (cadr quiver-multi-entries))
                (now (quiver-multi-await
                      (lambda () (quiver-multi-drawn a quiver-multi-expected))
                      "restored stroke")))
           (quiver-multi-same-owner b)
           (quiver-multi-shot "restored")
           (if (eq quiver-multi-expected 'alpha)
               (let ((pid (plist-get now :worker))
                     (other (plist-get (quiver-multi-native b) :worker)))
                 (unless (and (integerp pid) (> pid 0) (not (= pid (emacs-pid)))
                              (integerp other) (/= pid other))
                   (error "Expected distinct owned alpha worker processes"))
                 (signal-process pid 'SIGTERM)
                 (run-at-time .5 nil #'quiver-multi-step 'fallback))
             (run-at-time .1 nil #'quiver-multi-step 'clear-first))))
        ('fallback
         (quiver-multi-await
          (lambda () (quiver-multi-drawn (car quiver-multi-entries) 'binary))
          "one terminated alpha worker falls back to a binary sibling")
         (quiver-multi-same-owner (cadr quiver-multi-entries))
         (let* ((a (car quiver-multi-entries))
                (info (quiver-multi-native a))
                (original (quiver-multi-entry-original a)))
           (unless (and (integerp (plist-get info :worker))
                        (> (plist-get info :worker) 0)
                        (not (equal (plist-get info :worker)
                                    (plist-get original :worker))))
             (error "Binary fallback did not own a new compositor worker: %S" info)))
         (quiver-visible-test-assert
          (quiver-multi-entry-session (car quiver-multi-entries)) 1)
         (quiver-multi-shot "fallback")
         (quiver-multi-log "X11 alpha worker loss isolated to first split without a semantic requery")
         (run-at-time .1 nil #'quiver-multi-step 'clear-first))
        ('clear-first
         (let* ((a (car quiver-multi-entries))
                (id (plist-get (quiver-multi-native a) :window)))
           (quiver-visible-test-disable (quiver-multi-entry-buffer a))
           (when (quiver--controller-for-window (quiver-multi-entry-window a))
             (error "Disabling first split retained its semantic controller"))
           (quiver-multi-await (lambda () (not (quiver-multi-window-exists-p id)))
                               "first native surface destruction")
           (quiver-multi-same-owner (cadr quiver-multi-entries)))
         (run-at-time .5 nil #'quiver-multi-step 'clear-second))
        ('clear-second
         (quiver-multi-shot "after-first")
         (let ((id (plist-get (quiver-multi-same-owner
                               (cadr quiver-multi-entries)) :window)))
           (quiver-visible-test-disable
            (quiver-multi-entry-buffer (cadr quiver-multi-entries)))
           (quiver-multi-await (lambda () (not (quiver-multi-window-exists-p id)))
                               "last native surface destruction"))
         (unless (and (null quiver--sessions) (null quiver--controllers))
           (error "Native or semantic drawing registry not empty"))
         (run-at-time .5 nil #'quiver-multi-step 'finish))
        ('finish
         (quiver-multi-shot "after")
         (quiver-multi-log "%s" (quiver-multi-run "python3"
                                                 "tests/quiver-x11-multi-pixels.py"
                                                 quiver-multi-output))
         (quiver-multi-log "X11 simultaneous %s split semantic activation and isolation passed"
                           quiver-multi-expected)
         (quiver-multi-prepare-same-document))
        ('same-document
         (let ((sessions (quiver-multi-document-ready)))
           (cond
            ((cl-every #'identity sessions)
             (quiver-multi-document-assert sessions)
             (setq quiver-multi-document-sessions sessions)
             (quiver-multi-shot "same-document")
             ;; Explicit configuration changes are observed on the next
             ;; normal reconciliation; no provider request is needed.
             (setq quiver-window-scope 'selected)
             (quiver--schedule-observe)
             (run-at-time .75 nil #'quiver-multi-step 'same-selected))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'same-document))
            (t (error "Same-document semantic activation timed out")))))
        ('same-selected
         (let* ((a (car quiver-multi-document-sessions))
                (b (cadr quiver-multi-document-sessions))
                (left (quiver--session-window a)))
           (unless (and (not (quiver--controller-for-window left))
                        (not (quiver--session-owned-p a))
                        (= 1 (length quiver--sessions)))
             (error "Selected scope retained the background binding"))
           (quiver-visible-test-assert b 2)
           (setq quiver-window-scope 'visible
                 quiver-multi-deadline (+ (float-time) 10))
           (quiver--schedule-observe)
           (run-at-time .25 nil #'quiver-multi-step 'same-visible)))
        ('same-visible
         (let ((sessions (quiver-multi-document-ready)))
           (cond
            ((cl-every #'identity sessions)
             (quiver-multi-document-assert sessions)
             (unless (and (not (eq (car sessions) (car quiver-multi-document-sessions)))
                          (eq (cadr sessions) (cadr quiver-multi-document-sessions)))
               (error "Scope transition replaced the selected session"))
             (setq quiver-multi-document-sessions sessions
                   quiver-multi-pre-focus-ids (mapcar #'quiver-multi-native-id sessions)
                   quiver-multi-focus-client
                   (make-process :name "quiver-focus-client" :buffer nil
                                 :command '("xmessage" "-title" "Quiver focus probe"
                                            "-geometry" "200x80+1100+30"
                                            "External focus target")
                                 :noquery t)
                   quiver-multi-deadline (+ (float-time) 10))
             (run-at-time .2 nil #'quiver-multi-step 'focus-away))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'same-visible))
            (t (error "Visible scope did not restore a cached binding")))))
        ('focus-away
         (let ((id (ignore-errors
                     (quiver-multi-run "xdotool" "search" "--name"
                                       "^Quiver focus probe$"))))
           (cond
            ((and id (not (string-empty-p id)))
             (setq quiver-multi-focus-window (car (split-string id "\n" t)))
             (quiver-multi-run "xdotool" "windowactivate" "--sync"
                               quiver-multi-focus-window)
             (run-at-time .25 nil #'quiver-multi-step 'focus-cleared))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'focus-away))
            (t (error "External focus client did not map")))))
        ('focus-cleared
         ;; An actual switch to another X client must still retire every
         ;; automatic surface, not merely hide it. The focus watch must
         ;; remain live to detect a missed return notification.
         (cond
          ((and (not (frame-focus-state quiver-multi-frame))
                (not (quiver--x11-active-client-p quiver-multi-frame))
                (null quiver--controllers)
                (null quiver--sessions)
                (timerp quiver--focus-watch-timer)
                (equal quiver--focus-watch-state (cons quiver-multi-frame nil))
                (cl-every (lambda (id) (not (quiver-multi-window-exists-p id)))
                          quiver-multi-pre-focus-ids))
           (quiver-multi-log "Genuine X11 application focus loss retired both semantic drawings")
           (quiver-multi-run "xdotool" "windowactivate" "--sync"
                             (format "%s" (frame-parameter quiver-multi-frame 'outer-window-id)))
           (quiver-multi-stop-focus-client)
           (setq quiver-multi-deadline (+ (float-time) 10))
           (run-at-time .25 nil #'quiver-multi-step 'focus-restored))
          ((< (float-time) quiver-multi-deadline)
           (run-at-time .1 nil #'quiver-multi-step 'focus-cleared))
          (t (error "Real focus loss did not retire both drawings: %S"
                    (quiver-multi-state-summary)))))
        ('focus-restored
         (let ((sessions (quiver-multi-document-ready)))
           (cond
            ((cl-every #'identity sessions)
             (quiver-multi-document-assert sessions)
             (when (cl-some #'quiver--session-owned-p quiver-multi-document-sessions)
               (error "Retired drawing regained ownership on focus return"))
             (quiver-multi-log "X11 focus return restored both cached bindings without new queries")
             (setq quiver-multi-document-sessions sessions
                   quiver-multi-document-left-id
                   (quiver-multi-native-id (car sessions)))
             (delete-window (quiver--session-window (car sessions)))
             (redisplay t)
             (setq quiver-multi-deadline (+ (float-time) 10))
             (run-at-time .5 nil #'quiver-multi-step 'same-deleted))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'focus-restored))
            (t (error "Focus return did not restore cached drawings")))))
        ('same-deleted
         (let ((a (car quiver-multi-document-sessions))
               (b (cadr quiver-multi-document-sessions)))
           (cond
            ((and (not (quiver--session-owned-p a))
                  (not (quiver-multi-window-exists-p quiver-multi-document-left-id))
                  (= 1 (length quiver--controllers))
                  (eq b (quiver-visible-test-ready (quiver--session-window b))))
             (quiver-visible-test-assert b 2)
             (quiver-multi-shot "same-document-survivor")
             (quiver-visible-test-disable (quiver--session-buffer b))
             (unless (and (null quiver--sessions) (null quiver--controllers))
               (error "Same-document cleanup retained owners"))
             (quiver-multi-log "X11 same-document distinct bindings, scope/cache transitions and split deletion passed")
             (kill-emacs 0))
            ((< (float-time) quiver-multi-deadline)
             (run-at-time .1 nil #'quiver-multi-step 'same-deleted))
            (t (error "Deleting one split did not preserve its sibling")))))
        (_ (error "Unknown test stage %S" stage)))
    (error
     (quiver-multi-log "X11 multi-window failure at %S: %S" stage err)
     (quiver-multi-log "Semantic input diagnostics: %S"
                       (ignore-errors (quiver-multi-state-summary)))
     (dolist (entry quiver-multi-entries)
       (when (quiver-multi-entry-session entry)
         (quiver-multi-log "Native diagnostics: %S"
                           (ignore-errors (quiver-multi-native entry)))))
     (ignore-errors (quiver-multi-stop-focus-client))
     (ignore-errors (quiver-clear))
     (kill-emacs 1))))

(run-at-time .5 nil #'quiver-multi-step 'start)
