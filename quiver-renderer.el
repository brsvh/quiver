;;; quiver-renderer.el --- Platform renderer interface -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is part of Quiver.
;;
;; Quiver is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; Quiver is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
;; or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public
;; License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with Quiver.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Private renderer contract.  The controller owns all text geometry and
;; session lifetimes; a renderer owns only its graphical resources.
;;; Code:

(require 'cl-lib)

(defvar quiver-x11-rendering)
(declare-function quiver--x11-alpha-backend "quiver-x11-alpha" (mode))

(declare-function quiver-native-create "quiver-native" ())
(declare-function quiver-native-bind "quiver-native" (handle title))
(declare-function quiver-native-update "quiver-native" (handle clip curves style flip-y))
(declare-function quiver-native-hide "quiver-native" (handle))
(declare-function quiver-native-clear "quiver-native" (handle))
(declare-function quiver-native-inspect "quiver-native" (handle))
(declare-function quiver-native-state "quiver-native" (handle))

(declare-function quiver-x11-create "quiver-x11-native" ())
(declare-function quiver-x11-bind "quiver-x11-native" (handle display id))
(declare-function quiver-x11-update "quiver-x11-native" (handle clip curves style flip-y))
(declare-function quiver-x11-hide "quiver-x11-native" (handle))
(declare-function quiver-x11-clear "quiver-x11-native" (handle))
(declare-function quiver-x11-inspect "quiver-x11-native" (handle))

(declare-function quiver-pgtk-create "quiver-pgtk-native" ())
(declare-function quiver-pgtk-bind "quiver-pgtk-native" (handle title))
(declare-function quiver-pgtk-update "quiver-pgtk-native" (handle clip curves style flip-y))
(declare-function quiver-pgtk-hide "quiver-pgtk-native" (handle))
(declare-function quiver-pgtk-clear "quiver-pgtk-native" (handle))
(declare-function quiver-pgtk-inspect "quiver-pgtk-native" (handle))

(cl-defstruct (quiver--renderer (:constructor quiver--renderer-create))
  "Platform drawing operations, called on the Emacs main thread.
LOAD (FRAME DIRECTORY) prepares a backend without replacing a session.
BIND (FRAME) attaches one surface to the given frame.  It may signal an
error; CLEAR must release even a partially attached surface.
UPDATE (CLIP CURVES STYLE FLIP-Y) receives a four-element vector of
frame-relative clip bounds (X Y WIDTH HEIGHT), a vector of eight-element
cubic Bezier vectors in clip-local, top-left coordinates, and RGBA plus
stroke width.  All coordinates and widths are Emacs logical pixels.
Return :unchanged for a skipped update, :pending for an asynchronous
submission awaiting acknowledgement, or non-nil for a changed surface.
HIDE () makes the surface invisible without releasing its binding; it
may also return :pending.  A changed GEOMETRY-KEY queues a new refresh
when an asynchronous acknowledgement arrives.
CLEAR () releases all resources, including after a failed BIND.
INSPECT () returns backend diagnostic information.
Optional GEOMETRY-KEY () returns a comparable snapshot of native geometry
and invalidation state.  A changed key requests a new Lisp geometry pass,
even when the editor does not report a window resize.
Optional FOCUS-POLICY (APPLICATION-FOCUS) selects whether an automatic
drawing may remain visible when a different frame of the same editor
process has focus.  Return non-nil only on a policy change; the next
UPDATE must apply the policy even when geometry is unchanged.
Optional INSTANTIATE (FRAME) returns a fresh operation set whose callbacks
share only that instance's resources.  It must not bind or allocate resources
requiring cleanup.  Descriptors without INSTANTIATE use singleton resources.
No operation may select a window, modify the buffer or intercept input."
  name load bind update hide clear inspect geometry-key instantiate focus-policy)

(defun quiver--ns-load (frame directory)
  "Load the macOS module from DIRECTORY for FRAME, or signal an error."
  (unless (and (eq system-type 'darwin) (eq (window-system frame) 'ns))
    (user-error "This renderer currently requires graphical macOS NS Emacs"))
  (unless (featurep 'quiver-native)
    (unless (and (fboundp 'module-load) module-file-suffix)
      (user-error "This Emacs lacks dynamic module support"))
    (let ((file (expand-file-name (concat "quiver-native" module-file-suffix)
                                  directory)))
      (unless (file-exists-p file)
        (user-error "Native module not built: run M-x quiver-build-native (in %s)" directory))
      (module-load file)))
  (unless (cl-every #'fboundp '(quiver-native-create quiver-native-bind
                              quiver-native-update quiver-native-hide
                              quiver-native-clear quiver-native-inspect
                              quiver-native-state))
    (user-error "Old native module loaded: rebuild and restart Emacs")))

(defun quiver--ns-bind (handle frame)
  "Bind HANDLE to FRAME without guessing its Cocoa identity.
Use a unique temporary title for the initial synchronous lookup, then restore
its original title.  The module keeps only a weak reference to the native view."
  (let ((old-title (frame-parameter frame 'title))
        (token (format "quiver-%d-%d-%d" (emacs-pid)
                       (random 1000000000) (random 1000000000))))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title token)
          (quiver-native-bind handle token))
      (when (frame-live-p frame)
        (set-frame-parameter frame 'title old-title)))))

(defun quiver--ns-geometry-key (handle)
  "Read HANDLE's native geometry and detect loss of its weak view."
  (let ((state (quiver-native-state handle)))
    (unless (plist-get state :bound)
      (error "Quiver NS: lost native view"))
    (mapcar (lambda (key) (plist-get state key))
            '(:width :height :origin-x :origin-y :flipped :scale
              :attached :layer-scale))))

(defun quiver--ns-instantiate (_frame)
  "Return a private operation set with one native CoreAnimation handle."
  (let (handle)
    (quiver--renderer-create
     :name 'ns
     :bind (lambda (frame)
             (unless handle (setq handle (quiver-native-create)))
             (quiver--ns-bind handle frame))
     :update (lambda (&rest args) (apply #'quiver-native-update handle args))
     :hide (lambda () (when handle (quiver-native-hide handle)))
     :clear (lambda ()
              (when handle
                (unwind-protect (quiver-native-clear handle)
                  (setq handle nil))))
     :inspect (lambda ()
                (if handle (quiver-native-state handle)
                  '(:bound nil :attached nil)))
     :geometry-key (lambda ()
                     (unless handle (error "Quiver NS: lost native handle"))
                     (quiver--ns-geometry-key handle)))))

(defconst quiver--ns-renderer
  (quiver--renderer-create
   :name 'ns :load #'quiver--ns-load :instantiate #'quiver--ns-instantiate)
  "Factory for independent CoreAnimation layer trees.")

(defun quiver--x11-load (frame directory)
  "Load the Linux X11 renderer from DIRECTORY for FRAME."
  (unless (and (eq system-type 'gnu/linux) (eq (window-system frame) 'x))
    (user-error "Quiver X11 arrows require an X11 build of Linux Emacs"))
  (unless (featurep 'quiver-x11-native)
    (unless (and (fboundp 'module-load) module-file-suffix)
      (user-error "This Emacs lacks dynamic module support"))
    (let ((file (expand-file-name (concat "quiver-x11" module-file-suffix)
                                  directory)))
      (unless (file-exists-p file)
        (user-error "X11 module not built: run M-x quiver-build-native"))
      (module-load file)))
  (unless (cl-every #'fboundp '(quiver-x11-create quiver-x11-bind quiver-x11-update
                              quiver-x11-hide quiver-x11-clear quiver-x11-inspect))
    (user-error "Old X11 module loaded: rebuild and restart Emacs")))

(defun quiver--x11-bind (handle frame)
  "Attach HANDLE to FRAME's actual inner X window on its display."
  (let* ((value (frame-parameter frame 'window-id))
         (id (cond ((integerp value) value)
                   ((and (stringp value) (string-match-p "\\`[0-9]+\\'" value))
                    (string-to-number value))))
         (display (or (frame-parameter frame 'display) (terminal-name frame))))
    (unless (and id (> id 0) (stringp display))
      (user-error "Quiver X11: missing frame window identity"))
    (quiver-x11-bind handle display id)))

(defun quiver--x11-instantiate (_frame)
  "Return a private operation set; allocate its native handle at bind time."
  (let (handle)
    (quiver--renderer-create
     :name 'x11
     :bind (lambda (frame)
             (unless handle (setq handle (quiver-x11-create)))
             (quiver--x11-bind handle frame))
     :update (lambda (&rest args) (apply #'quiver-x11-update handle args))
     :hide (lambda () (when handle (quiver-x11-hide handle)))
     :clear (lambda ()
              (when handle
                (unwind-protect (quiver-x11-clear handle)
                  (setq handle nil))))
     :inspect (lambda ()
                (if handle (quiver-x11-inspect handle)
                  '(:window 0 :mapped nil :opacity-mode binary :placement child))))))

(defconst quiver--x11-renderer
  (quiver--renderer-create
   :name 'x11 :load #'quiver--x11-load :instantiate #'quiver--x11-instantiate)
  "Factory for independent Linux X11 shaped Cairo surfaces.")

(defun quiver--pgtk-load (frame directory)
  "Load the native Wayland module from DIRECTORY for graphical PGTK FRAME."
  (unless (and (eq system-type 'gnu/linux)
               (eq (window-system frame) 'pgtk)
               (display-graphic-p frame)
               (not (frame-parent frame)))
    (user-error "Quiver PGTK requires an ordinary graphical Linux PGTK frame"))
  (unless (featurep 'quiver-pgtk-native)
    (unless (and (fboundp 'module-load) module-file-suffix)
      (user-error "This Emacs lacks dynamic module support"))
    (let ((file (expand-file-name (concat "quiver-pgtk" module-file-suffix)
                                  directory)))
      (unless (file-exists-p file)
        (user-error "PGTK module not built: run M-x quiver-build-native"))
      (module-load file)))
  (unless (cl-every #'fboundp '(quiver-pgtk-create quiver-pgtk-bind quiver-pgtk-update
                              quiver-pgtk-hide quiver-pgtk-clear quiver-pgtk-inspect))
    (user-error "Old PGTK module loaded: rebuild and restart Emacs")))

(defun quiver--pgtk-bind (handle frame)
  "Attach HANDLE to FRAME's uniquely identified GTK widget.
The native module verifies the actual GDK Wayland display.  Restore the
title even if the widget is missing, ambiguous or not on Wayland."
  (when (frame-parent frame)
    (user-error "Quiver PGTK does not support child frames"))
  (let ((old-title (frame-parameter frame 'title))
        (token (format "quiver-pgtk-%d-%d-%d" (emacs-pid)
                       (random 1000000000) (random 1000000000))))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title token)
          (quiver-pgtk-bind handle token))
      (when (frame-live-p frame)
        (set-frame-parameter frame 'title old-title)))))

(defun quiver--pgtk-geometry-key (handle)
  "Return HANDLE's GTK state that can change independently of window hooks."
  (let ((info (quiver-pgtk-inspect handle)))
    (unless (plist-get info :bound)
      (error "Quiver PGTK: lost native widget"))
    (mapcar (lambda (key) (plist-get info key))
            '(:bound :mapped :width :height :scale :geometry-generation))))

(defun quiver--pgtk-instantiate (_frame)
  "Return a private operation set with its own GTK signal bindings."
  (let (handle)
    (quiver--renderer-create
     :name 'pgtk
     :bind (lambda (frame)
             (unless handle (setq handle (quiver-pgtk-create)))
             (quiver--pgtk-bind handle frame))
     :update (lambda (&rest args) (apply #'quiver-pgtk-update handle args))
     :hide (lambda () (when handle (quiver-pgtk-hide handle)))
     :clear (lambda ()
              (when handle
                (unwind-protect (quiver-pgtk-clear handle)
                  (setq handle nil))))
     :inspect (lambda ()
                (if handle (quiver-pgtk-inspect handle)
                  '(:bound nil :active nil :mapped nil)))
     :geometry-key (lambda ()
                     (unless handle (error "Quiver PGTK: lost native handle"))
                     (quiver--pgtk-geometry-key handle)))))

(defconst quiver--pgtk-renderer
  (quiver--renderer-create
   :name 'pgtk :load #'quiver--pgtk-load :instantiate #'quiver--pgtk-instantiate)
  "Factory for independent GTK draw-after surfaces on Wayland.")

(declare-function quiver-win32--load "quiver-win32" (frame directory))
(declare-function quiver-win32--instantiate "quiver-win32" (frame))

(defconst quiver--w32-renderer
  (quiver--renderer-create
   :name 'w32
   :load (lambda (frame directory)
           (require 'quiver-win32)
           (quiver-win32--load frame directory))
   :instantiate (lambda (frame) (quiver-win32--instantiate frame)))
  "Factory for independently pumped Win32 layered surfaces.")

(defvar quiver--renderers (list (cons 'ns quiver--ns-renderer)
                              (cons 'x quiver--x11-renderer)
                              (cons 'pgtk quiver--pgtk-renderer)
                              (cons 'w32 quiver--w32-renderer))
  "Private mapping from window-system symbols to graphical renderers.
Backends validate their platform and optional module when loaded.")

(defun quiver--renderer-for-system (system)
  "Return the renderer registered for window SYSTEM, or nil."
  (cdr (assq system quiver--renderers)))

(defun quiver--prepare-renderer (frame directory)
  "Load and return the registered renderer for FRAME from DIRECTORY.
Do not touch the currently attached surface."
  (let ((renderer (quiver--renderer-for-system (window-system frame))))
    (unless renderer
      (user-error "Quiver has no graphical renderer for %s"
                  (or (window-system frame) "terminal frames")))
    ;; Real X11 sessions choose the compositor-aware transport for both
    ;; stroke modes. A substituted test descriptor remains unchanged.
    ;; The instance binds the child first and starts a sibling only when
    ;; the actual screen has a compositor and the helper is installed.
    (when (and (eq renderer quiver--x11-renderer)
               (require 'quiver-x11-alpha nil t))
      (setq renderer (quiver--x11-alpha-backend quiver-x11-rendering)))
    (funcall (quiver--renderer-load renderer) frame directory)
    renderer))

(provide 'quiver-renderer)
;;; quiver-renderer.el ends here
