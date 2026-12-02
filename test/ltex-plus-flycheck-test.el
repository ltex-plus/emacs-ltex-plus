;;; ltex-plus-flycheck-test.el --- The flycheck checker -*- lexical-binding: t; -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; How a protocol diagnostic becomes a flycheck error, and how the checker
;; keeps flycheck current with a server that pushes when flycheck takes
;; one answer per check.  The last tests run flycheck for real, against
;; the fake server, with flycheck's own triggers switched off: every error
;; that appears or goes is the checker asking for a check on a publish.
;;
;; Flycheck is not part of Emacs.  The tests that need it run when
;; LTEX_PLUS_FLYCHECK_DIR names the directory holding flycheck.el
;; (test/run-tests.sh puts it on the load path) and report as skipped
;; otherwise, with the reason.  The conversions need no flycheck and
;; always run.

;;; Code:

(require 'ltex-plus-test-helper)
(require 'ltex-plus-fake-server)
(require 'flycheck nil t)

(defun ltex-plus-flycheck-test--need-flycheck ()
  "Skip the current test unless flycheck is loaded."
  (unless (featurep 'flycheck)
    (ert-skip "flycheck is not on the load path; set LTEX_PLUS_FLYCHECK_DIR")))

;;;; -- Conversion -------------------------------------------------------------

(ert-deftest ltex-plus-flycheck-test-severities-map-to-flycheck-levels ()
  "Error and warning keep their names; the rest, and no severity, are info."
  (should (eq 'error (lsp-ltex-plus--flycheck-level 1)))
  (should (eq 'warning (lsp-ltex-plus--flycheck-level 2)))
  (should (eq 'info (lsp-ltex-plus--flycheck-level 3)))
  (should (eq 'info (lsp-ltex-plus--flycheck-level 4)))
  (should (eq 'info (lsp-ltex-plus--flycheck-level nil))))

(ert-deftest ltex-plus-flycheck-test-line-and-column-are-one-based-and-absolute ()
  "Points become 1-based lines and columns, counted in the widened buffer.
Flycheck resolves them there; a narrowed buffer would otherwise put
every error a few lines off."
  (with-temp-buffer
    (insert "Hello teh world.\nSecond teh line.\n")
    (should (equal '(1 . 1) (lsp-ltex-plus--flycheck-line-column 1)))
    (should (equal '(1 . 7) (lsp-ltex-plus--flycheck-line-column 7)))
    (should (equal '(2 . 8) (lsp-ltex-plus--flycheck-line-column 25)))
    (should (equal '(3 . 1) (lsp-ltex-plus--flycheck-line-column (point-max))))
    (narrow-to-region 18 (point-max))
    (should (equal '(2 . 8) (lsp-ltex-plus--flycheck-line-column 25)))))

(ert-deftest ltex-plus-flycheck-test-an-error-spans-the-right-text ()
  "The flycheck error carries the server's range as an exact region.
Start and end line and column are what flycheck highlights exactly, in
every highlighting mode; the rule id is the error's id, which flycheck
shows after the message."
  (ltex-plus-flycheck-test--need-flycheck)
  (with-temp-buffer
    (insert "Hello teh world.\nSecond teh line.\n")
    (let* ((text "Hello teh world.\nSecond teh line.\n")
           (protocol (aref (ltex-plus-fake-diagnostics text) 1))
           (err (lsp-ltex-plus--flycheck-error protocol)))
      (should (= 2 (flycheck-error-line err)))
      (should (= 8 (flycheck-error-column err)))
      (should (= 2 (flycheck-error-end-line err)))
      (should (= 11 (flycheck-error-end-column err)))
      (should (eq 'warning (flycheck-error-level err)))
      (should (equal "MORFOLOGIK_RULE_EN_US" (flycheck-error-id err)))
      (should (string-match-p "spelling" (flycheck-error-message err)))
      (should (eq 'lsp-ltex-plus (flycheck-error-checker err)))
      (should (eq (current-buffer) (flycheck-error-buffer err)))
      (should-not (flycheck-error-filename err))
      (should (equal '(25 . 28) (flycheck-error-region-for-mode err 'symbols))))))

;;;; -- The checker ------------------------------------------------------------

(ert-deftest ltex-plus-flycheck-test-an-error-from-a-place-equals-one-computed-alone ()
  "The error built from a precomputed place is the one built the slow way."
  (ltex-plus-flycheck-test--need-flycheck)
  (with-temp-buffer
    (insert "Hello teh world.\nSecond teh line.\n")
    (setq lsp-ltex-plus--diagnostics
          (append (ltex-plus-fake-diagnostics "Hello teh world.\nSecond teh line.\n") nil))
    (pcase-dolist (`(,diagnostic . ,place) (lsp-ltex-plus--diagnostic-places))
      (let ((fast (lsp-ltex-plus--flycheck-error diagnostic nil place))
            (slow (lsp-ltex-plus--flycheck-error diagnostic)))
        (dolist (slot '(flycheck-error-line flycheck-error-column
                        flycheck-error-end-line flycheck-error-end-column
                        flycheck-error-level flycheck-error-id flycheck-error-message))
          (should (equal (funcall slot fast) (funcall slot slow))))))))

(ert-deftest ltex-plus-flycheck-test-the-checker-is-defined-for-the-mode-table ()
  "The checker is defined for every mode the package knows.
Its predicate keeps it out of a buffer the package is not checking, so
that listing it in `flycheck-checkers' cannot make it claim a buffer and
show nothing."
  (ltex-plus-flycheck-test--need-flycheck)
  (lsp-ltex-plus--flycheck-define)
  (should (flycheck-valid-checker-p 'lsp-ltex-plus))
  (should (flycheck-checker-supports-major-mode-p 'lsp-ltex-plus 'rst-mode))
  (should (flycheck-checker-supports-major-mode-p 'lsp-ltex-plus 'org-mode))
  (with-temp-buffer
    (setq major-mode 'rst-mode)
    (should-not (flycheck-may-use-checker 'lsp-ltex-plus))
    (setq lsp-ltex-plus--flycheck-attached t)
    (should (flycheck-may-use-checker 'lsp-ltex-plus))
    (should (= 2 (length (lsp-ltex-plus--flycheck-verify 'lsp-ltex-plus))))))

(ert-deftest ltex-plus-flycheck-test-a-check-answers-with-what-is-stored ()
  "Asked by flycheck, the start function finishes at once with the stored errors."
  (ltex-plus-flycheck-test--need-flycheck)
  (with-temp-buffer
    (insert "Hello teh world.\n")
    (setq lsp-ltex-plus--diagnostics
          (append (ltex-plus-fake-diagnostics "Hello teh world.\n") nil))
    (let ((reported :nothing))
      (lsp-ltex-plus--flycheck-start
       'lsp-ltex-plus
       (lambda (status errors) (setq reported (cons status errors))))
      (should (eq 'finished (car reported)))
      (should (= 1 (length (cdr reported))))
      (should (= 7 (flycheck-error-column (cadr reported)))))))

(ert-deftest ltex-plus-flycheck-test-a-refresh-waits-for-a-running-check ()
  "While another checker runs, the request queues once and fires when it ends.
`flycheck-buffer' does nothing during a running check; a publish that
arrived then would be lost until the next edit, and the last state the
server sent would not be the one shown."
  (with-temp-buffer
    (setq-local flycheck-mode t)
    (let ((running t) (checks 0))
      (cl-letf (((symbol-function 'flycheck-running-p) (lambda () running))
                ((symbol-function 'flycheck-buffer) (lambda () (cl-incf checks))))
        (lsp-ltex-plus--flycheck-refresh)
        (lsp-ltex-plus--flycheck-refresh)
        (should (= 0 checks))
        (should (memq #'lsp-ltex-plus--flycheck-recheck flycheck-after-syntax-check-hook))
        (setq running nil)
        (run-hooks 'flycheck-after-syntax-check-hook)
        (should (= 1 checks))
        (should-not (memq #'lsp-ltex-plus--flycheck-recheck
                          flycheck-after-syntax-check-hook))))))

(ert-deftest ltex-plus-flycheck-test-a-chained-checker-that-cannot-start-is-reported ()
  "A check flycheck cannot finish is reported, and does not unwind the caller.
Flycheck signals a plain error when a checker chained after this one
has no executable; the publish handler that asked for the check must
survive it, and the user must be told which buffer and why."
  (with-temp-buffer
    (setq-local flycheck-mode t)
    (let ((said nil))
      (cl-letf (((symbol-function 'flycheck-running-p) (lambda () nil))
                ((symbol-function 'flycheck-buffer)
                 (lambda () (error "Cannot find the executable of checker proselint")))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
        (lsp-ltex-plus--flycheck-refresh))
      (should (= 1 (length said)))
      (should (string-match-p "could not finish checking" (car said)))
      (should (string-match-p "proselint" (car said))))))

(ert-deftest ltex-plus-flycheck-test-attaching-selects-the-checker-and-detaching-restores ()
  "Attaching makes this the buffer's checker and turns flycheck on.
Detaching puts the previous selection back and leaves `flycheck-mode'
on, since the buffer may well have been using it before."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-test-with-project '(("note.rst" . "Text.\n"))
    (with-current-buffer (ltex-plus-test-visit (project-file "note.rst"))
      (rst-mode)
      (let ((inhibit-message t))
        (should-not flycheck-checker)
        (should-not flycheck-mode)
        (lsp-ltex-plus--flycheck-attach)
        (should flycheck-mode)
        (should lsp-ltex-plus--flycheck-attached)
        (should (eq 'lsp-ltex-plus flycheck-checker))
        (lsp-ltex-plus--flycheck-detach)
        (should flycheck-mode)
        (should-not lsp-ltex-plus--flycheck-attached)
        (should-not flycheck-checker)))))

(defun ltex-plus-flycheck-test--run-after-other (select-before)
  "Check that a checker selected in the buffer runs, then this one.
The other checker stands in for lsp-mode's `lsp'.  It is selected
before attaching when SELECT-BEFORE is non-nil, after it otherwise.
It stays selected, this checker is chained after it, and detaching
leaves it selected.  In a buffer the mode is not on in, the chain
must not run this checker.  A third checker chained after the other
before attaching runs in both buffers, and so does one put ahead of
this checker after attaching.  Removed after the other checker, it is
removed after this one; chained by the user after this one, it stays."
  (flycheck-define-generic-checker 'ltex-plus-flycheck-test-other
    "A checker standing in for lsp-mode's `lsp'."
    :start (lambda (_checker callback)
             (funcall callback 'finished
                      (list (flycheck-error-new-at
                             1 1 'error "other"
                             :checker 'ltex-plus-flycheck-test-other))))
    :modes '(rst-mode))
  (flycheck-define-generic-checker 'ltex-plus-flycheck-test-third
    "A checker the user chained after the other one, like `tex-chktex'."
    :start (lambda (_checker callback)
             (funcall callback 'finished
                      (list (flycheck-error-new-at
                             1 2 'warning "third"
                             :checker 'ltex-plus-flycheck-test-third))))
    :modes '(rst-mode))
  (flycheck-add-next-checker 'ltex-plus-flycheck-test-other
                             'ltex-plus-flycheck-test-third)
  (let ((flycheck-checkers (append flycheck-checkers
                                   '(ltex-plus-flycheck-test-other
                                     ltex-plus-flycheck-test-third)))
        (lsp-ltex-plus--flycheck-copied nil))
    (unwind-protect
        (ltex-plus-test-with-project '(("note.rst" . "Text.\n")
                                       ("other.rst" . "Text.\n"))
          (with-current-buffer (ltex-plus-test-visit (project-file "note.rst"))
            (rst-mode)
            (let ((inhibit-message t))
              (setq-local flycheck-check-syntax-automatically nil)
              (when select-before
                (setq flycheck-checker 'ltex-plus-flycheck-test-other))
              (lsp-ltex-plus--flycheck-attach)
              (setq lsp-ltex-plus--diagnostics
                    (append (ltex-plus-fake-diagnostics "Text teh.\n") nil))
              (unless select-before
                (setq flycheck-checker 'ltex-plus-flycheck-test-other))
              (flycheck-buffer)
              (should (eq 'ltex-plus-flycheck-test-other flycheck-checker))
              (should (equal '(lsp-ltex-plus
                               ltex-plus-flycheck-test-other
                               ltex-plus-flycheck-test-third)
                             (sort (mapcar #'flycheck-error-checker
                                           flycheck-current-errors)
                                   #'string<)))
              ;; `flycheck-add-next-checker' puts a checker at the front:
              ;; the next check must move this one back ahead of it.
              (flycheck-add-next-checker 'ltex-plus-flycheck-test-other
                                         'ltex-plus-flycheck-test-third)
              (flycheck-buffer)
              (should (equal '(lsp-ltex-plus ltex-plus-flycheck-test-third)
                             (flycheck-checker-get 'ltex-plus-flycheck-test-other
                                                   'next-checkers)))
              (should (equal '(lsp-ltex-plus
                               ltex-plus-flycheck-test-other
                               ltex-plus-flycheck-test-third)
                             (sort (mapcar #'flycheck-error-checker
                                           flycheck-current-errors)
                                   #'string<)))
              ;; Removed after the other checker: removed after this one.
              (flycheck-remove-next-checker 'ltex-plus-flycheck-test-other
                                            'ltex-plus-flycheck-test-third)
              (flycheck-buffer)
              (should-not (flycheck-checker-get 'lsp-ltex-plus 'next-checkers))
              (should (equal '(lsp-ltex-plus ltex-plus-flycheck-test-other)
                             (sort (mapcar #'flycheck-error-checker
                                           flycheck-current-errors)
                                   #'string<)))
              ;; A checker the user chains after this one stays.
              (flycheck-add-next-checker 'lsp-ltex-plus 'ltex-plus-flycheck-test-third)
              (lsp-ltex-plus--flycheck-reselect)
              (should (equal '(ltex-plus-flycheck-test-third)
                             (flycheck-checker-get 'lsp-ltex-plus 'next-checkers)))
              (flycheck-remove-next-checker 'lsp-ltex-plus 'ltex-plus-flycheck-test-third)
              (flycheck-add-next-checker 'ltex-plus-flycheck-test-other
                                         'ltex-plus-flycheck-test-third t)
              (lsp-ltex-plus--flycheck-detach)
              (should (eq 'ltex-plus-flycheck-test-other flycheck-checker))
              (should-not (memq #'lsp-ltex-plus--flycheck-reselect
                                flycheck-before-syntax-check-hook))))
          (with-current-buffer (ltex-plus-test-visit (project-file "other.rst"))
            (rst-mode)
            (setq-local flycheck-check-syntax-automatically nil)
            (setq flycheck-checker 'ltex-plus-flycheck-test-other)
            (let ((inhibit-message t))
              (flycheck-mode 1)
              (flycheck-buffer))
            (should (equal '(ltex-plus-flycheck-test-other
                             ltex-plus-flycheck-test-third)
                           (sort (mapcar #'flycheck-error-checker
                                         flycheck-current-errors)
                                 #'string<)))))
      (flycheck-remove-next-checker 'ltex-plus-flycheck-test-other 'lsp-ltex-plus)
      (flycheck-remove-next-checker 'ltex-plus-flycheck-test-other
                                    'ltex-plus-flycheck-test-third)
      (flycheck-remove-next-checker 'lsp-ltex-plus 'ltex-plus-flycheck-test-third))))

(ert-deftest ltex-plus-flycheck-test-a-checker-selected-before-runs-first ()
  "A checker selected before attaching stays selected; this one runs after it.
lsp-mode sets `flycheck-checker' to `lsp' when it turns on in the
buffer; when that happens first, attaching must not hide its errors."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--run-after-other t))

(ert-deftest ltex-plus-flycheck-test-a-checker-selected-later-runs-first ()
  "A checker selected after attaching stays selected; this one runs after it.
When lsp-mode turns on in the buffer after this package attached,
flycheck would otherwise run only `lsp'."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--run-after-other nil))

(ert-deftest ltex-plus-flycheck-test-the-copied-checkers-follow-the-source ()
  "The checkers after this one follow the selected checker's list.
Entries are copied in their order; a level is tested against the errors
found before this checker, and the entry copied without it or left out;
one removed from the source is removed here; one the user chained
after this checker stays as the user wrote it.  Another buffer's
selected checker replaces the copy with its own list.  The checker's
start function makes the copy, for the buffer it runs in."
  (ltex-plus-flycheck-test--need-flycheck)
  (unless (flycheck-valid-checker-p 'lsp-ltex-plus)
    (lsp-ltex-plus--flycheck-define))
  (flycheck-define-generic-checker 'ltex-plus-flycheck-test-source
    "A checker standing in for lsp-mode's `lsp'."
    :start (lambda (_checker callback) (funcall callback 'finished nil))
    :modes '(rst-mode))
  (flycheck-define-generic-checker 'ltex-plus-flycheck-test-second
    "A checker selected in another buffer."
    :start (lambda (_checker callback) (funcall callback 'finished nil))
    :modes '(rst-mode))
  (let ((lsp-ltex-plus--flycheck-copied nil)
        (saved (flycheck-checker-get 'lsp-ltex-plus 'next-checkers)))
    (cl-flet ((set-next (checker entries)
                (dolist (entry (flycheck-checker-get checker 'next-checkers))
                  (flycheck-remove-next-checker checker entry))
                (dolist (entry entries)
                  (flycheck-add-next-checker checker entry t)))
              (ours () (flycheck-checker-get 'lsp-ltex-plus 'next-checkers)))
      (unwind-protect
          (progn
            (set-next 'lsp-ltex-plus '(tex-lacheck))
            (set-next 'ltex-plus-flycheck-test-source
                      '(lsp-ltex-plus tex-chktex proselint))
            (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-source)
            (should (equal '(tex-lacheck tex-chktex proselint) (ours)))
            ;; A new order and a new level.
            (set-next 'ltex-plus-flycheck-test-source
                      '(lsp-ltex-plus proselint (warning . tex-chktex)))
            (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-source)
            (should (equal '(tex-lacheck proselint tex-chktex) (ours)))
            ;; A removal, and the user's own entry left as it is.
            (set-next 'ltex-plus-flycheck-test-source
                      '(lsp-ltex-plus (error . tex-lacheck) (warning . tex-chktex)))
            (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-source)
            (should (equal '(tex-lacheck tex-chktex) (ours)))
            ;; An error found before this checker fails the level; this
            ;; checker's own errors are not reported yet.
            (with-temp-buffer
              (setq flycheck-current-errors
                    (list (flycheck-error-new-at 1 1 'error "texlab"
                                                 :checker 'ltex-plus-flycheck-test-source)))
              (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-source)
              (should (equal '(tex-lacheck) (ours))))
            ;; Another buffer's selected checker: its list replaces the copy.
            (set-next 'ltex-plus-flycheck-test-second '(proselint))
            (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-second)
            (should (equal '(tex-lacheck proselint) (ours)))
            (lsp-ltex-plus--flycheck-copy-next 'ltex-plus-flycheck-test-source)
            (should (equal '(tex-lacheck tex-chktex) (ours)))
            ;; The checker's start function copies the list of the
            ;; buffer's selected checker, and nothing when it is selected
            ;; itself: flycheck reads the list inside that call.
            (with-temp-buffer
              (setq flycheck-checker 'ltex-plus-flycheck-test-second)
              (lsp-ltex-plus--flycheck-start 'lsp-ltex-plus #'ignore)
              (should (equal '(tex-lacheck proselint) (ours)))
              (setq flycheck-checker 'lsp-ltex-plus)
              (lsp-ltex-plus--flycheck-start 'lsp-ltex-plus #'ignore)
              (should (equal '(tex-lacheck) (ours)))))
        (set-next 'lsp-ltex-plus saved)
        (set-next 'ltex-plus-flycheck-test-source nil)
        (set-next 'ltex-plus-flycheck-test-second nil)))))

;;;; -- Against the fake, through flycheck itself ---------------------------------

(defmacro ltex-plus-flycheck-test--with-checked-file (var contents &rest body)
  "Run BODY with VAR bound to a buffer of CONTENTS checked on the fake under flycheck.
Flycheck's own triggers are switched off in the buffer, so a check can
only come from the checker asking for one."
  (declare (indent 2) (debug (symbolp form body)))
  `(ltex-plus-fake-with-connection
     (ltex-plus-test-with-project (list (cons "note.rst" ,contents))
       (let ((,var (ltex-plus-test-visit (project-file "note.rst")))
             (lsp-ltex-plus-diagnostics-provider 'flycheck)
             (lsp-ltex-plus-idle-delay 0.1)
             (inhibit-message t))
         (with-current-buffer ,var
           (rst-mode)
           (setq-local flycheck-check-syntax-automatically nil)
           (lsp-ltex-plus-mode 1))
         ,@body))))

(defun ltex-plus-flycheck-test--errors (buffer)
  "Return the flycheck errors currently shown in BUFFER."
  (buffer-local-value 'flycheck-current-errors buffer))

(ert-deftest ltex-plus-flycheck-test-the-server-s-diagnostics-are-shown ()
  "What the server publishes ends up as flycheck errors, and overlays, in the buffer."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--with-checked-file buffer "Hello teh world.\n"
    (with-current-buffer buffer
      (should flycheck-mode)
      (should (eq 'flycheck lsp-ltex-plus--attached-provider))
      (should (eq 'lsp-ltex-plus flycheck-checker)))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-flycheck-test--errors buffer)))
    (let ((shown (ltex-plus-flycheck-test--errors buffer)))
      (should (= 1 (length shown)))
      (should (= 1 (flycheck-error-line (car shown))))
      (should (= 7 (flycheck-error-column (car shown))))
      (should (= 10 (flycheck-error-end-column (car shown))))
      (should (eq 'warning (flycheck-error-level (car shown)))))
    (with-current-buffer buffer
      (let ((overlays (flycheck-overlays-in (point-min) (point-max))))
        (should (= 1 (length overlays)))
        (should (= 7 (overlay-start (car overlays))))
        (should (= 10 (overlay-end (car overlays))))))))

(ert-deftest ltex-plus-flycheck-test-an-edit-updates-the-errors-without-flycheck-asking ()
  "Fixing the text clears the error once the server re-publishes.
Flycheck's triggers are off; the check that clears it is the one the
checker asks for on the publish."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--with-checked-file buffer "Hello teh world.\n"
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-flycheck-test--errors buffer)))
    (with-current-buffer buffer
      (goto-char 7)
      (delete-char 3)
      (insert "the"))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didChange)))
    (ltex-plus-fake-wait-for (lambda () (null (ltex-plus-flycheck-test--errors buffer))))
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert "And teh end.\n"))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-flycheck-test--errors buffer)))
    (should (= 1 (length (ltex-plus-flycheck-test--errors buffer))))
    (should (= 2 (flycheck-error-line (car (ltex-plus-flycheck-test--errors buffer)))))))

(ert-deftest ltex-plus-flycheck-test-a-later-publish-replaces-the-earlier-one ()
  "A new publish replaces what was shown; an empty one clears it.
The text is not edited here, so nothing but the check asked for on the
publish can take the errors away."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--with-checked-file buffer "teh one and teh two.\n"
    (ltex-plus-fake-wait-for
     (lambda () (= 2 (length (ltex-plus-flycheck-test--errors buffer)))))
    (let ((uri (lsp-ltex-plus--buffer-uri buffer))
          (one (aref (ltex-plus-fake-diagnostics "teh one and teh two.\n") 0)))
      (ltex-plus-fake-publish uri (vector one))
      (ltex-plus-fake-wait-for
       (lambda () (= 1 (length (ltex-plus-flycheck-test--errors buffer)))))
      (ltex-plus-fake-publish uri [])
      (ltex-plus-fake-wait-for
       (lambda () (null (ltex-plus-flycheck-test--errors buffer)))))))

(ert-deftest ltex-plus-flycheck-test-disabling-clears-and-lets-go-of-the-buffer ()
  "Turning the mode off takes the errors away and gives flycheck the buffer back."
  (ltex-plus-flycheck-test--need-flycheck)
  (ltex-plus-flycheck-test--with-checked-file buffer "Hello teh world.\n"
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-flycheck-test--errors buffer)))
    (with-current-buffer buffer
      (lsp-ltex-plus-mode -1)
      (should-not (ltex-plus-flycheck-test--errors buffer))
      (should-not (flycheck-overlays-in (point-min) (point-max)))
      (should-not flycheck-checker)
      (should-not lsp-ltex-plus--flycheck-attached)
      (should flycheck-mode))))

(provide 'ltex-plus-flycheck-test)
;;; ltex-plus-flycheck-test.el ends here
