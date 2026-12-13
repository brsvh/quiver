;;; quiver-x11-alpha.el --- Optional composited X11 renderer -*- lexical-binding: t; -*-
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
;; Loaded lazily for an X11 session when smooth rendering is requested.
;; A helper owns the root sibling; the normal native child remains bound
;; and available when a helper is missing, exits, or cannot composite.
;;; Code:
(require 'quiver)
(require 'cl-lib)
(require 'subr-x)

(defvar quiver-alpha--helper
  (expand-file-name "quiver-x11-alpha-helper" quiver--directory)
  "Absolute path to the optional executable beside the package.")
(defvar quiver-alpha--process nil)
(defvar quiver-alpha--key nil)
(defvar quiver-alpha--serial 0)
(defvar quiver-alpha--info nil)
(defvar quiver-alpha--status nil)
(defvar quiver-alpha--timeout nil)

(defun quiver-alpha--cancel-timeout ()
  "Cancel the current helper acknowledgement deadline."
  (when (timerp quiver-alpha--timeout)
    (cancel-timer quiver-alpha--timeout))
  (setq quiver-alpha--timeout nil))

(defun quiver-alpha--arm-timeout (process serial)
  "Retire PROCESS if its current SERIAL is not acknowledged."
  (quiver-alpha--cancel-timeout)
  (setq quiver-alpha--timeout
        (run-at-time 2 nil #'quiver-alpha--timed-out process serial)))

(defun quiver-alpha--timed-out (process serial)
  "Fall back when the matching PROCESS and SERIAL stop responding."
  (when (and (eq process quiver-alpha--process)
             (= serial quiver-alpha--serial))
    (quiver-alpha--stop)
    (setq quiver-alpha--status 'fallback)
    (quiver--queue)))

(defun quiver-alpha--filter (process chunk)
  "Collect complete, generation-checked helper replies."
  (when (eq process quiver-alpha--process)
    (let* ((data (concat (process-get process 'fragment) chunk))
           (lines (split-string data "\n")))
      (process-put process 'fragment (car (last lines)))
      (dolist (line (butlast lines))
        (let ((parts (split-string line " " t)))
          (pcase (car parts)
            ("ready"
             ;; A draw may already be pending before startup is confirmed.
             (when (eq quiver-alpha--status 'starting)
               (quiver-alpha--cancel-timeout)
               (setq quiver-alpha--status 'ready)))
            ("drawn"
             (when (and (= (length parts) 5)
                        (= (string-to-number (nth 1 parts)) quiver-alpha--serial))
               (quiver-alpha--cancel-timeout)
               (setq quiver-alpha--status 'drawn
                     quiver-alpha--info
                     (list :window (string-to-number (nth 2 parts))
                           :mapped t :input-rectangles 0
                           :root-x (string-to-number (nth 3 parts))
                           :root-y (string-to-number (nth 4 parts))
                           :opacity-mode 'alpha))))
            ("hidden"
             (when (= (string-to-number (or (nth 1 parts) "0")) quiver-alpha--serial)
               (quiver-alpha--cancel-timeout)
               (setq quiver-alpha--status 'hidden quiver-alpha--info nil)))))))))

(defun quiver-alpha--sentinel (process _event)
  "Retire an exited worker without letting old callbacks touch new sessions."
  (when (and (eq process quiver-alpha--process)
             (not (process-live-p process)))
    (quiver-alpha--cancel-timeout)
    (setq quiver-alpha--process nil quiver-alpha--key nil
          quiver-alpha--info nil quiver-alpha--status 'fallback)
    ;; Redisplay and the native child update must not run in a process
    ;; sentinel.  The shared renderer will revalidate the captured session.
    (quiver--queue)))

(defun quiver-alpha--stop ()
  "Cancel pending work and retire the current helper process."
  (quiver-alpha--cancel-timeout)
  (let ((process quiver-alpha--process))
    ;; Invalidate callbacks before closing the pipe.
    (setq quiver-alpha--process nil quiver-alpha--key nil
          quiver-alpha--info nil)
    (when (and (processp process) (process-live-p process))
      (delete-process process))))

(defun quiver-alpha--bind (frame)
  "Bind the existing child and start a compositor helper for FRAME."
  (quiver-alpha--stop)
  (quiver--x11-bind frame)
  (setq quiver-alpha--status 'fallback)
  (when (file-executable-p quiver-alpha--helper)
    (condition-case err
        (let* ((stderr (with-current-buffer (get-buffer-create " *Quiver ARGB stderr*")
                         (erase-buffer)
                         (current-buffer)))
               (display (or (frame-parameter frame 'display) (terminal-name frame)))
               (id (frame-parameter frame 'window-id))
               (process (make-process
                         :name "quiver-x11-alpha" :buffer nil
                         :command (list quiver-alpha--helper display (format "%s" id))
                         :connection-type 'pipe :coding 'utf-8-unix
                         :noquery t :filter #'quiver-alpha--filter
                         :sentinel #'quiver-alpha--sentinel
                         :stderr stderr)))
          (setq quiver-alpha--process process quiver-alpha--status 'starting)
          (process-put process 'fragment "")
          (quiver-alpha--arm-timeout process quiver-alpha--serial))
      (error
       (quiver-alpha--stop)
       (setq quiver-alpha--status 'fallback)
       (message "Quiver ARGB helper unavailable: %s"
                (error-message-string err))))))

(defun quiver-alpha--number (value)
  "Format numeric geometry without reader syntax or locale ambiguity."
  (format "%.12g" (float value)))

(defun quiver-alpha--update (clip curves style flip)
  "Submit shared CLIP, CURVES, STYLE and FLIP to the native helper."
  (if (not (and (processp quiver-alpha--process)
                (process-live-p quiver-alpha--process)))
      (quiver-x11-update clip curves style flip)
    (let ((key (list clip curves style flip)))
      (if (equal key quiver-alpha--key)
          :unchanged
        (condition-case nil
            (progn
              ;; Never show a binary child and a composited sibling together.
              (quiver-x11-hide)
              (cl-incf quiver-alpha--serial)
              (setq quiver-alpha--key key quiver-alpha--info nil
                    quiver-alpha--status 'pending)
              (quiver-alpha--arm-timeout quiver-alpha--process quiver-alpha--serial)
              (let ((values (append
                             (list quiver-alpha--serial
                                   (floor (aref clip 0)) (floor (aref clip 1))
                                   (ceiling (aref clip 2)) (ceiling (aref clip 3)))
                             (append style nil)
                             (list (if flip 1 0) (length curves))
                             (apply #'append (mapcar (lambda (v) (append v nil)) curves)))))
                (process-send-string quiver-alpha--process
                                     (concat "D " (mapconcat #'quiver-alpha--number values " ") "\n")))
              t)
          (error
           (quiver-alpha--stop)
           (setq quiver-alpha--status 'fallback)
           (quiver-x11-update clip curves style flip)))))))

(defun quiver-alpha--hide ()
  "Hide both possible X11 surfaces without releasing the child binding."
  (setq quiver-alpha--key nil quiver-alpha--info nil)
  (when (and (processp quiver-alpha--process)
             (process-live-p quiver-alpha--process))
    (condition-case nil
        (progn
          (cl-incf quiver-alpha--serial)
          (setq quiver-alpha--status 'hiding)
          (quiver-alpha--arm-timeout quiver-alpha--process quiver-alpha--serial)
          (process-send-string quiver-alpha--process
                               (format "H %d\n" quiver-alpha--serial)))
      (error (quiver-alpha--stop))))
  (quiver-x11-hide))

(defun quiver-alpha--clear ()
  "Release both possible X11 surfaces."
  (quiver-alpha--stop)
  (setq quiver-alpha--status nil)
  (quiver-x11-clear))

(defun quiver-alpha--inspect ()
  "Report the last acknowledged alpha surface or the native child."
  (append (or quiver-alpha--info
              (quiver-x11-inspect))
          (list :alpha-status quiver-alpha--status)))

(defconst quiver-alpha--renderer
  (quiver--renderer-create :name 'x11-alpha :load #'quiver--x11-load
                           :bind #'quiver-alpha--bind :update #'quiver-alpha--update
                           :hide #'quiver-alpha--hide :clear #'quiver-alpha--clear
                           :inspect #'quiver-alpha--inspect))
(defun quiver--x11-alpha-backend ()
  "Return the optional ARGB renderer descriptor."
  quiver-alpha--renderer)

(provide 'quiver-x11-alpha)
;;; quiver-x11-alpha.el ends here
