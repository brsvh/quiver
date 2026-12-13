;;; quiver-win32.el --- Native Windows renderer -*- lexical-binding: t; -*-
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
;; Private transport for the independently owned Win32 layered window.
;; One worker per active session, latest-generation acknowledgements.
;;; Code:

(require 'quiver-renderer)
(require 'cl-lib)
(require 'subr-x)

(defvar w32-start-process-show-window)
(defvar quiver-win32--helper nil)
(defvar quiver-win32--process nil)
(defvar quiver-win32--serial 0)
(defvar quiver-win32--ready nil)
(defvar quiver-win32--status nil)
(defvar quiver-win32--key nil)
(defvar quiver-win32--info nil)
(defvar quiver-win32--deadline nil)
(defvar quiver-win32--failure nil)

(defun quiver-win32--load (frame directory)
  "Check FRAME and the installed helper in DIRECTORY without starting it."
  (unless (and (eq system-type 'windows-nt)
               (eq (window-system frame) 'w32)
               (display-graphic-p frame)
               (not (frame-parent frame)))
    (user-error "Quiver Win32 requires an ordinary native Windows frame"))
  (let ((helper (expand-file-name "quiver-win32-helper.exe" directory)))
    (unless (file-executable-p helper)
      (user-error "Windows helper not built: run M-x quiver-build-native"))
    (setq quiver-win32--helper helper)))

(defun quiver-win32--live-p ()
  "Return non-nil when the current worker is still alive."
  (and (processp quiver-win32--process)
       (process-live-p quiver-win32--process)))

(defun quiver-win32--clear ()
  "Retire the current worker before any of its callbacks can run."
  (let ((process quiver-win32--process))
    (setq quiver-win32--process nil quiver-win32--serial 0
          quiver-win32--ready nil quiver-win32--status nil
          quiver-win32--key nil quiver-win32--info nil
          quiver-win32--deadline nil quiver-win32--failure nil)
    (when (and (processp process) (process-live-p process))
      (delete-process process))))

(defun quiver-win32--check ()
  "Signal a recoverable error if the current worker is unavailable."
  (cond
   (quiver-win32--failure (error "Quiver Win32: %s" quiver-win32--failure))
   ((not (quiver-win32--live-p))
    (error "Quiver Win32: native worker exited"))
   ((and quiver-win32--deadline (> (float-time) quiver-win32--deadline))
    (error "Quiver Win32: native acknowledgement timed out"))))

(defun quiver-win32--number (value)
  "Parse a nonnegative decimal protocol VALUE, or signal an error."
  (unless (and (stringp value) (string-match-p "\\`[0-9]+\\'" value))
    (error "Invalid numeric reply"))
  (string-to-number value))

(defun quiver-win32--signed (value)
  "Parse a signed decimal protocol VALUE, or signal an error."
  (unless (and (stringp value) (string-match-p "\\`-?[0-9]+\\'" value))
    (error "Invalid signed reply"))
  (string-to-number value))

(defun quiver-win32--accept-line (line)
  "Accept a complete reply LINE only for the active request generation."
  (let ((parts (split-string line " " t)))
    (pcase (car parts)
      ("ready"
       (unless (and (= (length parts) 3) (equal (nth 1 parts) "1")
                    (> (quiver-win32--number (nth 2 parts)) 0)
                    (not quiver-win32--ready))
         (error "Incompatible native helper protocol"))
       (setq quiver-win32--ready (quiver-win32--number (nth 2 parts)))
       (when (eq quiver-win32--status 'starting)
         (setq quiver-win32--status 'ready quiver-win32--deadline nil)))
      ("drawn"
       (unless (= (length parts) 9) (error "Invalid drawn reply"))
       (let ((serial (quiver-win32--number (nth 1 parts))))
         (when (> serial quiver-win32--serial) (error "Unexpected reply serial"))
         (when (= serial quiver-win32--serial)
           (let ((hwnd (quiver-win32--number (nth 2 parts)))
                 (x (quiver-win32--signed (nth 3 parts)))
                 (y (quiver-win32--signed (nth 4 parts)))
                 (width (quiver-win32--number (nth 5 parts)))
                 (height (quiver-win32--number (nth 6 parts)))
                 (dpi (quiver-win32--number (nth 7 parts)))
                 (mapped (quiver-win32--number (nth 8 parts))))
             (unless (and (eq quiver-win32--status 'pending)
                          (eq (car quiver-win32--key) 'draw)
                          (eql hwnd quiver-win32--ready)
                          (> width 0) (> height 0) (> dpi 0)
                          (memq mapped '(0 1)))
               (error "Unexpected native drawing acknowledgement"))
             (setq quiver-win32--info
                   (list :window hwnd :root-x x :root-y y
                         :width width :height height :dpi dpi :mapped (= mapped 1))
                   quiver-win32--status 'drawn quiver-win32--deadline nil)))))
      ("hidden"
       (unless (= (length parts) 2) (error "Invalid hidden reply"))
       (let ((serial (quiver-win32--number (nth 1 parts))))
         (when (> serial quiver-win32--serial) (error "Unexpected reply serial"))
         (when (= serial quiver-win32--serial)
           (unless (and (eq quiver-win32--status 'pending)
                        (eq (car quiver-win32--key) 'hide))
             (error "Unexpected native hide acknowledgement"))
           (setq quiver-win32--status 'hidden quiver-win32--deadline nil
                 quiver-win32--info nil))))
      (_ (error "Unknown native helper reply")))))

(defun quiver-win32--filter (process chunk)
  "Collect bounded replies from the current PROCESS, ignoring retired workers."
  (when (and (eq process quiver-win32--process) (not quiver-win32--failure))
    (condition-case err
        (let* ((data (concat (process-get process 'fragment) chunk))
               (lines (split-string data "\n")))
          (when (> (length data) 65536) (error "Oversized native reply"))
          (process-put process 'fragment (car (last lines)))
          (dolist (line (butlast lines))
            (quiver-win32--accept-line (string-trim-right line "\r"))))
      (error (setq quiver-win32--failure (error-message-string err))))))

(defun quiver-win32--sentinel (process event)
  "Record a current PROCESS failure; geometry polling owns recovery.
EVENT from a retired process cannot affect a replacement session."
  (when (and (eq process quiver-win32--process) (not (process-live-p process)))
    (setq quiver-win32--failure (string-trim event))))

(defun quiver-win32--bind (frame)
  "Start one worker for FRAME's published HWND and this Emacs PID."
  (quiver-win32--clear)
  (let* ((value (frame-parameter frame 'window-id))
         (hwnd (if (integerp value) value (quiver-win32--number value)))
         (stderr (get-buffer-create " *Quiver Win32 stderr*"))
         (w32-start-process-show-window nil))
    (unless (> hwnd 0) (user-error "Missing Win32 frame identity"))
    (with-current-buffer stderr (erase-buffer))
    (setq quiver-win32--status 'starting quiver-win32--deadline (+ (float-time) 3)
          quiver-win32--process
          (make-process :name "quiver-win32" :buffer nil :stderr stderr
                        :command (list quiver-win32--helper "--serve"
                                       (number-to-string hwnd)
                                       (number-to-string (emacs-pid)))
                        :connection-type 'pipe :coding 'utf-8-unix :noquery t
                        :filter #'quiver-win32--filter
                        :sentinel #'quiver-win32--sentinel))
    t))

(defun quiver-win32--draw-command (serial clip curves style flip-y)
  "Encode SERIAL, CLIP, CURVES, STYLE and FLIP-Y without a shell."
  (let ((numbers (append (mapcar #'round (append clip nil))
                         (append style nil) (list (if flip-y 1 0) (length curves))
                         (apply #'append (mapcar (lambda (curve) (append curve nil))
                                                curves)))))
    (concat "draw " (number-to-string serial) " "
            (mapconcat #'number-to-string numbers " ") "\n")))

(defun quiver-win32--submit (key command)
  "Send COMMAND for KEY, or wait for the already submitted generation."
  (quiver-win32--check)
  (if (equal key quiver-win32--key)
      (if (eq quiver-win32--status 'pending) :pending :unchanged)
    (cl-incf quiver-win32--serial)
    (setq quiver-win32--key key quiver-win32--status 'pending
          quiver-win32--deadline (+ (float-time) 3))
    (process-send-string quiver-win32--process
                         (funcall command quiver-win32--serial))
    :pending))

(defun quiver-win32--update (clip curves style flip-y)
  "Submit shared CLIP, CURVES, STYLE and FLIP-Y to the worker."
  (if (or (zerop (length curves)) (zerop (aref style 3)))
      (quiver-win32--hide)
    (quiver-win32--submit
     (list 'draw clip curves style flip-y)
     (lambda (serial) (quiver-win32--draw-command serial clip curves style flip-y)))))

(defun quiver-win32--hide ()
  "Hide the surface without replacing the worker."
  (quiver-win32--submit '(hide) (lambda (serial) (format "hide %d\n" serial))))

(defun quiver-win32--inspect ()
  "Return the last acknowledged native state and worker diagnostics."
  (append (list :bound (and (quiver-win32--live-p) t)
                :worker (and (quiver-win32--live-p)
                             (process-id quiver-win32--process))
                :status quiver-win32--status :serial quiver-win32--serial
                :failure quiver-win32--failure)
          quiver-win32--info))

(defun quiver-win32--geometry-key ()
  "Observe reply generations or signal worker failure on the Emacs thread."
  (quiver-win32--check)
  (list quiver-win32--serial quiver-win32--status quiver-win32--ready))

(provide 'quiver-win32)
;;; quiver-win32.el ends here
