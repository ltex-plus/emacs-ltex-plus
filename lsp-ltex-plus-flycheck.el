;;; lsp-ltex-plus-flycheck.el --- Showing the server's diagnostics through flycheck -*- lexical-binding: t; -*-

;; Author: Andrea Alberti <a.alberti82@gmail.com>
;; Maintainer: Andrea Alberti <a.alberti82@gmail.com>
;; Keywords: lsp, grammar, spelling, convenience
;; URL: https://github.com/ltex-plus/emacs-ltex-plus

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:
;;
;; A flycheck checker fed by the diagnostics the connection layer stores,
;; for those who run flycheck rather than flymake.  Flycheck is optional:
;; this file loads without it, and the checker is defined when the first
;; buffer is attached to it.  Flymake stays the default front-end; the
;; choice is `lsp-ltex-plus-diagnostics-provider'.
;;
;; Flycheck's model is pull, like flymake's, but it takes one answer per
;; check: the callback a checker is handed is good for exactly one
;; `finished', and anything reported through it afterwards is dropped.
;; So the checker's start function answers at once with what the server
;; last published, and every later publish asks flycheck to check the
;; buffer again (`flycheck-buffer'), which brings it straight back to the
;; start function.  A check is asked for, never a report pushed: that is
;; the invariant of this file.
;;
;; Flycheck runs one checker per buffer, chosen from `flycheck-checkers'
;; or set as `flycheck-checker', and then the checkers chained after it
;; with `flycheck-add-next-checker'.  Attaching sets the buffer's
;; `flycheck-checker' to this one and puts the old value back on
;; detaching.  If another checker is already selected, as lsp-mode
;; selects `lsp' when it turns on in the buffer, that one stays selected
;; and this one is chained after it.  The same is done before every
;; check, for a checker selected after attaching.  A chain is global;
;; the checker's predicate keeps it out of buffers the mode is not on in.

;;; Code:

(require 'lsp-ltex-plus-bootstrap)
(require 'lsp-ltex-plus-settings)
(require 'lsp-ltex-plus-conn)

;; Flycheck is loaded only when a buffer is attached to it; until then
;; these are the names the byte-compiler needs to know.
(defvar flycheck-mode)
(defvar flycheck-checker)
(defvar flycheck-checkers)
(defvar flycheck-after-syntax-check-hook)
(defvar flycheck-before-syntax-check-hook)
(declare-function flycheck-mode "ext:flycheck")
(declare-function flycheck-buffer "ext:flycheck")
(declare-function flycheck-running-p "ext:flycheck")
(declare-function flycheck-add-mode "ext:flycheck")
(declare-function flycheck-add-next-checker "ext:flycheck")
(declare-function flycheck-remove-next-checker "ext:flycheck")
(declare-function flycheck-checker-get "ext:flycheck")
(declare-function flycheck-has-max-current-errors-p "ext:flycheck")
(declare-function flycheck-valid-checker-p "ext:flycheck")
(declare-function flycheck-checker-supports-major-mode-p "ext:flycheck")
(declare-function flycheck-define-generic-checker "ext:flycheck")
(declare-function flycheck-error-new-at "ext:flycheck")
(declare-function flycheck-verification-result-new "ext:flycheck")

(defvar-local lsp-ltex-plus--flycheck-attached nil
  "Non-nil while this buffer shows the server's diagnostics through flycheck.
The checker's predicate, so that it is never chosen for a buffer this
package is not checking, whatever `flycheck-checkers' says.")

(defvar lsp-ltex-plus--flycheck-copied nil
  "The checkers this package last copied after `lsp-ltex-plus'.
Replaced before every check by the list of that buffer's selected
checker.  A checker in `lsp-ltex-plus''s list that is not here was
chained there by the user, and is never touched.")

(defvar-local lsp-ltex-plus--flycheck-previous-checker nil
  "The buffer's `flycheck-checker' before this package set it.
Put back when the buffer is detached, unless the user changed the
selection in between.")

;;;; -- Conversion -------------------------------------------------------------

(defun lsp-ltex-plus--flycheck-level (severity)
  "Return the flycheck level for the protocol's diagnostic SEVERITY.
Errors and warnings map to their own; information and hints, and a
diagnostic that gives no severity, are `info'."
  (pcase severity
    (1 'error)
    (2 'warning)
    (_ 'info)))

(defun lsp-ltex-plus--flycheck-line-column (point)
  "Return (LINE . COLUMN) for POINT in the current buffer, both 1-based.
Counted in the widened buffer, which is where flycheck resolves them."
  (save-restriction
    (widen)
    (save-excursion
      (goto-char point)
      (cons (line-number-at-pos)
            (1+ (- point (line-beginning-position)))))))

(defun lsp-ltex-plus--flycheck-column (point)
  "Return the 1-based column of POINT in the current buffer, in characters."
  (save-excursion
    (goto-char point)
    (1+ (- point (line-beginning-position)))))

(defun lsp-ltex-plus--flycheck-error (diagnostic &optional buffer place)
  "Return the flycheck error for the protocol DIAGNOSTIC in BUFFER.
BUFFER defaults to the current buffer.  PLACE is (BEG END BEG-LINE
END-LINE), where DIAGNOSTIC is, when the caller has it from the
function `lsp-ltex-plus--diagnostic-places'; otherwise it is computed
for this one diagnostic.  The range is carried as a start and an end line and
column, which flycheck highlights exactly; the rule id goes in the
error's own id field, where flycheck shows it after the message."
  (let ((buffer (or buffer (current-buffer))))
    (with-current-buffer buffer
      (pcase-let* ((`(,beg ,end ,line ,end-line)
                    (or place
                        (pcase-let ((`(,beg . ,end) (lsp-ltex-plus--diagnostic-region diagnostic buffer)))
                          (list beg end
                                (car (lsp-ltex-plus--flycheck-line-column beg))
                                (car (lsp-ltex-plus--flycheck-line-column end))))))
                   (column (lsp-ltex-plus--flycheck-column beg))
                   (end-column (lsp-ltex-plus--flycheck-column end))
                   (code (plist-get diagnostic :code)))
        (flycheck-error-new-at line column
                               (lsp-ltex-plus--flycheck-level (plist-get diagnostic :severity))
                               (plist-get diagnostic :message)
                               :end-line end-line
                               :end-column end-column
                               :id (and code (format "%s" code))
                               :checker 'lsp-ltex-plus
                               :buffer buffer
                               :filename (buffer-file-name buffer))))))

;;;; -- The checker ------------------------------------------------------------

(defun lsp-ltex-plus--flycheck-start (_checker callback)
  "Answer CALLBACK at once with the current buffer's stored diagnostics.
The `:start' function of the checker.  There is nothing to wait for:
the server pushes, the connection layer stores, and a check is the
moment flycheck reads what is stored.

First it rebuilds this checker's list of next checkers from the
buffer's selected checker (see `lsp-ltex-plus--flycheck-copy-next').
Flycheck reads that list inside the call to CALLBACK, so no check in
another buffer can change it in between."
  (lsp-ltex-plus--flycheck-copy-next
   (and flycheck-checker
        (not (eq flycheck-checker 'lsp-ltex-plus))
        (flycheck-valid-checker-p flycheck-checker)
        flycheck-checker))
  (funcall callback 'finished
           (mapcar (pcase-lambda (`(,diagnostic . ,place))
                     (lsp-ltex-plus--flycheck-error diagnostic nil place))
                   (lsp-ltex-plus--diagnostic-places))))

(defun lsp-ltex-plus--flycheck-verify (_checker)
  "Describe the checker's state in this buffer for `flycheck-verify-setup'."
  (let ((running (lsp-ltex-plus--live-connection)))
    (list (flycheck-verification-result-new
           :label "lsp-ltex-plus-mode"
           :message (if lsp-ltex-plus--flycheck-attached
                        "checking this buffer"
                      "not checking this buffer")
           :face (if lsp-ltex-plus--flycheck-attached 'success '(bold warning)))
          (flycheck-verification-result-new
           :label "ltex-ls-plus"
           :message (if running "running" "not running")
           :face (if running 'success '(bold warning))))))

(defun lsp-ltex-plus--flycheck-define ()
  "Define the `lsp-ltex-plus' checker.  Flycheck must be loaded.
Called when the first buffer is attached rather than when flycheck
loads: a package that acts on another's loading is configuration, and
until a buffer is attached there is nothing for the checker to do."
  (flycheck-define-generic-checker 'lsp-ltex-plus
    "Grammar and spell checking by LTeX+ (ltex-ls-plus).

Reports the diagnostics the running `lsp-ltex-plus-mode' holds for the
buffer; the server is asked nothing.  Chosen automatically in every
buffer the mode is turned on in while
`lsp-ltex-plus-diagnostics-provider' is `flycheck'."
    :start #'lsp-ltex-plus--flycheck-start
    :verify #'lsp-ltex-plus--flycheck-verify
    :predicate (lambda () lsp-ltex-plus--flycheck-attached)
    :modes (mapcar #'car lsp-ltex-plus-major-modes)))

;;;; -- Asking for a check -----------------------------------------------------

(defun lsp-ltex-plus--flycheck-recheck ()
  "Check the buffer once the running check has finished, then step aside.
One-shot, on `flycheck-after-syntax-check-hook'."
  (remove-hook 'flycheck-after-syntax-check-hook #'lsp-ltex-plus--flycheck-recheck t)
  (lsp-ltex-plus--flycheck-refresh))

(defun lsp-ltex-plus--flycheck-check-now ()
  "Run `flycheck-buffer' in the current buffer, reporting what it cannot finish.
One thing can come out of `flycheck-buffer' here as a signal: a checker
chained after this one that cannot be started, typically because its
executable has gone.  Flycheck raises that as a plain `error' -- it
defines no condition of its own -- after recording the failed check
itself, and by then this checker's errors are already on show.
Flycheck's own automatic checks turn that error into a message; so
does this, naming the buffer."
  (condition-case err
      (flycheck-buffer)
    (error
     (lsp-ltex-plus--log "flycheck-buffer failed in %s: %s"
                         (buffer-name) (error-message-string err))
     (message "[lsp-ltex-plus] flycheck could not finish checking %s: %s"
              (buffer-name) (error-message-string err)))))

(defun lsp-ltex-plus--flycheck-refresh ()
  "Ask flycheck to check the current buffer again, now or when it is free.
`flycheck-buffer' does nothing while a check is running -- another
checker chained after this one may be -- so then the request waits on
`flycheck-after-syntax-check-hook' and is made once, when that check
finishes."
  (when (bound-and-true-p flycheck-mode)
    (if (flycheck-running-p)
        (add-hook 'flycheck-after-syntax-check-hook #'lsp-ltex-plus--flycheck-recheck nil t)
      (lsp-ltex-plus--flycheck-check-now))))

(defun lsp-ltex-plus--flycheck-report (buffer)
  "Have flycheck read BUFFER's stored diagnostics, if it shows them.
On `lsp-ltex-plus--diagnostics-functions'.  Nothing happens for a buffer
that is not attached to flycheck, or where flycheck is off."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when lsp-ltex-plus--flycheck-attached
        (lsp-ltex-plus--flycheck-refresh)))))

;;;; -- Attaching and detaching ------------------------------------------------

(defun lsp-ltex-plus--flycheck-next-symbol (entry)
  "Return the checker named by ENTRY of a list of next checkers.
ENTRY is a checker or (LEVEL . CHECKER)."
  (if (consp entry) (cdr entry) entry))

(defun lsp-ltex-plus--flycheck-copy-next (other)
  "Make this checker's list of next checkers a copy of OTHER's.
Called by the checker's start function with the buffer's selected
checker as OTHER, or nil when this checker is the one selected.  The
list becomes the entries the user chained after this checker,
followed by OTHER's entries, if any, in their order, without this
checker and without the checkers the user chained.  An entry's level is
tested here, against the errors found so far, which are those of the
checkers before this one: an entry that passes is copied without its
level, one that fails is left out.  Tested after this checker, the
level would count this checker's errors too.  What an earlier check
copied from another checker's list is replaced.  The names copied are
kept in `lsp-ltex-plus--flycheck-copied'."
  (let* ((name-of #'lsp-ltex-plus--flycheck-next-symbol)
         (mine (flycheck-checker-get 'lsp-ltex-plus 'next-checkers))
         (users (seq-remove (lambda (entry)
                              (memq (funcall name-of entry)
                                    lsp-ltex-plus--flycheck-copied))
                            mine))
         (user-names (mapcar name-of users))
         (copies (seq-remove (lambda (entry)
                               (let ((name (funcall name-of entry)))
                                 (or (eq name 'lsp-ltex-plus)
                                     (memq name user-names))))
                             (and other (flycheck-checker-get other 'next-checkers))))
         ;; A level is tested now, while the errors are OTHER's alone:
         ;; once this checker reports, its own would count too.
         (copies (delq nil (mapcar (lambda (entry)
                                     (cond
                                      ((not (consp entry)) entry)
                                      ((or (eq (car entry) t)
                                           (flycheck-has-max-current-errors-p (car entry)))
                                       (cdr entry))))
                                   copies)))
         (wanted (append users copies)))
    (setq lsp-ltex-plus--flycheck-copied (mapcar name-of copies))
    (unless (equal wanted mine)
      (lsp-ltex-plus--log "flycheck checkers after lsp-ltex-plus, copied from %s: %S"
                          other wanted)
      (dolist (entry mine)
        (flycheck-remove-next-checker 'lsp-ltex-plus entry))
      (dolist (entry wanted)
        (flycheck-add-next-checker 'lsp-ltex-plus entry t)))))

(defun lsp-ltex-plus--flycheck-chain-after (other)
  "Chain this checker after OTHER, and OTHER's next checkers after this one.
Flycheck runs only the first checker in a list of next checkers that
can run here.  This checker goes first in OTHER's list, and is moved
back to the front if something put another checker ahead of it, so it
runs after OTHER.  The checkers in OTHER's list are copied to this
checker's list when it runs (`lsp-ltex-plus--flycheck-copy-next'), so
they run after this one.  OTHER keeps them too: where the mode is off, the
predicate stops this checker, and flycheck goes on to them from OTHER's
list.  Flycheck runs a next checker only if it is listed in
`flycheck-checkers', so this checker is added there too.  Lists of next
checkers and `flycheck-checkers' are global, not kept per buffer."
  (unless (memq 'lsp-ltex-plus flycheck-checkers)
    (setq flycheck-checkers (append flycheck-checkers '(lsp-ltex-plus))))
  (let ((nexts (flycheck-checker-get other 'next-checkers)))
    (unless (eq 'lsp-ltex-plus (lsp-ltex-plus--flycheck-next-symbol (car nexts)))
      (lsp-ltex-plus--log "chaining the flycheck checker lsp-ltex-plus first after %s" other)
      ;; Moves an entry already in the list, with its level, to the front.
      (flycheck-add-next-checker
       other
       (or (seq-find (lambda (entry)
                       (eq 'lsp-ltex-plus (lsp-ltex-plus--flycheck-next-symbol entry)))
                     nexts)
           'lsp-ltex-plus)))))

(defun lsp-ltex-plus--flycheck-select ()
  "Make flycheck run this checker in the current buffer.
If another checker is selected, as lsp-mode selects `lsp' when it turns
on in the buffer, it stays selected and this checker is chained after
it.  Otherwise this checker is selected, and what was selected before
is kept to be put back on detaching."
  (let ((other flycheck-checker))
    (cond
     ((eq other 'lsp-ltex-plus))
     ((and other (flycheck-valid-checker-p other))
      (lsp-ltex-plus--flycheck-chain-after other))
     (t
      (setq lsp-ltex-plus--flycheck-previous-checker other)
      (setq flycheck-checker 'lsp-ltex-plus)))))

(defun lsp-ltex-plus--flycheck-reselect ()
  "Make flycheck run this checker again if the selection changed.
On `flycheck-before-syntax-check-hook' in an attached buffer; flycheck
runs that hook before it reads `flycheck-checker'.  A checker selected
since attaching gets this one chained after it."
  (when lsp-ltex-plus--flycheck-attached
    (lsp-ltex-plus--flycheck-select)))

(defun lsp-ltex-plus--flycheck-available-p ()
  "Return non-nil if flycheck is installed, loading it if need be."
  (require 'flycheck nil t))

(defun lsp-ltex-plus--flycheck-attach ()
  "Make the current buffer show the server's diagnostics through flycheck.
Defines the checker if this is the first buffer, selects it for the
buffer or chains it after the checker already selected (see
`lsp-ltex-plus--flycheck-select'), does the same before every check,
teaches it the major mode if it has not met it, and turns
`flycheck-mode' on if it is not already.
Flycheck must be installed; see
`lsp-ltex-plus--flycheck-available-p'."
  (require 'flycheck)
  (unless (flycheck-valid-checker-p 'lsp-ltex-plus)
    (lsp-ltex-plus--flycheck-define))
  (unless (flycheck-checker-supports-major-mode-p 'lsp-ltex-plus)
    (flycheck-add-mode 'lsp-ltex-plus major-mode))
  (setq lsp-ltex-plus--flycheck-attached t)
  (lsp-ltex-plus--flycheck-select)
  (add-hook 'flycheck-before-syntax-check-hook #'lsp-ltex-plus--flycheck-reselect nil t)
  (if flycheck-mode
      ;; Whatever the previous checker showed goes; this one has nothing
      ;; to show yet, and will ask again when the server publishes.
      (lsp-ltex-plus--flycheck-refresh)
    (flycheck-mode 1)))

(defun lsp-ltex-plus--flycheck-detach ()
  "Stop showing the server's diagnostics in the current buffer.
Puts back the checker selected before, if attaching replaced it, and
has flycheck check again, which takes this checker's errors away.
`flycheck-mode' is left as it is, for the same reason flymake is."
  (when lsp-ltex-plus--flycheck-attached
    (setq lsp-ltex-plus--flycheck-attached nil)
    (remove-hook 'flycheck-before-syntax-check-hook #'lsp-ltex-plus--flycheck-reselect t)
    (when (eq flycheck-checker 'lsp-ltex-plus)
      (setq flycheck-checker lsp-ltex-plus--flycheck-previous-checker))
    (setq lsp-ltex-plus--flycheck-previous-checker nil)
    (lsp-ltex-plus--flycheck-refresh)))

(add-hook 'lsp-ltex-plus--diagnostics-functions #'lsp-ltex-plus--flycheck-report)

(provide 'lsp-ltex-plus-flycheck)
;;; lsp-ltex-plus-flycheck.el ends here
