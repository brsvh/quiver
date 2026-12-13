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

(cl-defstruct (quiver-win32--worker (:constructor quiver-win32--worker-create))
  helper process stderr serial ready status key info deadline failure
  protocol application-focus)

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

(defun quiver-win32--live-p (worker)
  "Return non-nil when WORKER's process is still alive."
  (let ((process (quiver-win32--worker-process worker)))
    (and (processp process) (process-live-p process))))

(defun quiver-win32--clear (worker)
  "Retire only WORKER, ignoring any subsequent replies from its process."
  (let ((process (quiver-win32--worker-process worker))
        (stderr (quiver-win32--worker-stderr worker)))
    (setf (quiver-win32--worker-process worker) nil
          (quiver-win32--worker-stderr worker) nil
          (quiver-win32--worker-serial worker) 0
          (quiver-win32--worker-ready worker) nil
          (quiver-win32--worker-protocol worker) nil
          (quiver-win32--worker-application-focus worker) nil
          (quiver-win32--worker-status worker) nil
          (quiver-win32--worker-key worker) nil
          (quiver-win32--worker-info worker) nil
          (quiver-win32--worker-deadline worker) nil
          (quiver-win32--worker-failure worker) nil)
    (unwind-protect
        (when (and (processp process) (process-live-p process))
          (delete-process process))
      (when (buffer-live-p stderr)
        (when-let* ((pipe (get-buffer-process stderr)))
          (delete-process pipe))
        (kill-buffer stderr)))))

(defun quiver-win32--check (worker)
  "Signal a recoverable error if WORKER is unavailable."
  (cond
   ((quiver-win32--worker-failure worker)
    (error "Quiver Win32: %s" (quiver-win32--worker-failure worker)))
   ((not (quiver-win32--live-p worker))
    (error "Quiver Win32: native worker exited"))
   ((and (quiver-win32--worker-deadline worker)
         (> (float-time) (quiver-win32--worker-deadline worker)))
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

(defun quiver-win32--accept-line (worker line)
  "Accept LINE only for WORKER's current request generation."
  (let ((parts (split-string line " " t)))
    (pcase (car parts)
      ("ready"
       (unless (and (= (length parts) 3) (member (nth 1 parts) '("1" "2"))
                    (> (quiver-win32--number (nth 2 parts)) 0)
                    (not (quiver-win32--worker-ready worker)))
         (error "Incompatible native helper protocol"))
       (setf (quiver-win32--worker-ready worker)
             (quiver-win32--number (nth 2 parts))
             (quiver-win32--worker-protocol worker)
             (quiver-win32--number (nth 1 parts)))
       (when (eq (quiver-win32--worker-status worker) 'starting)
         (setf (quiver-win32--worker-status worker) 'ready
               (quiver-win32--worker-deadline worker) nil)))
      ((or "drawn" "presented")
       (unless (= (length parts) 9) (error "Invalid native presentation reply"))
       (let ((serial (quiver-win32--number (nth 1 parts))))
         (when (> serial (quiver-win32--worker-serial worker))
           (error "Unexpected reply serial"))
         (when (= serial (quiver-win32--worker-serial worker))
           (let ((hwnd (quiver-win32--number (nth 2 parts)))
                 (x (quiver-win32--signed (nth 3 parts)))
                 (y (quiver-win32--signed (nth 4 parts)))
                 (width (quiver-win32--number (nth 5 parts)))
                 (height (quiver-win32--number (nth 6 parts)))
                 (dpi (quiver-win32--number (nth 7 parts)))
                 (mapped (quiver-win32--number (nth 8 parts))))
             (unless (and (if (equal (car parts) "drawn")
                              (eq (quiver-win32--worker-status worker) 'pending)
                            (and (eql (quiver-win32--worker-protocol worker) 2)
                                 (eq (quiver-win32--worker-status worker) 'drawn)))
                          (eq (car (quiver-win32--worker-key worker)) 'draw)
                          (eql hwnd (quiver-win32--worker-ready worker))
                          (> width 0) (> height 0) (> dpi 0)
                          (memq mapped '(0 1)))
               (error "Unexpected native drawing acknowledgement"))
             (setf (quiver-win32--worker-info worker)
                   (list :window hwnd :root-x x :root-y y
                         :width width :height height :dpi dpi :mapped (= mapped 1))
                   (quiver-win32--worker-status worker) 'drawn
                   (quiver-win32--worker-deadline worker) nil)))))
      ("hidden"
       (unless (= (length parts) 2) (error "Invalid hidden reply"))
       (let ((serial (quiver-win32--number (nth 1 parts))))
         (when (> serial (quiver-win32--worker-serial worker))
           (error "Unexpected reply serial"))
         (when (= serial (quiver-win32--worker-serial worker))
           (unless (and (eq (quiver-win32--worker-status worker) 'pending)
                        (eq (car (quiver-win32--worker-key worker)) 'hide))
             (error "Unexpected native hide acknowledgement"))
           (setf (quiver-win32--worker-status worker) 'hidden
                 (quiver-win32--worker-deadline worker) nil
                 (quiver-win32--worker-info worker) nil))))
      (_ (error "Unknown native helper reply")))))

(defun quiver-win32--filter (worker process chunk)
  "Collect bounded replies from WORKER's PROCESS in CHUNK."
  (when (and (eq process (quiver-win32--worker-process worker))
             (not (quiver-win32--worker-failure worker)))
    (condition-case err
        (let* ((data (concat (process-get process 'fragment) chunk))
               (lines (split-string data "\n")))
          (when (> (length data) 65536) (error "Oversized native reply"))
          (process-put process 'fragment (car (last lines)))
          (dolist (line (butlast lines))
            (quiver-win32--accept-line worker (string-trim-right line "\r"))))
      (error (setf (quiver-win32--worker-failure worker)
                   (error-message-string err))))))

(defun quiver-win32--sentinel (worker process event)
  "Record EVENT only for WORKER's current PROCESS."
  (when (and (eq process (quiver-win32--worker-process worker))
             (not (process-live-p process)))
    (let* ((stderr (quiver-win32--worker-stderr worker))
           (details (when (buffer-live-p stderr)
                      (with-current-buffer stderr
                        (string-trim (buffer-substring-no-properties
                                      (max (point-min) (- (point-max) 2048))
                                      (point-max)))))))
      (setf (quiver-win32--worker-failure worker)
            (concat (string-trim event)
                    (if (and details (not (string-empty-p details)))
                        (concat ": " details) ""))))))

(defun quiver-win32--bind (worker frame)
  "Start WORKER for FRAME's published HWND and this Emacs PID."
  (quiver-win32--clear worker)
  (let* ((value (frame-parameter frame 'window-id))
         (hwnd (if (integerp value) value (quiver-win32--number value)))
         (w32-start-process-show-window nil))
    (unless (> hwnd 0) (user-error "Missing Win32 frame identity"))
    (let ((stderr (generate-new-buffer " *Quiver Win32 stderr*")))
      (setf (quiver-win32--worker-stderr worker) stderr
            (quiver-win32--worker-status worker) 'starting
            (quiver-win32--worker-deadline worker) (+ (float-time) 3)
            (quiver-win32--worker-process worker)
            (make-process :name "quiver-win32" :buffer nil :stderr stderr
                          :command (list (quiver-win32--worker-helper worker)
                                         "--serve" (number-to-string hwnd)
                                         (number-to-string (emacs-pid)))
                          :connection-type 'pipe :coding 'utf-8-unix :noquery t
                          :filter (lambda (process chunk)
                                    (quiver-win32--filter worker process chunk))
                          :sentinel (lambda (process event)
                                      (quiver-win32--sentinel worker process event))))
      t)))

(defun quiver-win32--draw-command (serial clip curves style flip-y &optional application-focus)
  "Encode SERIAL, CLIP, CURVES, STYLE and FLIP-Y without a shell.
APPLICATION-FOCUS selects the opt-in version 2 foreground-process policy."
  (let ((numbers (append (mapcar #'round (append clip nil))
                         (append style nil) (list (if flip-y 1 0) (length curves))
                         (apply #'append (mapcar (lambda (curve) (append curve nil))
                                                curves)))))
    (concat (if application-focus "draw-app " "draw ") (number-to-string serial) " "
            (mapconcat #'number-to-string numbers " ") "\n")))

(defun quiver-win32--submit (worker key command)
  "Send COMMAND for KEY to WORKER, or wait for its pending generation."
  (quiver-win32--check worker)
  (if (equal key (quiver-win32--worker-key worker))
      (if (eq (quiver-win32--worker-status worker) 'pending) :pending :unchanged)
    (cl-incf (quiver-win32--worker-serial worker))
    (setf (quiver-win32--worker-key worker) key
          (quiver-win32--worker-status worker) 'pending
          (quiver-win32--worker-deadline worker) (+ (float-time) 3))
    (process-send-string (quiver-win32--worker-process worker)
                         (funcall command (quiver-win32--worker-serial worker)))
    :pending))

(defun quiver-win32--focus-policy (worker application-focus)
  "Set WORKER's APPLICATION-FOCUS policy, returning non-nil on change."
  (unless (eq (quiver-win32--worker-application-focus worker) application-focus)
    (setf (quiver-win32--worker-application-focus worker) application-focus)
    t))

(defun quiver-win32--update (worker clip curves style flip-y)
  "Submit CLIP, CURVES, STYLE and FLIP-Y to WORKER."
  (let ((application-focus (quiver-win32--worker-application-focus worker)))
    (cond
     ((or (zerop (length curves)) (zerop (aref style 3)))
      (quiver-win32--hide worker))
     (application-focus
      (quiver-win32--check worker)
      ;; Wait for the capability handshake before sending the new command.
      ;; The geometry watcher observes READY and queues another update.
      (cond
       ((not (quiver-win32--worker-protocol worker)) :pending)
       ((< (quiver-win32--worker-protocol worker) 2)
        (user-error "Rebuild the Windows helper with M-x quiver-build-native for visible frame scope"))
       (t
        (quiver-win32--submit
         worker (list 'draw clip curves style flip-y t)
         (lambda (serial)
           (quiver-win32--draw-command serial clip curves style flip-y t))))))
     (t
      (quiver-win32--submit
       worker (list 'draw clip curves style flip-y nil)
       (lambda (serial)
         (quiver-win32--draw-command serial clip curves style flip-y)))))))

(defun quiver-win32--hide (worker)
  "Hide WORKER's surface without replacing its process."
  (quiver-win32--submit worker '(hide) (lambda (serial) (format "hide %d\n" serial))))

(defun quiver-win32--inspect (worker)
  "Return WORKER's last acknowledged native state and diagnostics."
  (append (list :bound (and (quiver-win32--live-p worker) t)
                :worker (and (quiver-win32--live-p worker)
                             (process-id (quiver-win32--worker-process worker)))
                :status (quiver-win32--worker-status worker)
                :serial (quiver-win32--worker-serial worker)
                :protocol (quiver-win32--worker-protocol worker)
                :application-focus (quiver-win32--worker-application-focus worker)
                :failure (quiver-win32--worker-failure worker))
          (quiver-win32--worker-info worker)))

(defun quiver-win32--geometry-key (worker)
  "Observe WORKER's reply generation or signal its failure."
  (quiver-win32--check worker)
  (list (quiver-win32--worker-serial worker)
        (quiver-win32--worker-status worker)
        (quiver-win32--worker-ready worker)))

(defun quiver-win32--instantiate (_frame)
  "Return a new operation set with a privately owned Win32 worker."
  (let ((worker (quiver-win32--worker-create :helper quiver-win32--helper :serial 0)))
    (quiver--renderer-create
     :name 'w32
     :bind (lambda (frame) (quiver-win32--bind worker frame))
     :update (lambda (clip curves style flip-y)
               (quiver-win32--update worker clip curves style flip-y))
     :focus-policy (lambda (application-focus)
                     (quiver-win32--focus-policy worker application-focus))
     :hide (lambda () (quiver-win32--hide worker))
     :clear (lambda () (quiver-win32--clear worker))
     :inspect (lambda () (quiver-win32--inspect worker))
     :geometry-key (lambda () (quiver-win32--geometry-key worker)))))

(provide 'quiver-win32)
;;; quiver-win32.el ends here
