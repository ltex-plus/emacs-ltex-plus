;;; lsp-ltex-plus.el --- Grammar and spell checking for LaTeX, Markdown, Org and more -*- lexical-binding: t; -*-

;; Author: Andrea Alberti <a.alberti82@gmail.com>
;; Maintainer: Andrea Alberti <a.alberti82@gmail.com>
;; Assisted-by: Claude:claude-opus-4-7
;; Version: 1.5.1
;; Package-Requires: ((emacs "29.1"))
;; Keywords: lsp, grammar, spelling, convenience
;; URL: https://github.com/ltex-plus/emacs-ltex-plus

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:
;;
;; `lsp-ltex-plus' is an Emacs client for LTeX+, a LanguageTool-based
;; grammar, spell, and style checker.  It brings professional-grade writing
;; feedback into Emacs for:
;;
;;   * Markup and writing languages — LaTeX, Markdown, Org, RestructuredText,
;;     HTML, BibTeX, AsciiDoc, Typst, Quarto, Magit commit messages, plain
;;     text, and many others (checked by default).
;;   * Comments and string literals in 30+ programming languages — Python,
;;     C/C++, Rust, Java, JavaScript/TypeScript, Go, Ruby, … (opt-in via
;;     `lsp-ltex-plus-check-programming-languages').
;;
;; Highlights:
;;
;;   * Self-contained -- speaks the Language Server Protocol over the
;;     `jsonrpc' library bundled with Emacs and reports through flymake,
;;     so it runs beside any other language server without configuration.
;;   * Offline by default — the local `ltex-ls-plus' binary checks documents
;;     entirely on your machine, no network involved.  An optional remote
;;     LanguageTool server (with optional LanguageTool Premium credentials)
;;     is supported for users who want it.
;;   * Multilingual — every external setting is keyed by language code
;;     (`:en-US', `:de-DE', `:fr', …), so dictionaries, disabled rules,
;;     enabled rules, and hidden false-positives are tracked per language.
;;   * Persistent state — words you "add to dictionary", rules you disable,
;;     and false positives you hide are saved as plist files under
;;     `user-emacs-directory' and survive Emacs restarts.  User-level
;;     `:custom' entries seed the defaults and remain pristine (never
;;     mutated by the package at runtime).
;;   * Lazy loading — split into a tiny bootstrap file loaded at Emacs
;;     startup and a full client loaded only on first use, so installing
;;     the package costs essentially no startup time.
;;   * Simple setup — one call to `lsp-ltex-plus-enable-for-modes' from
;;     the `:init' block of `use-package' activates the client across
;;     every supported major mode.  Narrow the set with the `:restrict-to'
;;     or `:exclude' keywords, or add your own modes with `:extend-to',
;;     without editing `lsp-ltex-plus-major-modes'.  All settings are
;;     defcustoms under the `lsp-ltex-plus-' prefix, configurable via
;;     `:custom' or `M-x customize-group RET lsp-ltex-plus RET'.
;;
;; Minimal setup with `use-package':
;;
;;   (use-package lsp-ltex-plus
;;     :init (lsp-ltex-plus-enable-for-modes))
;;
;; See the README at URL `https://github.com/ltex-plus/emacs-ltex-plus' for
;; full configuration, multi-language setup, performance tuning, and a
;; comparison with the older `lsp-ltex' package.
;;
;; External dependencies:
;;
;;   - `ltex-ls-plus' binary on `exec-path'.
;;   - Java runtime — platform-specific `ltex-ls-plus' releases include a
;;     bundled JRE; otherwise Java 21 or later must be installed.
;;   - Optional: LanguageTool.org account for premium rules.

;;; Code:

(require 'seq)
(require 'cl-lib)
(require 'lsp-ltex-plus-bootstrap)
(require 'lsp-ltex-plus-settings)
(require 'lsp-ltex-plus-conn)
(require 'lsp-ltex-plus-diag)
(require 'lsp-ltex-plus-flycheck)
(require 'lsp-ltex-plus-actions)
(require 'lsp-ltex-plus-comint)

;;;; -- Setup and reload -------------------------------------------------------

(defun lsp-ltex-plus--setup ()
  "Load the persisted lists and apply the debug defaults.
Run once when the package loads and again by `lsp-ltex-plus-reload-settings',
so it must stay idempotent: nothing here accumulates."
  (unless lsp-ltex-plus--start-time
    (setq lsp-ltex-plus--start-time (current-time)))
  (lsp-ltex-plus--log "Loading settings...")
  ;; TODO(2027-05): Remove this migration block (see
  ;; `lsp-ltex-plus--migrate-extensionless-file').
  (dolist (pair `((,lsp-ltex-plus-dictionary-file
                   . ,(locate-user-emacs-file "lsp-ltex-plus/stored-dictionary.eld"))
                  (,lsp-ltex-plus-enabled-rules-file
                   . ,(locate-user-emacs-file "lsp-ltex-plus/enabled-rules.eld"))
                  (,lsp-ltex-plus-disabled-rules-file
                   . ,(locate-user-emacs-file "lsp-ltex-plus/disabled-rules.eld"))
                  (,lsp-ltex-plus-hidden-false-positives-file
                   . ,(locate-user-emacs-file "lsp-ltex-plus/hidden-false-positives.eld"))))
    (lsp-ltex-plus--migrate-extensionless-file (car pair) (cdr pair)))
  (lsp-ltex-plus--load-external-settings)
  (lsp-ltex-plus--log "Settings loaded."))

;;;###autoload
(defun lsp-ltex-plus-reload-settings ()
  "Apply changes to any `lsp-ltex-plus-*\=' setting, without restarting Emacs.

Everything the client reads is refreshed in one go:

  1. The four word-list files under the `lsp-ltex-plus/\=' subdirectory of
     `user-emacs-directory\=' are re-read and their merged views rebuilt,
     and the cache of project settings files is dropped (see the
     `lsp-ltex-plus-*-project-file\=' settings).
  2. The running server is told the configuration changed, so it fetches
     its settings again and the change takes effect on the next check
     with no server restart.

Use it after changing any `lsp-ltex-plus-*\=' setting in a running
session, or after hand-editing one of the word-list files.  Project
files are noticed on their own when their modification time moves, so
they need this only if one was changed in a way that left the time
untouched.

What it cannot reach is a setting the server reads only when it
starts, such as the executable or the Java to run it with; those need
`lsp-ltex-plus-restart-server'.  Safe to run as often as you like."
  (interactive)
  (lsp-ltex-plus--setup)
  (if (lsp-ltex-plus--push-configuration)
      (message "[lsp-ltex-plus] Settings reloaded and pushed to the server.")
    (message "[lsp-ltex-plus] Settings reloaded; no server is running.")))

;;;###autoload
(defun lsp-ltex-plus-check-buffer (&optional buffer interactive)
  "Have the server check BUFFER again, by default the current buffer.

The server checks a buffer when it is modified, so this is hardly ever
needed.  Use it when a check failed -- for example, when LanguageTool
Premium refused it because the server was overloaded -- to send the
check again without modifying the text.

Return non-nil when the text was sent.  Nothing is sent when the buffer
is not checked by this package, or when a comint buffer is busy and so
has no input to check; called interactively (INTERACTIVE non-nil),
this is reported as an error."
  (interactive (list nil t))
  (with-current-buffer (or buffer (current-buffer))
    (let ((reason
           (cond
            ((not (lsp-ltex-plus--document-open-p))
             "is not checked by lsp-ltex-plus")
            ((not (lsp-ltex-plus--document-region))
             "has no input to check while its program is busy"))))
      (cond
       (reason
        (when interactive
          (user-error "[lsp-ltex-plus] Buffer %s %s" (buffer-name) reason))
        nil)
       ((lsp-ltex-plus--send-text)
        (when interactive
          (message "[lsp-ltex-plus] Sent %s to the server" (buffer-name)))
        t)))))

;;;###autoload
(defun lsp-ltex-plus-visit-settings-file (file)
  "Open FILE, a file holding one of the four lists, for editing.

Interactively, ask which list: the dictionary, the enabled rules, the
disabled rules or the hidden false positives.  When the current
buffer\='s project keeps a file for that list (see the
`lsp-ltex-plus-*-project-file\=' settings), also ask whether to open the
project file or the global one; otherwise open the global one.

Saving the opened buffer runs `lsp-ltex-plus-reload-settings\=', so the
server checks against the edited list from its next check on.  When a
code action adds an entry to a file open in a buffer with no unsaved
edits, the buffer is reverted to show it."
  (interactive (list (lsp-ltex-plus--read-settings-file)))
  (make-directory (file-name-directory file) t)
  (find-file file)
  (add-hook 'after-save-hook #'lsp-ltex-plus--reload-after-save nil t))

(defun lsp-ltex-plus--read-settings-file ()
  "Ask which list to open, and where, and return the file\='s path.
The second question is asked only when the current buffer\='s project
keeps a file for the chosen list."
  (let* ((kinds (mapcar (lambda (entry)
                          (cons (string-replace "-" " " (symbol-name (car entry)))
                                (car entry)))
                        lsp-ltex-plus--setting-kinds))
         (kind (cdr (assoc (completing-read
                            (format-prompt "List to open" (caar kinds))
                            kinds nil t nil nil (caar kinds))
                           kinds)))
         (global (symbol-value (lsp-ltex-plus--kind-get kind :global-file)))
         (project (lsp-ltex-plus--project-file-for kind)))
    (if (not project)
        global
      (let* ((places `(("project" . ,project) ("global" . ,global)))
             (completion-extra-properties
              (list :annotation-function
                    (lambda (place)
                      (concat "  " (abbreviate-file-name
                                    (cdr (assoc place places))))))))
        (cdr (assoc (completing-read
                     (format-prompt "Open the project file or the global one"
                                    "project")
                     places nil t nil nil "project")
                    places))))))

(defun lsp-ltex-plus--reload-after-save ()
  "Run `lsp-ltex-plus-reload-settings\=' after a list file was saved.
Added to `after-save-hook\=' in the buffer
`lsp-ltex-plus-visit-settings-file\=' opened."
  (lsp-ltex-plus-reload-settings))

;; Keep the hook when the buffer's major mode is set again, as
;; `revert-buffer' does unless asked to preserve modes.
(put 'lsp-ltex-plus--reload-after-save 'permanent-local-hook t)

;;;; -- Language ---------------------------------------------------------------

(defcustom lsp-ltex-plus-change-language-functions nil
  "Functions run after \\[lsp-ltex-plus-change-language] changed the language.
Each is called with two arguments, LANGUAGE and GLOBAL, in the buffer
where the command was run.  LANGUAGE is the code chosen, as the list of
supported languages spells it; GLOBAL is non-nil when the global value
was set.  They run after the variable is set and the server is told,
so a function that signals an error leaves the change in place.

For example, to switch the input method with the language:

  (add-hook \='lsp-ltex-plus-change-language-functions
            (lambda (language _global)
              (set-input-method (pcase language
                                  (\"de-DE\" \"german-postfix\")
                                  (\"fr-FR\" \"french-postfix\")))))

The hook runs only when the language is changed with
`lsp-ltex-plus-change-language'.  It does not run for `setq',
`.dir-locals.el' or a magic comment: a magic comment is read by the
server, which does not tell the client that the language changed.  For
`.dir-locals.el', use `hack-local-variables-hook'."
  :type 'hook
  :group 'lsp-ltex-plus)

(defvar lsp-ltex-plus--language-history nil
  "Minibuffer history of `lsp-ltex-plus-change-language'.")

(defvar lsp-ltex-plus--warned-offered-languages nil
  "The unknown codes of `lsp-ltex-plus-offered-languages' last warned about.
Kept so that the warning is shown once for each wrong value, not every
time the menu opens.")

(defun lsp-ltex-plus--offered-languages ()
  "Return the entries of `lsp-ltex-plus--languages' the menu offers.
Every entry when `lsp-ltex-plus-offered-languages' is nil; otherwise
the entries it names, in its order, followed by the buffer's current
language if the list does not name it.  Codes are matched with case
ignored, as `lsp-ltex-plus--language-entry' matches them.  A code the
table does not hold is left out, logged, and warned about once for
each wrong value."
  (if (null lsp-ltex-plus-offered-languages)
      lsp-ltex-plus--languages
    (let ((unknown (seq-remove #'lsp-ltex-plus--language-entry
                               lsp-ltex-plus-offered-languages)))
      (when unknown
        (lsp-ltex-plus--log "Offered languages not supported, left out: %S" unknown)
        (unless (equal unknown lsp-ltex-plus--warned-offered-languages)
          (setq lsp-ltex-plus--warned-offered-languages unknown)
          (display-warning 'lsp-ltex-plus
                           (format (concat "`lsp-ltex-plus-offered-languages' names codes"
                                           " LTeX+ does not support: %s; the menu leaves"
                                           " them out.  The supported codes are listed at"
                                           " https://ltex-plus.github.io/ltex-plus/"
                                           "supported-languages.html")
                                   (mapconcat (lambda (code) (format "%S" code))
                                              unknown ", ")))))
      (delete-dups (delq nil (mapcar #'lsp-ltex-plus--language-entry
                                     (append lsp-ltex-plus-offered-languages
                                             (list lsp-ltex-plus-language))))))))

(defun lsp-ltex-plus--language-candidates ()
  "Return the menu of `lsp-ltex-plus-change-language' as (LABEL . CODE).
One entry per language in `lsp-ltex-plus--offered-languages': the name
in a column, then the code, then the note if there is one, so that
typing either the name or the code completes."
  (let* ((languages (or (lsp-ltex-plus--offered-languages)
                        (user-error "`lsp-ltex-plus-offered-languages' names no supported language")))
         (width (apply #'max (mapcar (lambda (language) (string-width (cadr language)))
                                     languages))))
    (mapcar (pcase-lambda (`(,code ,name ,note))
              (cons (concat name
                            (make-string (- (+ width 2) (string-width name)) ?\s)
                            code
                            (and note (format "  (%s)" note)))
                    code))
            languages)))

(defun lsp-ltex-plus--read-language (prompt)
  "Ask for a language with PROMPT, and return its code.
The menu is `lsp-ltex-plus--language-candidates', with the value of
`lsp-ltex-plus-language' in the current buffer marked \"(current)\".
There is no default: choosing the current language again changes
nothing, and \\[keyboard-quit] leaves it.  Only a language in the menu
is accepted; a code the server also takes, such as the legacy \"fr\"
or the alias \"no\", is not."
  (let* ((candidates (lsp-ltex-plus--language-candidates))
         (current (car (rassoc (car (lsp-ltex-plus--language-entry lsp-ltex-plus-language))
                                     candidates)))
         (answer (completing-read prompt
                                  (lsp-ltex-plus--completion-table
                                   (mapcar #'car candidates) 'lsp-ltex-plus-language
                                   (lambda (label)
                                     (and (equal label current) "  (current)")))
                                  nil t nil 'lsp-ltex-plus--language-history)))
    (when (string-empty-p answer)
      (user-error "No language chosen"))
    (cdr (assoc answer candidates))))

;;;###autoload
(defun lsp-ltex-plus-change-language (language &optional global)
  "Set `lsp-ltex-plus-language' to LANGUAGE in the current buffer.
Interactively, LANGUAGE is picked from a menu of the languages LTeX+
supports, listed by name with the code after it.  With a prefix
argument (GLOBAL non-nil), set the global value instead: every buffer
without a value of its own follows it.

The running server is told the configuration changed, so it fetches its
settings again and checks the document in the new language, with no
server restart.

The value applies to the whole buffer.  A magic comment in the
document, such as `<!-- LTeX: language=de-DE -->' in Markdown or
`% LTeX: language=de-DE' in LaTeX, overrides it from that line to the
end of the document; a later `language=#' restores this setting.

The menu offers the languages in `lsp-ltex-plus-offered-languages'.
Afterwards the command runs `lsp-ltex-plus-change-language-functions'."
  (interactive
   (let ((global current-prefix-arg))
     (list (lsp-ltex-plus--read-language
            (if global "LTeX+ language (global): " "LTeX+ language (this buffer): "))
           global)))
  (if global
      (setq-default lsp-ltex-plus-language language)
    (setq-local lsp-ltex-plus-language language))
  (let ((running (lsp-ltex-plus--live-connection)))
    (lsp-ltex-plus--push-configuration)
    (message "[lsp-ltex-plus] Language %s%s%s"
             language
             (cond ((not global) " in this buffer")
                   ((local-variable-p 'lsp-ltex-plus-language)
                    (format " globally; this buffer keeps its own, %s"
                            lsp-ltex-plus-language))
                   (t " globally"))
             (if running "" "; no server is running")))
  (run-hook-with-args 'lsp-ltex-plus-change-language-functions
                      (or (car (lsp-ltex-plus--language-entry language)) language)
                      global))

;;;; -- Key binding ------------------------------------------------------------

;; One key, for the one command a writer reaches for while typing: the
;; menu of what the server suggests.  Everything else is rare enough to be
;; called by name.  The key is a setting; changing it through Customize
;; rebinds at once.

(defvar lsp-ltex-plus-mode-map (make-sparse-keymap)
  "Keymap of `lsp-ltex-plus-mode'.
Holds `lsp-ltex-plus-actions' under `lsp-ltex-plus-actions-key'.")

(defun lsp-ltex-plus--bind-actions-key (symbol key)
  "Bind `lsp-ltex-plus-actions' to KEY in the mode map; set SYMBOL.
The `:set' function of `lsp-ltex-plus-actions-key'.  The previous key,
if any, is unbound first, so changing the setting moves the command
rather than duplicating it."
  (when (and (boundp symbol) (symbol-value symbol))
    (define-key lsp-ltex-plus-mode-map (kbd (symbol-value symbol)) nil t))
  (set-default symbol key)
  (when key
    (define-key lsp-ltex-plus-mode-map (kbd key) #'lsp-ltex-plus-actions)))

(defcustom lsp-ltex-plus-actions-key "C-c \""
  "Key that opens the menu of LTeX+ suggestions, `lsp-ltex-plus-actions'.
A key description as `kbd' reads it, bound in `lsp-ltex-plus-mode-map'.
Those who let `lsp-ltex-plus-disable-flyspell' switch flyspell off may
like flyspell's own key, which that frees.  Set to nil to bind nothing
and call the command by name."
  :type '(choice (string :tag "Key description") (const :tag "No binding" nil))
  :set #'lsp-ltex-plus--bind-actions-key
  :group 'lsp-ltex-plus)

;;;; -- Minor mode -------------------------------------------------------------

;; Activation is a few decisions and two calls.  The decisions are the
;; mode's own -- whether a programming-language buffer should be checked,
;; and registering a major mode it has not met -- and are taken before the
;; server is involved at all.  The calls attach the diagnostics front-end
;; and open the document on the session's server, starting it if this is the
;; first buffer to ask.  There is no workspace to find or join: one
;; server serves every buffer, and a buffer is either open on it or not.

(defvar lsp-ltex-plus-mode)  ; defined below; the helpers set it when they decline
(defvar flyspell-mode)
(declare-function flyspell-mode "flyspell")

(defvar-local lsp-ltex-plus--stopped-flyspell nil
  "Non-nil when this package switched `flyspell-mode\\=' off in this buffer.
Only then does turning the mode off switch flyspell back on; a buffer
where flyspell was already off is left as it was.")

(defun lsp-ltex-plus--stop-flyspell ()
  "Switch flyspell off in the current buffer if asked to, and remember it."
  (when (and lsp-ltex-plus-disable-flyspell (bound-and-true-p flyspell-mode))
    (flyspell-mode -1)
    (setq lsp-ltex-plus--stopped-flyspell t)))

(defun lsp-ltex-plus--restore-flyspell ()
  "Switch flyspell back on in the current buffer if this package stopped it."
  (when lsp-ltex-plus--stopped-flyspell
    (setq lsp-ltex-plus--stopped-flyspell nil)
    (flyspell-mode 1)))

;; Which front-end shows the diagnostics is decided when the mode turns on
;; and remembered per buffer, so that turning it off undoes the front-end
;; actually in use, whatever the option says by then.

(defvar-local lsp-ltex-plus--attached-provider nil
  "The front-end showing this buffer's diagnostics: `flymake', `flycheck' or nil.")

(defvar lsp-ltex-plus--warned-about-flycheck nil
  "Non-nil once the user has been told flycheck was asked for but is absent.")

(defun lsp-ltex-plus--chosen-provider ()
  "Return the front-end to attach, honouring the option where it can be.
Flycheck chosen but not installed falls back on flymake, with a warning
the first time; the mode is not going to decline a buffer over a display
preference."
  (if (and (eq lsp-ltex-plus-diagnostics-provider 'flycheck)
           (not (lsp-ltex-plus--flycheck-available-p)))
      (progn
        (unless lsp-ltex-plus--warned-about-flycheck
          (setq lsp-ltex-plus--warned-about-flycheck t)
          (display-warning 'lsp-ltex-plus
                           (concat "`lsp-ltex-plus-diagnostics-provider' is `flycheck',"
                                   " but flycheck is not installed;"
                                   " diagnostics are shown through flymake")))
        'flymake)
    lsp-ltex-plus-diagnostics-provider))

(defun lsp-ltex-plus--attach-diagnostics ()
  "Attach the chosen diagnostics front-end to the current buffer.
The choice is recorded before the front-end is touched, so that an
attach that fails half-way is still undone by
`lsp-ltex-plus--detach-diagnostics'."
  (let ((provider (lsp-ltex-plus--chosen-provider)))
    (setq lsp-ltex-plus--attached-provider provider)
    (if (eq provider 'flycheck)
        (lsp-ltex-plus--flycheck-attach)
      (lsp-ltex-plus--flymake-attach))))

(defun lsp-ltex-plus--detach-diagnostics ()
  "Detach whichever diagnostics front-end this buffer was attached to."
  (pcase lsp-ltex-plus--attached-provider
    ('flycheck (lsp-ltex-plus--flycheck-detach))
    ('flymake (lsp-ltex-plus--flymake-detach)))
  (setq lsp-ltex-plus--attached-provider nil))

(defun lsp-ltex-plus--register-major-mode (interactive)
  "Add the current `major-mode' to `lsp-ltex-plus-major-modes' if it is absent.
With INTERACTIVE non-nil the language id is asked for, defaulting to
plain text; otherwise plain text is used silently.  A mode added this
way is markup, not a programming language: an unknown mode is far
likelier to be a writing context than a language.

A mode derived from a listed one is not absent: `lsp-ltex-plus--mode-entry'
already answers for it, and registering it would freeze a wrong
\"plaintext\" over the id it inherits."
  (unless (lsp-ltex-plus--mode-entry major-mode)
    (let ((language-id (if interactive
                           (read-string
                            (format "Language ID for %s (RET for \"plaintext\"): "
                                    major-mode)
                            nil nil "plaintext")
                         "plaintext")))
      (push (list major-mode language-id nil) lsp-ltex-plus-major-modes))))

(defun lsp-ltex-plus--enable (interactive)
  "Turn checking on in the current buffer; the body of `lsp-ltex-plus-mode'.
INTERACTIVE says whether the user asked for it by name, which lifts the
programming-language guard and makes an unknown mode's language id a
question rather than a default.  Each way this can decline leaves the
mode variable nil, so the mode line and the dispatcher agree with what
happened."
  (let* ((entry (lsp-ltex-plus--mode-entry major-mode))
         (programming-p (and entry (nth 2 entry))))
    (if (and programming-p
             (not lsp-ltex-plus-check-programming-languages)
             (not interactive))
        ;; Dispatcher-driven activation in a programming buffer with the
        ;; option off: the whole point is that opening such a file costs
        ;; nothing, so stop here, before anything else is looked at.
        (setq lsp-ltex-plus-mode nil)
      (lsp-ltex-plus--register-major-mode interactive)
      (lsp-ltex-plus--start-checking))))

(defun lsp-ltex-plus--start-checking ()
  "Attach the front-end and open the buffer on the server, if it can be.
The second half of `lsp-ltex-plus--enable', reached once the buffer's
major mode is known to the table."
  (cond
   ((not (lsp-ltex-plus--server-executable))
    (message (concat "[lsp-ltex-plus] Cannot find `%s'.  See the installation"
                     " instructions at https://github.com/ltex-plus/emacs-ltex-plus"
                     " or set `lsp-ltex-plus-ls-plus-executable' to the binary's path")
             lsp-ltex-plus-ls-plus-executable)
    (setq lsp-ltex-plus-mode nil))
   ((and (not buffer-file-name) (not lsp-ltex-plus-check-fileless-buffers))
    (lsp-ltex-plus--log "Not checking %s: it visits no file and the option is off"
                        (buffer-name))
    (setq lsp-ltex-plus-mode nil))
   ((and (lsp-ltex-plus--comint-buffer-p) (not lsp-ltex-plus-check-comint-input))
    (lsp-ltex-plus--log "Not checking %s: comint input and the option is off"
                        (buffer-name))
    (setq lsp-ltex-plus-mode nil))
   (t
    (lsp-ltex-plus--log "Enabling LTeX+ in %s" (buffer-name))
    (condition-case err
        (progn
          ;; A comint buffer's document is its input region, never the
          ;; output above it; set that up before the document opens.
          (when (lsp-ltex-plus--comint-buffer-p)
            (lsp-ltex-plus--comint-setup))
          (lsp-ltex-plus--attach-diagnostics)
          (lsp-ltex-plus--open-document)
          (lsp-ltex-plus--stop-flyspell))
      (error
       (lsp-ltex-plus--detach-diagnostics)
       (lsp-ltex-plus--comint-teardown)
       (lsp-ltex-plus--restore-flyspell)
       (setq lsp-ltex-plus-mode nil)
       (message "[lsp-ltex-plus] Could not start checking: %s"
                (error-message-string err)))))))

(defun lsp-ltex-plus--disable ()
  "Turn checking off in the current buffer; the body of `lsp-ltex-plus-mode'.
The document is closed on the server and the underlines are cleared.
The server itself keeps running for the other buffers, and for this one
should the mode come back; `lsp-ltex-plus-shutdown-server' stops it."
  (lsp-ltex-plus--log "Disabling LTeX+ in %s" (buffer-name))
  (lsp-ltex-plus--close-document)
  (lsp-ltex-plus--detach-diagnostics)
  (lsp-ltex-plus--comint-teardown)
  (lsp-ltex-plus--restore-flyspell))

;; A major-mode change discards the buffer's local variables, the front-end's
;; backend and state among them; clearing the underlines first is the only
;; chance to do so.
(add-hook 'lsp-ltex-plus--document-closing-functions #'lsp-ltex-plus--detach-diagnostics)

;;;###autoload
(define-minor-mode lsp-ltex-plus-mode
  "Grammar and spell checking of the current buffer by LTeX+.

When enabled, the buffer is opened on the session's `ltex-ls-plus'
server, started if this is the first buffer to need it, and the
server's findings are shown through flymake, or through flycheck when
`lsp-ltex-plus-diagnostics-provider' says so.  Run
`lsp-ltex-plus-mode-hook' to apply any per-buffer tweaks.

If the current major mode is not in `lsp-ltex-plus-major-modes', it is
registered automatically before the server starts.  When called
interactively the language identifier is requested from the user
\(default: \"plaintext\"); when called from a hook or from Lisp,
\"plaintext\" is used silently.

In a buffer whose major mode is marked as a programming language,
activation from the dispatcher is declined unless
`lsp-ltex-plus-check-programming-languages' is non-nil; an explicit
\\[lsp-ltex-plus-mode] always proceeds, so an on-demand check needs no
global setting first."
  :lighter " LTeX+"
  :keymap lsp-ltex-plus-mode-map
  :group 'lsp-ltex-plus
  (if lsp-ltex-plus-mode
      (lsp-ltex-plus--enable (called-interactively-p 'any))
    (lsp-ltex-plus--disable)))

;;;; -- The server as a whole --------------------------------------------------

(defun lsp-ltex-plus--checked-buffers ()
  "Return the live buffers in which `lsp-ltex-plus-mode' is on."
  (seq-filter (lambda (buffer) (buffer-local-value 'lsp-ltex-plus-mode buffer))
              (buffer-list)))

(defvar lsp-ltex-plus--restarting nil
  "Non-nil while `lsp-ltex-plus-restart-server' is stopping the old server.
Keeps the buffers from being told the server went away, since they are
about to get it back.")

(defun lsp-ltex-plus--on-server-gone (_conn)
  "Switch the mode off wherever it was on, once the server has ended.
On `lsp-ltex-plus--after-shutdown-functions'.  A buffer whose server
has gone is not being checked, and its mode line should not say it is;
turning the mode on again starts a new server."
  (unless lsp-ltex-plus--restarting
    (let ((buffers (lsp-ltex-plus--checked-buffers)))
      (dolist (buffer buffers)
        (with-current-buffer buffer
          (lsp-ltex-plus-mode -1)))
      (when buffers
        (message "[lsp-ltex-plus] ltex-ls-plus stopped; checking is off in %d buffer%s"
                 (length buffers) (if (= 1 (length buffers)) "" "s"))))))

(add-hook 'lsp-ltex-plus--after-shutdown-functions #'lsp-ltex-plus--on-server-gone)

;;;###autoload
(defun lsp-ltex-plus-shutdown-server ()
  "Stop the session's `ltex-ls-plus' server.
The mode is switched off in every buffer it was checking; turning it on
again in any buffer starts a new server."
  (interactive)
  (if (lsp-ltex-plus--live-connection)
      (lsp-ltex-plus--shutdown-connection)
    (message "[lsp-ltex-plus] No ltex-ls-plus server is running")))

;;;###autoload
(defun lsp-ltex-plus-restart-server ()
  "Stop the session's `ltex-ls-plus' server and start a new one.
Every buffer that was being checked is reopened on the new server.  Use
it after changing a setting the server reads only at start, or when the
server has got into a state a fresh one would not be in."
  (interactive)
  (let ((buffers (lsp-ltex-plus--checked-buffers)))
    (let ((lsp-ltex-plus--restarting t))
      (dolist (buffer buffers)
        (with-current-buffer buffer (lsp-ltex-plus-mode -1)))
      (lsp-ltex-plus--shutdown-connection))
    (dolist (buffer buffers)
      (with-current-buffer buffer (lsp-ltex-plus-mode 1)))
    (message "[lsp-ltex-plus] ltex-ls-plus restarted for %d buffer%s"
             (length buffers) (if (= 1 (length buffers)) "" "s"))))

;; Load the persisted lists once, at load time.  In a test run this reads
;; four files that do not exist under the sandboxed `user-emacs-directory'.
(lsp-ltex-plus--setup)

(provide 'lsp-ltex-plus)
;;; lsp-ltex-plus.el ends here
