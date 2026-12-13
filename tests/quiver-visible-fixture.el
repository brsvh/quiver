;;; quiver-visible-fixture.el --- Shared public-scope GUI fixture -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; This provider is deliberately deterministic, but every query, timer,
;; controller, renderer attachment and failure uses the installed package.
(require 'quiver-mode)
(require 'cl-lib)

(defvar-local quiver-visible-test-bindings nil)

(defun quiver-visible-test-provider (query deliver)
  "Deliver the fixture binding containing QUERY's captured position."
  (funcall deliver
           (cl-find-if (lambda (binding)
                         (quiver--result-contains-p binding
                                                    (quiver-query-position query)))
                       quiver-visible-test-bindings))
  nil)

(defun quiver-visible-test-enable (specs)
  "Enable real semantic mode for SPECS of (WINDOW DEFINITION TARGET).
Set up all documents before enabling any mode. Multiple windows can
share a buffer with different bindings. Do not select a window or call
a private controller, provider, or native attachment entry point."
  (setq quiver-window-scope 'visible)
  (let ((buffers (delete-dups (mapcar (lambda (spec) (window-buffer (car spec)))
                                      specs))))
    (dolist (buffer buffers)
      (with-current-buffer buffer
        (when quiver-mode (quiver-mode -1))
        (setq-local quiver-visible-test-bindings nil
                    quiver-provider-function #'quiver-visible-test-provider
                    quiver-provider-context-function nil
                    quiver-backend 'auto
                    quiver-activation 'point
                    quiver-highlight-references nil
                    quiver-idle-delay .05
                    quiver-cache-size 32
                    quiver-cache-ttl 300
                    quiver--requests 0)
        (quiver--cache-clear)))
    (dolist (spec specs)
      (with-current-buffer (window-buffer (car spec))
        (cl-pushnew (make-quiver-result :definition (nth 1 spec)
                                        :references (list (nth 2 spec)))
                    quiver-visible-test-bindings :test #'equal)))
    (dolist (buffer buffers)
      (with-current-buffer buffer (quiver-mode 1)))))

(defun quiver-visible-test-ready (window)
  "Return WINDOW's actual acknowledged semantic drawing, or nil."
  (let* ((state (quiver--controller-for-window window))
         (session (and state (quiver--controller-renderer state))))
    (and state session
         (quiver--controller-owned-p state)
         (quiver--controller-result state)
         (quiver--controller-native-ready state)
         (not (quiver--controller-overlays state))
         (not (quiver--controller-render-error state))
         (quiver--session-owned-p session)
         (quiver--session-automatic session)
         (eq session (quiver--session-for-window window))
         (= 1 (length (plist-get (quiver--session-last-geometry session) :curves)))
         session)))

(defun quiver-visible-test-assert (session &optional requests)
  "Assert that SESSION still owns its semantic result and native surface.
If REQUESTS is non-nil, require exactly that many document queries."
  (let ((window (quiver--session-window session)))
    (unless (eq session (quiver-visible-test-ready window))
      (error "Semantic drawing no longer ready for %S: %S"
             window (quiver--controller-for-window window)))
    (when requests
      (with-current-buffer (quiver--session-buffer session)
        (unless (= quiver--requests requests)
          (error "Unexpected provider requests: %d, expected %d"
                 quiver--requests requests))))
    session))

(defun quiver-visible-test-disable (buffer)
  "Retire BUFFER's actual semantic controllers through the public mode."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when quiver-mode (quiver-mode -1)))))

(provide 'quiver-visible-fixture)
;;; quiver-visible-fixture.el ends here
