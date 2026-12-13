;;; quiver-build.el --- Explicit native module builds -*- lexical-binding: t; -*-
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
;; Native builds are opt-in, and never run when enabling the minor mode.
;;; Code:

(require 'quiver)
(require 'compile)

(defcustom quiver-native-header-directory nil
  "Directory containing the matching emacs-module.h, or nil for discovery.
When nil, the build script also respects the EMACS_INCLUDE environment variable."
  :type '(choice (const :tag "Discover automatically" nil) directory)
  :group 'quiver)

(defun quiver-build--emacs-executable ()
  "Return the executable of this Emacs, not another Emacs on PATH."
  (let ((file (expand-file-name invocation-name invocation-directory)))
    (unless (file-executable-p file)
      (user-error "Cannot find this Emacs executable: %s" file))
    file))

(defun quiver-build--source (system features)
  "Return the native source path for SYSTEM and compiled Emacs FEATURES."
  (cond
   ((eq system 'gnu/linux)
    (if (member "PGTK" (split-string features))
        "native/quiver-pgtk.c"
      "native/quiver-x11.c"))
   ((eq system 'windows-nt) "native/quiver-win32.cpp")
   (t "native/quiver.m")))

(defun quiver-build--script (directory)
  "Return the build script in DIRECTORY, checking the packaged source."
  (let ((script (expand-file-name
                 (if (eq system-type 'windows-nt) "build-windows.ps1" "build.sh")
                 directory))
        (source (expand-file-name
                 (quiver-build--source system-type system-configuration-features)
                 directory)))
    (unless (and (file-readable-p script) (file-readable-p source)
                 (or (not (eq system-type 'windows-nt))
                     (file-readable-p
                      (expand-file-name "native/quiver-win32-surface.h" directory))))
      (user-error "Quiver build sources missing in %s; check your package recipe"
                  directory))
    script))

(defun quiver-build--command (program script &optional windows)
  "Construct a quoted command for PROGRAM and SCRIPT.
When WINDOWS is non-nil, invoke PowerShell's explicit script-file mode."
  (mapconcat #'shell-quote-argument
             (if windows
                 (list program "-NoProfile" "-NonInteractive" "-ExecutionPolicy"
                       "Bypass" "-File" script)
               (list program script))
             " "))

;;;###autoload
(defun quiver-build-native ()
  "Build the optional platform-native renderer in a compilation buffer.
On Linux select PGTK or X11 according to the compiled Emacs features.
For X11 also build the optional ARGB helper when available.  Use the
running Emacs executable to select the module architecture and ABI.
On Windows build the independent x64 helper with Visual C++ build tools;
no dynamic-module support or Emacs headers are required.
Run asynchronously, and never load the resulting binary automatically.
Restart Emacs after a successful build if a previous module was loaded."
  (interactive)
  (unless (memq system-type '(darwin gnu/linux windows-nt))
    (user-error "No native Quiver build is available for this platform"))
  (unless (or (eq system-type 'windows-nt)
              (and (fboundp 'module-load) (bound-and-true-p module-file-suffix)))
    (user-error "This Emacs lacks dynamic module support"))
  (let* ((default-directory quiver--directory)
         (windows (eq system-type 'windows-nt))
         (script (quiver-build--script default-directory))
         (program (if windows
                      (or (executable-find "pwsh") (executable-find "powershell")
                          (user-error "Cannot find PowerShell"))
                    (or (executable-find "bash") (user-error "Cannot find bash"))))
         (process-environment (copy-sequence process-environment)))
    (unless (file-writable-p default-directory)
      (user-error "Quiver installation directory is not writable: %s"
                  default-directory))
    (unless windows
      (setenv "EMACS" (quiver-build--emacs-executable))
      (when quiver-native-header-directory
        (setenv "EMACS_INCLUDE"
                (expand-file-name quiver-native-header-directory))))
    (compilation-start (quiver-build--command program script windows)
                       'compilation-mode
                       (lambda (_) "*Quiver native build*"))))

(provide 'quiver-build)
;;; quiver-build.el ends here
