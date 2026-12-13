;;; quiver-demos.el --- Development-only graphical demonstrations -*- lexical-binding: t; -*-
;; Author: Julian Herrera <vidjuheffex@users.noreply.github.com>
;; Assisted-by: ChatGPT:GPT-6.2
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; Explicitly loaded from a source checkout by the Makefile.  Not packaged.
;;; Code:
(require 'quiver)
(require 'quiver-elisp)

(defun quiver-demo-refresh ()
  "Force a redraw of the active session."
  (interactive)
  (when-let* ((session (quiver--current-session)))
            (quiver--cancel-redraw session))
  (quiver--refresh))

(defun quiver-demo-flip-y ()
  "Toggle the native path orientation for troubleshooting."
  (interactive)
  (setq quiver-flip-y (not quiver-flip-y))
  (quiver-demo-refresh)
  (message "quiver-flip-y = %s" quiver-flip-y))

(defun quiver-demo-calibrate ()
  "Toggle a fixed-coordinate curve independent of text geometry."
  (interactive)
  (unless (quiver--current-session) (user-error "No active arrow session"))
  (setf (quiver--session-calibration (quiver--current-session))
        (not (quiver--session-calibration (quiver--current-session))))
  (quiver-demo-refresh))

(defun quiver-demo ()
  "Open a disposable Scheme frame and draw two manually supplied arrows."
  (interactive)
  (require 'scheme)
  (quiver--prepare-renderer (selected-frame) quiver--directory)
  (let ((buffer (generate-new-buffer "*quiver-demo*"))
        (frame nil) (ranges nil) (ok nil))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (scheme-mode)
            (insert ";; Native binding arrows — edit, click, select, scroll.\n\n"
                    "(define (calculate x)\n"
                    "  (let ((result (* x 2)))\n"
                    "    (+ result result)))\n\n"
                    ";; Scroll down to hide the arrows, back up to restore them.\n")
            (dotimes (i 70) (insert (format ";; Scroll test %02d\n" (1+ i))))
            (goto-char (point-min))
            (setq ranges (cl-loop repeat 3 do (search-forward "result")
                                  collect (cons (- (point) 6) (point))))
            (goto-char (point-min))
            (set-buffer-modified-p nil)
            (setq buffer-undo-list nil))
          (setq frame (make-frame '((width . 85) (height . 28)
                                    (tool-bar-lines . 0) (tab-bar-lines . 0))))
          (let ((window (frame-selected-window frame)))
            (set-window-buffer window buffer)
            (set-window-point window (with-current-buffer buffer (point-min)))
            (set-window-start window (with-current-buffer buffer (point-min)))
            (select-frame-set-input-focus frame)
            (quiver-draw window (car ranges) (cdr ranges)))
          (setq ok t))
      (unless ok
        (when (frame-live-p frame) (delete-frame frame))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun quiver-elisp-demo ()
  "Show real local scope analysis in an editable Lisp buffer."
  (interactive)
  (unless (quiver-elisp-available-p)
    (user-error "This demo requires elisp-scope (Emacs 31 or newer)"))
  (let ((buffer (generate-new-buffer "*quiver-elisp-demo*")))
    (switch-to-buffer buffer)
    (emacs-lisp-mode)
    (setq-local lexical-binding t)
    (insert ";; -*- lexical-binding: t; -*-\n"
            ";; Move point or hover over value, result, or adjust.\n"
            ";; The inner result is independent of the outer binding.\n\n"
            "(defun quiver-example (value)\n"
            "  (let* ((result (* value 2))\n"
            "         (adjust (lambda (delta) (+ result delta))))\n"
            "    (list result\n"
            "          (funcall adjust value)\n"
            "          (let ((result 10))\n"
            "            (setq result (+ result 1))\n"
            "            result)\n"
            "          result)))\n")
    (goto-char (point-min))
    (search-forward "(result ")
    (backward-char 4)
    (set-buffer-modified-p nil)
    (setq buffer-undo-list nil)
    (quiver-elisp-enable)))

(provide 'quiver-demos)
;;; quiver-demos.el ends here
