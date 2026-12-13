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
