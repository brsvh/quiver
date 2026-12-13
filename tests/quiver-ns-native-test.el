;;; quiver-ns-native-test.el --- NS module handle smoke -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'cl-lib)

(module-load (expand-file-name (concat "quiver-native" module-file-suffix)))

(ert-deftest quiver-ns-native-handle-abi ()
  (should (featurep 'quiver-native))
  (dolist (name '(quiver-native-create quiver-native-bind
                  quiver-native-update quiver-native-hide
                  quiver-native-clear quiver-native-inspect quiver-native-state))
    (should (fboundp name)))
  (let ((a (quiver-native-create))
        (b (quiver-native-create)))
    (unwind-protect
        (progn
          (should-not (eq a b))
          (should-not (plist-get (quiver-native-state a) :bound))
          (should-not (plist-get (quiver-native-state b) :attached))
          (should-error (quiver-native-state nil))
          (should-error (quiver-native-update a [0.0 0.0 100.0 100.0]
                                              [] [0.0 1.0 1.0 .65 3.0] nil))
          (quiver-native-hide a)
          (quiver-native-clear a)
          (quiver-native-clear a)
          (should-not (plist-get (quiver-native-state b) :bound)))
      (quiver-native-clear a)
      (quiver-native-clear b))))

(ert-deftest quiver-ns-native-state-survives-lisp-reentry ()
  ;; The native state function constructs its Lisp result with 'list'.
  ;; Exercise that real API boundary with a callback that allocates,
  ;; collects garbage and services pending input. The standalone native
  ;; layer test additionally rotates the mock host's actual Cocoa pool.
  (let ((handle (quiver-native-create))
        (original-list (symbol-function 'list))
        (entered 0)
        (inside nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'list)
                     (lambda (&rest items)
                       (when (and (not inside)
                                  (eq (car items) :bound)
                                  (eq (nth 2 items) :attached))
                         (setq inside t)
                         (unwind-protect
                             (progn
                               (cl-incf entered)
                               (garbage-collect)
                               (accept-process-output nil .001))
                           (setq inside nil)))
                       (apply original-list items))))
            (dotimes (_ 8)
              (let ((state (quiver-native-state handle)))
                (should-not (plist-get state :bound))
                (should-not (plist-get state :attached))
                (should (= 0 (plist-get state :curves))))))
          (should (= entered 8)))
      (quiver-native-clear handle))))
