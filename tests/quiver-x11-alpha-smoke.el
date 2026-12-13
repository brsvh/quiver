;;; quiver-x11-alpha-smoke.el --- Actual Emacs ARGB integration test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Select the actual installed renderer through the public customization.
(require 'quiver)
(setq quiver-x11-rendering 'alpha)
(defvar quiver-test-x11-expect
  (if (equal (getenv "QUIVER_PROBE_EXPECT") "binary") 'binary 'alpha))
(load (expand-file-name "quiver-x11-native-smoke.el"
                        (file-name-directory load-file-name)) nil t)
