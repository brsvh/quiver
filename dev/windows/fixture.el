;;; fixture.el --- Native Win32 GUI probe fixture -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'quiver)
(load (expand-file-name "tests/quiver-visible-fixture.el" quiver--directory) nil t)
(require 'json)
(load (expand-file-name "tests/quiver-spanning-fixture.el" quiver--directory) nil t)

(defvar quiver-win32-output (getenv "QUIVER_PROBE_OUTPUT"))
(defvar quiver-win32-buffer nil)
(defvar quiver-win32-point nil)
(defvar quiver-win32-frame nil)
(defvar quiver-win32-source nil)
(defvar quiver-win32-target nil)
(defvar quiver-win32-last-status nil)
(defvar quiver-win32-splits nil)
(defvar quiver-win32-split-status nil)
(defvar quiver-win32-span nil)
(defvar quiver-win32-span-status nil)

(defun quiver-win32-write (name content)
  "Write CONTENT atomically to NAME in the private test directory."
  (let* ((file (expand-file-name name quiver-win32-output))
         (temporary (concat file ".tmp"))
         (coding-system-for-write 'utf-8-unix))
    (with-temp-file temporary (insert content))
    (rename-file temporary file t)))

(defun quiver-win32-report-point ()
  "Report the actual editing point after a physical mouse click."
  (when (buffer-live-p quiver-win32-buffer)
    (let ((position (with-current-buffer quiver-win32-buffer (point))))
      (unless (equal position quiver-win32-point)
        ;; On Windows an open reader may temporarily prevent rename-file.
        ;; Retry on the next timer tick; acknowledge only a published value.
        (condition-case nil
            (progn
              (quiver-win32-write "point.txt" (number-to-string position))
              (setq quiver-win32-point position))
          (file-error nil))))))

(defun quiver-win32-click-coordinate (range window edges)
  (let ((rect (quiver--range-rect range window
                                  (- (nth 2 edges) (nth 0 edges))
                                  (- (nth 3 edges) (nth 1 edges)))))
    (unless rect (error "Endpoint is not visible"))
    (vector (+ (nth 0 edges) (floor (+ (car rect) 2)))
            (+ (nth 1 edges) (floor (/ (+ (nth 1 rect) (nth 3 rect)) 2))))))

(defun quiver-win32-geometry-for (window buffer source target)
  "Return the real shared routing geometry for WINDOW's BUFFER and endpoints."
  (with-current-buffer buffer
    (let* ((frame (window-frame window))
           (edges (window-inside-pixel-edges window))
           (width (- (nth 2 edges) (nth 0 edges)))
           (height (- (nth 3 edges) (nth 1 edges)))
           (source-range (quiver--make-range source buffer))
           (target-range (quiver--make-range target buffer)))
      (unwind-protect
          (let* ((rect (quiver--range-rect source-range window width height))
                 (curves (quiver--route-curves
                          rect (quiver--visible-target-rects
                                (list target-range) window width height)
                          width height 1)))
            (unless (= (length curves) 1) (error "Expected one visible arrow"))
            (list :hwnd (string-to-number (frame-parameter frame 'window-id))
                  :pid (emacs-pid) :version emacs-version
                  :clip (vector (nth 0 edges) (nth 1 edges) width height)
                  :curve (car curves) :style (quiver--style frame)
                  :source (vector (car source) (cdr source))
                  :target (vector (car target) (cdr target))
                  :source_click (quiver-win32-click-coordinate source-range window edges)
                  :target_click (quiver-win32-click-coordinate target-range window edges)))
        (quiver--free-range source-range)
        (quiver--free-range target-range)))))

(defun quiver-win32-emit-geometry ()
  "Write fresh shared geometry for the current probe frame."
  (with-selected-frame quiver-win32-frame
    (redisplay t)
    (quiver-win32-report-point)
    (quiver-win32-write
     "geometry.json"
     (json-serialize
      (quiver-win32-geometry-for
       (frame-selected-window quiver-win32-frame) quiver-win32-buffer
       quiver-win32-source quiver-win32-target)))))

(defun quiver-win32-replace-frame ()
  "Destroy the owning frame while leaving its Emacs process alive."
  (let* ((old quiver-win32-frame)
         (new (make-frame
               '((name . "Quiver Win32 replacement") (title . "Quiver Win32 replacement")
                 (left . 50) (top . 50) (width . 76) (height . 24)
                 (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
                 (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
                 (cursor-type . nil) (background-color . "#20242c")
                 (foreground-color . "#eeeeee")))))
    (setq quiver-win32-frame new)
    (set-window-buffer (frame-selected-window new) quiver-win32-buffer)
    (set-face-foreground 'quiver-stroke "#00ffff" new)
    (select-frame-set-input-focus new)
    (delete-frame old)
    (quiver-win32-emit-geometry)))

(defun quiver-win32-provider (_query deliver)
  "Deliver the fixture binding through the normal semantic controller."
  (funcall deliver
           (make-quiver-result :definition quiver-win32-source
                               :references (list quiver-win32-target)))
  nil)

(defun quiver-win32-native-enable ()
  "Enable the installed renderer through normal semantic activation."
  (require 'quiver-mode)
  (with-selected-frame quiver-win32-frame
    (with-current-buffer quiver-win32-buffer
      (setq-local quiver-provider-function #'quiver-win32-provider)
      (setq-local quiver-backend 'auto)
      (setq-local quiver-highlight-references nil)
      (setq-local quiver-idle-delay .05)
      (quiver-mode 1))))

(defun quiver-win32-native-disable ()
  "Dispose of the semantic controller and its renderer."
  (with-current-buffer quiver-win32-buffer
    (when (bound-and-true-p quiver-mode) (quiver-mode -1))))

(defun quiver-win32-report-native ()
  "Publish controller and actual worker state for the installed-path test."
  (when (and (featurep 'quiver-mode) (buffer-live-p quiver-win32-buffer))
    (with-current-buffer quiver-win32-buffer
      (let* ((state (quiver--controller-for-window))
             (session (quiver--session-for-window))
             (info (and session
                        (funcall (quiver--renderer-inspect
                                  (quiver--session-renderer session)))))
             (status
              (json-serialize
               (list :active (if state t :false)
                     :ready (if (and state (quiver--controller-native-ready state)) t :false)
                     :backend (if (and (quiver--current-session) (quiver--session-renderer (quiver--current-session)))
                                  (symbol-name (quiver--renderer-name (quiver--session-renderer (quiver--current-session))))
                                "")
                     :overlays (if state (length (quiver--controller-overlays state)) 0)
                     :requests quiver--requests
                     :error (if (and state (quiver--controller-render-error state))
                                (error-message-string (quiver--controller-render-error state)) "")
                     :worker (or (plist-get info :worker) 0)
                     :hwnd (or (plist-get info :window) 0)
                     :serial (or (plist-get info :serial) 0)
                     :status (format "%s" (plist-get info :status))))))
        (unless (equal status quiver-win32-last-status)
          (condition-case nil
              (progn
                (quiver-win32-write "native-status.json" status)
                (setq quiver-win32-last-status status))
            (file-error nil)))))))

(defun quiver-win32-split-buffer (name first second reverse)
  "Prepare compact text with distinct endpoints for NAME's test split."
  (let ((buffer (generate-new-buffer name))
        source target)
    (with-current-buffer buffer
      (setq-local mode-line-format nil)
      (setq-local cursor-type nil)
      (setq-local truncate-lines t)
      (setq-local quiver-line-width (if reverse 2.5 3.0))
      (insert "Native Windows split\n\n" (if reverse "                 " "    "))
      (setq source (cons (point) (+ (point) (length first))))
      (insert first "   definition\n"
              "      visible text beneath arrows\n"
              (if reverse "    " "                   "))
      (setq target (cons (point) (+ (point) (length second))))
      (insert second "   reference\n\n" "One independently clipped surface.")
      (goto-char (car source))
      (set-buffer-modified-p nil))
    (list buffer source target)))

(defun quiver-win32-multi-setup ()
  "Create two ordinary windows in the original real Emacs frame."
  (quiver-clear)
  (with-selected-frame quiver-win32-frame
    (delete-other-windows)
    (let* ((a (selected-window))
           (b (split-window-below))
           (left (quiver-win32-split-buffer " *Win32 split A*" "alpha" "beta" nil))
           (right (quiver-win32-split-buffer " *Win32 split B*" "gamma" "delta" t)))
      (setq quiver-win32-splits
            (list (cons a left) (cons b right))
            quiver-win32-split-status nil)
      (dolist (entry quiver-win32-splits)
        (set-window-buffer (car entry) (cadr entry))
        (set-window-start (car entry) 1)
        (set-window-point (car entry) (car (nth 2 entry))))
      (redisplay t)
      (quiver-win32-write
       "multi-geometry.json"
       (json-serialize
        (vconcat (mapcar (lambda (entry) (apply #'quiver-win32-geometry-for entry))
                         quiver-win32-splits)))))))

(defun quiver-win32-multi-draw ()
  "Activate both splits through the public visible semantic scope."
  (quiver-visible-test-enable
   (mapcar (lambda (entry) (list (car entry) (nth 2 entry) (nth 3 entry)))
           quiver-win32-splits)))

(defun quiver-win32-multi-clear-first ()
  "Disable semantic mode only in the first split's document."
  (quiver-visible-test-disable (cadar quiver-win32-splits)))

(defun quiver-win32-multi-narrow-first ()
  "Update one split's buffer-local stroke without changing its sibling."
  (let* ((entry (car quiver-win32-splits))
         (session (quiver--session-for-window (car entry))))
    (with-current-buffer (cadr entry)
      (setq-local quiver-line-width 1.5))
    (quiver--queue-session session)))

(defun quiver-win32-multi-restore-first ()
  "Restore the first split's original stroke."
  (let* ((entry (car quiver-win32-splits))
         (session (quiver--session-for-window (car entry))))
    (with-current-buffer (cadr entry)
      (setq-local quiver-line-width 3.0))
    (quiver--queue-session session)))

(defun quiver-win32-report-splits ()
  "Publish the independently acknowledged surfaces and window points."
  (when quiver-win32-splits
    (let ((status
           (json-serialize
            (vconcat
             (mapcar
              (lambda (entry)
                (let* ((window (car entry))
                       (state (quiver--controller-for-window window))
                       (session (quiver--session-for-window window))
                       (info (and session
                                  (funcall (quiver--renderer-inspect
                                            (quiver--session-renderer session))))))
                  (list :active (if session t :false)
                        :controller (if state t :false)
                        :ready (if (quiver-visible-test-ready window) t :false)
                        :requests (with-current-buffer (cadr entry) quiver--requests)
                        :overlays (if state (length (quiver--controller-overlays state)) 0)
                        :error (if (and state (quiver--controller-render-error state))
                                   (error-message-string (quiver--controller-render-error state)) "")
                        :selected (if (eq window (selected-window)) t :false)
                        :point (window-point window)
                        :worker (or (plist-get info :worker) 0)
                        :hwnd (or (plist-get info :window) 0)
                        :serial (or (plist-get info :serial) 0)
                        :status (format "%s" (plist-get info :status))
                        :failure (or (plist-get info :failure) ""))))
              quiver-win32-splits)))))
      (unless (equal status quiver-win32-split-status)
        (condition-case nil
            (progn
              (quiver-win32-write "multi-status.json" status)
              (setq quiver-win32-split-status status))
          (file-error nil))))))

(defun quiver-win32-multi-cleanup ()
  "Remove both test sessions and restore the original fixture."
  (let ((buffers (mapcar #'cadr quiver-win32-splits)))
    (mapc #'quiver-visible-test-disable buffers)
    (unless (and (null quiver--sessions) (null quiver--controllers))
      (error "Semantic split cleanup left live owners"))
    (setq quiver-window-scope 'selected)
    (setq quiver-win32-splits nil)
    (with-selected-frame quiver-win32-frame
      (select-window (frame-selected-window quiver-win32-frame))
      (delete-other-windows)
      (switch-to-buffer quiver-win32-buffer)
      (dolist (buffer buffers)
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (set-window-start (selected-window) 1)
      (goto-char (car quiver-win32-source))
      (quiver-win32-emit-geometry))))

(defun quiver-win32-span-emit (kind)
  "Record layout-matched real glyph geometry for the independent pixel probe."
  (quiver-span-test-assert-layout quiver-win32-span kind)
  (let* ((fixture quiver-win32-span)
         (geometry (quiver-span-test-geometry fixture))
         (owner (quiver-span-fixture-owner fixture))
         (other (quiver-span-fixture-other fixture))
         (buffer (quiver-span-fixture-buffer fixture))
         (source (quiver-span-fixture-source fixture))
         (target (quiver-span-fixture-target fixture))
         (source-range (quiver--make-range source buffer))
         (target-range (quiver--make-range target buffer)))
    (unwind-protect
        (let ((record
               (list :hwnd (string-to-number (frame-parameter quiver-win32-frame 'window-id))
                     :pid (emacs-pid) :clip (plist-get geometry :clip)
                     :curve (or (car (plist-get geometry :curves)) [])
                     :style (with-current-buffer buffer (quiver--style quiver-win32-frame))
                     :source (vector (car source) (cdr source))
                     :target (vector (car target) (cdr target))
                     :owner_clip (quiver--edges-to-clip (window-inside-pixel-edges owner))
                     :source_row
                     (let* ((edges (window-inside-pixel-edges owner))
                            (rect (quiver-span-test-rect fixture source owner)))
                       (quiver--float-vector
                        (car edges) (+ (cadr edges) (nth 1 rect))
                        (quiver--edge-width edges) (- (nth 3 rect) (nth 1 rect))))
                     :remote_clip (quiver--edges-to-clip (window-inside-pixel-edges other))
                     :source_click (quiver-win32-click-coordinate source-range owner
                                                                    (window-inside-pixel-edges owner))
                     :target_click (if (eq kind 'hidden) []
                                     (quiver-win32-click-coordinate target-range other
                                                                    (window-inside-pixel-edges other))))))
          (unless (eq (= 1 (length (plist-get geometry :curves))) (not (eq kind 'hidden)))
            (error "Unexpected spanning geometry: %S" geometry))
          (quiver-win32-write "span-geometry.json" (json-serialize record)))
      (quiver--free-range source-range)
      (quiver--free-range target-range))))

(defun quiver-win32-span-setup (side)
  (quiver-clear)
  (with-selected-frame quiver-win32-frame
    (setq quiver-win32-span (quiver-span-test-setup side)
          quiver-win32-span-status nil)
    (message nil)
    (redisplay t)
    (quiver-win32-span-emit 'expanded)))

(defun quiver-win32-span-layout (kind)
  (select-window (quiver-span-fixture-owner quiver-win32-span))
  (quiver-span-test-layout quiver-win32-span kind)
  (quiver-win32-span-emit kind))

(defun quiver-win32-report-span ()
  "Publish actual public controller, renderer and acknowledged worker state."
  (when quiver-win32-span
    (let* ((fixture quiver-win32-span)
           (window (selected-window))
           (state (quiver--controller-for-window window))
           (session (quiver-span-test-session fixture))
           (info (and session (funcall (quiver--renderer-inspect
                                       (quiver--session-renderer session)))))
           (geometry (and session (quiver--session-last-geometry session)))
           (status
            (json-serialize
             (list :owner (if (eq window (quiver-span-fixture-owner fixture)) t :false)
                   :point (window-point window)
                   :active (if session t :false)
                   :ready (if (and state (quiver--controller-native-ready state)) t :false)
                   :controllers (length quiver--controllers)
                   :sessions (length quiver--sessions)
                   :requests (with-current-buffer (quiver-span-fixture-buffer fixture)
                               quiver--requests)
                   :overlays (if state (length (quiver--controller-overlays state)) 0)
                   :error (if (and state (quiver--controller-render-error state))
                              (error-message-string (quiver--controller-render-error state)) "")
                   :clip (or (plist-get geometry :clip) [])
                   :curves (vconcat (plist-get geometry :curves))
                   :worker (or (plist-get info :worker) 0)
                   :hwnd (or (plist-get info :window) 0)
                   :serial (or (plist-get info :serial) 0)
                   :status (format "%s" (plist-get info :status))))))
      (unless (equal status quiver-win32-span-status)
        (condition-case nil
            (progn (quiver-win32-write "span-status.json" status)
                   (setq quiver-win32-span-status status))
          (file-error nil))))))

(defun quiver-win32-span-cleanup ()
  (let ((buffer (quiver-span-fixture-buffer quiver-win32-span)))
    (quiver-span-test-disable quiver-win32-span)
    (setq quiver-win32-span nil)
    (with-selected-frame quiver-win32-frame
      (delete-other-windows)
      (switch-to-buffer quiver-win32-buffer)
      (kill-buffer buffer)
      (set-window-start (selected-window) 1)
      (goto-char (car quiver-win32-source))
      (quiver-win32-emit-geometry))))

(defun quiver-win32-poll-command ()
  "Handle a fixed test command, never arbitrary Lisp from the harness."
  (let ((file (expand-file-name "command.txt" quiver-win32-output)))
    (when (file-exists-p file)
      (condition-case err
          (let ((command (with-temp-buffer
                           (insert-file-contents file)
                           (string-trim (buffer-string)))))
            (delete-file file)
            (pcase command
              ("geometry" (quiver-win32-emit-geometry))
              ("replace-frame" (quiver-win32-replace-frame))
              ("native-enable" (quiver-win32-native-enable))
              ("native-disable" (quiver-win32-native-disable))
              ("native-narrow" (setq quiver-line-width 2.0) (quiver--queue))
              ("native-restore" (setq quiver-line-width 3.0) (quiver--queue))
              ("multi-setup" (quiver-win32-multi-setup))
              ("multi-draw" (quiver-win32-multi-draw))
              ("multi-narrow-first" (quiver-win32-multi-narrow-first))
              ("multi-restore-first" (quiver-win32-multi-restore-first))
              ("multi-clear-first" (quiver-win32-multi-clear-first))
              ("multi-cleanup" (quiver-win32-multi-cleanup))
              ("span-right" (quiver-win32-span-setup 'right))
              ("span-below" (quiver-win32-span-setup 'below))
              ("span-expanded" (quiver-win32-span-layout 'expanded))
              ("span-local" (quiver-win32-span-layout 'local))
              ("span-hidden" (quiver-win32-span-layout 'hidden))
              ("span-enable" (quiver-span-test-enable quiver-win32-span))
              ("span-disable" (quiver-span-test-disable quiver-win32-span))
              ("span-cleanup" (quiver-win32-span-cleanup))
              (_ (error "Unknown fixture command: %s" command)))
            (quiver-win32-write "ack.txt" command))
        (error
         (quiver-win32-write "emacs-error.txt" (error-message-string err))
         (kill-emacs 1))))))

(defun quiver-win32-start ()
  "Prepare a real native Emacs buffer and record shared arrow geometry."
  (condition-case err
      (progn
        (unless (and (eq window-system 'w32) (display-graphic-p)
                     (equal emacs-version "30.2"))
          (error "Expected native Windows Emacs 30.2"))
        (modify-frame-parameters
         nil '((name . "Quiver Win32 fixture") (title . "Quiver Win32 fixture")
               (left . 50) (top . 50) (width . 76) (height . 24)
               (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
               (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
               (cursor-type . nil) (background-color . "#20242c")
               (foreground-color . "#eeeeee")))
        (when (> (string-to-number (or (getenv "QUIVER_PROBE_SCALE") "100")) 100)
          (set-frame-size nil 58 20))
        (set-face-foreground 'quiver-stroke "#00ffff")
        (setq quiver-win32-buffer (get-buffer-create "*Quiver Win32 fixture*")
              quiver-line-width 3.0 quiver-opacity 0.65)
        (switch-to-buffer quiver-win32-buffer)
        (delete-other-windows)
        (erase-buffer)
        (setq-local mode-line-format nil cursor-type nil)
        (insert "Native Win32: layered arrow probe\n\n    ")
        (let ((begin (point)))
          (insert "alpha")
          (setq quiver-win32-source (cons begin (point))))
        (insert "     [parent text remains visible]\n\n"
                "       text under the curve\n\n                   ")
        (let ((begin (point)))
          (insert "beta")
          (setq quiver-win32-target (cons begin (point))))
        (insert "     <-- physical click target\n\n"
                "This fixture uses Quiver's shared routing.")
        (goto-char (point-min))
        (set-buffer-modified-p nil)
        (setq quiver-win32-frame (selected-frame))
        (select-frame-set-input-focus quiver-win32-frame)
        (redisplay t)
        (quiver-win32-emit-geometry)
        (run-at-time .1 .1 #'quiver-win32-poll-command)
        (run-at-time .1 .1 #'quiver-win32-report-point)
        (run-at-time .05 .05 #'quiver-win32-report-native)
        (run-at-time .05 .05 #'quiver-win32-report-splits)
        (run-at-time .05 .05 #'quiver-win32-report-span))
    (error
     (quiver-win32-write "emacs-error.txt" (error-message-string err))
     (kill-emacs 1))))

(run-at-time 2 nil #'quiver-win32-start)
