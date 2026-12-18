;;; ltex-plus-live-test.el --- Tests against a real ltex-ls-plus -*- lexical-binding: t; -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; Opt-in: `make test-live', or LTEX_PLUS_LIVE=1.  Without it, and on any
;; machine with no `ltex-ls-plus', every test here reports as skipped --
;; visible, so nobody forgets they exist.
;;
;; These start a real server and assert on what it actually publishes.
;; The offline suite already covers the client's side of every exchange
;; against a fake; this is the only place the other side is checked
;; against the server rather than against this package's reading of the
;; protocol.  The assertion is not "we sent the right JSON" but "the
;; word stopped being flagged".
;;
;; Every test works from any server state: the first buffer to need a
;; server starts one, so a test that stops the server costs the next one
;; a start and nothing more.

;;; Code:

(require 'ltex-plus-live-helper)

(defmacro ltex-plus-live-deftest (name docstring &rest body)
  "Define a live test NAME, skipped unless a server is available."
  (declare (indent 2) (doc-string 2) (debug (symbolp stringp body)))
  `(ert-deftest ,name ()
     ,docstring
     (skip-unless (or (ltex-plus-live-p) (ert-skip (ltex-plus-live-reason))))
     ,@body))

(defun ltex-plus-live-test--setup ()
  "Prepare a batch session and empty every list before a test."
  (ltex-plus-live-configure)
  (ltex-plus-test-reset))

;;;; -- The pipeline end to end -------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-a-real-error-is-flagged
    "The server checks a document and the client receives the result.
If this fails nothing else here means anything: it is the handshake, the
configuration pull, `didOpen', and `publishDiagnostics' in one."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "basic.md" "He go to school.\n"))))
    (should (ltex-plus-live-diagnostics buffer))
    (should (seq-some (lambda (message) (string-match-p "pronoun" message))
                      (ltex-plus-live-messages buffer)))))

(ltex-plus-live-deftest ltex-plus-live-test-a-programming-language-is-checked
    "A comment in a Python buffer is checked.
The server skips, silently, a document whose language id is not in
`ltex.enabled', and its default set holds no programming language.  The
client answers every pull with the document's own id; this is the test
that the answer reaches the server for an id outside its default set,
where a failure would look like a server that found nothing to say."
  (ltex-plus-live-test--setup)
  (let* ((lsp-ltex-plus-check-programming-languages t)
         (buffer (ltex-plus-live-open
                  (ltex-plus-live-write "code.py" "# Hello teh world.\nx = 1\n"))))
    (should (eq (buffer-local-value 'major-mode buffer) 'python-mode))
    (should (ltex-plus-live-flagged-p "teh" buffer))))

(ltex-plus-live-deftest ltex-plus-live-test-clean-text-is-not-flagged
    "A correct sentence produces nothing.
The other half of the test above: a client that reported diagnostics for
everything would pass that one too."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "clean.md" "He goes to school.\n"))))
    (should-not (ltex-plus-live-diagnostics buffer))))

(ltex-plus-live-deftest ltex-plus-live-test-server-info-matches-the-binary
    "The version the client recorded is the one the server actually is.
Read straight from the `initialize' result now, with nothing between
the client and the protocol to be missing."
  (ltex-plus-live-test--setup)
  (ltex-plus-live-open (ltex-plus-live-write "info.md" "Text.\n"))
  (let ((info (lsp-ltex-plus--connection-server-info (lsp-ltex-plus--live-connection))))
    (should (equal (plist-get info :name) "ltex-ls-plus"))
    (should (equal (plist-get info :version) (ltex-plus-live-server-version)))))

(ltex-plus-live-deftest ltex-plus-live-test-the-server-meets-the-floor
    "The server under test is new enough for the package's assumptions.
Keeps the live results honest about what they were run against."
  (should (ltex-plus-live-version-at-least-p (ltex-plus-live-server-version)
                                             ltex-plus-live-server-floor)))

;;;; -- Editing -----------------------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-an-edit-is-rechecked
    "Editing the buffer produces fresh diagnostics.
This is what the custom-capability opt-in buys: without it the server
skips both configuration pulls, checks the document once, and then
publishes nothing further as the user types."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "edit.md" "He go to school.\n"))))
    (with-current-buffer buffer
      (should (ltex-plus-live-diagnostics))
      (ltex-plus-live-after-publish
       (lambda () (erase-buffer) (insert "He goes to school.\n"))
       "the re-check after an edit")
      (should-not (ltex-plus-live-diagnostics)))))

(ltex-plus-live-deftest ltex-plus-live-test-the-server-pulls-configuration-per-check
    "The real server asks for configuration before every check, both ways.
The fake was written to do this because the real one was seen to; this
keeps the two in step.  Both pulls carry the document's URI, which is
what answering per document depends on."
  (ltex-plus-live-test--setup)
  (let ((asked nil))
    (advice-add 'lsp-ltex-plus--handle-request :before
                (lambda (_conn method params) (push (cons method params) asked))
                '((name . ltex-plus-live-watch)))
    (unwind-protect
        (let ((buffer (ltex-plus-live-open
                       (ltex-plus-live-write "pulls.md" "He go to school.\n"))))
          (let ((uri (lsp-ltex-plus--buffer-uri buffer)))
            (dolist (method '(workspace/configuration ltex/workspaceSpecificConfiguration))
              (let ((pull (seq-find (lambda (entry) (eq (car entry) method)) asked)))
                (should pull)
                (should (equal (plist-get (aref (plist-get (cdr pull) :items) 0) :scopeUri)
                               uri))))))
      (advice-remove 'lsp-ltex-plus--handle-request 'ltex-plus-live-watch))))

;;;; -- Code actions -------------------------------------------------------------

(defun ltex-plus-live-test--actions-at (buffer point)
  "Return the expanded code actions the menu would offer at POINT in BUFFER."
  (with-current-buffer buffer
    (goto-char point)
    (lsp-ltex-plus--expand-suggestions (lsp-ltex-plus--request-code-actions point point))))

(ltex-plus-live-deftest ltex-plus-live-test-a-suggestion-can-be-accepted
    "The server's replacement for a grammar error, applied, fixes the text.
The edit arrives as documentChanges on the version the server checked;
applying it and seeing the underline go is the whole code-action path
against the real thing."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "accept.md" "He go to school.\n"))))
    (let* ((actions (ltex-plus-live-test--actions-at buffer 5))
           (fix (seq-find (lambda (action) (equal (plist-get action :title) "Use 'goes'"))
                          actions)))
      (should fix)
      (with-current-buffer buffer
        (ltex-plus-live-after-publish
         (lambda () (lsp-ltex-plus--run-action fix))
         "the re-check after accepting the suggestion")
        (should (equal (buffer-string) "He goes to school.\n"))
        (should-not (ltex-plus-live-diagnostics))))))

(ltex-plus-live-deftest ltex-plus-live-test-an-accepted-word-stops-being-flagged
    "Adding a word to the dictionary silences it on the next check.
The package's central mechanism, asserted at the only level that
matters.  Everything in between -- writing the file, rebuilding the
merged view, pushing to the server, answering the pull it makes in
reply -- is covered offline one link at a time; this is the chain."
  (ltex-plus-live-test--setup)
  (let* ((word "Zorbulax")
         (buffer (ltex-plus-live-open
                  (ltex-plus-live-write
                   "dictionary.md" (format "The %s is here.\n" word))))
         (lsp-ltex-plus-save-additions-to 'globally-defined))
    (with-current-buffer buffer
      (should (ltex-plus-live-flagged-p word))
      (let* ((actions (ltex-plus-live-test--actions-at buffer 6))
             (add (seq-find (lambda (action)
                              (equal (plist-get (plist-get action :command) :command)
                                     "_ltex.addToDictionary"))
                            actions)))
        (should add)
        (ltex-plus-live-after-publish
         (lambda () (lsp-ltex-plus--run-action add))
         "the re-check after the word was accepted"))
      (should-not (ltex-plus-live-flagged-p word))
      (should (equal (ltex-plus-test-words
                      (ltex-plus-test-read-file lsp-ltex-plus-dictionary-file))
                     (list word))))))

(ltex-plus-live-deftest ltex-plus-live-test-the-project-variant-writes-only-there
    "In a project with its own dictionary the offer is doubled and each writes once.
The split and the marker are decided offline; that the real server's
suggestion carries what the split needs, and that the project file it
lands in is what the next check reads, is only visible here."
  (ltex-plus-live-test--setup)
  (let* ((word "Grimblewort")
         (root (file-name-as-directory
                (expand-file-name "split" (ltex-plus-live-root))))
         (project-file (expand-file-name ".ltex/words.eld" root))
         (lsp-ltex-plus-save-additions-to 'either-allowing-user-choice))
    (ltex-plus-live-write
     ".dir-locals.el"
     "((nil . ((lsp-ltex-plus-dictionary-project-file . \".ltex/words.eld\"))))"
     root)
    (let ((buffer (ltex-plus-live-open
                   (ltex-plus-live-write "doc.md" (format "A %s appeared.\n" word) root))))
      (with-current-buffer buffer
        (should (ltex-plus-live-flagged-p word))
        (let* ((actions (ltex-plus-live-test--actions-at buffer 4))
               (adds (seq-filter (lambda (action)
                                   (equal (plist-get (plist-get action :command) :command)
                                          "_ltex.addToDictionary"))
                                 actions)))
          (should (equal (ltex-plus-test-titles adds)
                         (list (format "Add '%s' to project dictionary" word)
                               (format "Add '%s' to global dictionary" word))))
          (ltex-plus-live-after-publish
           (lambda () (lsp-ltex-plus--run-action (car adds)))
           "the re-check after the project variant was accepted"))
        (should-not (ltex-plus-live-flagged-p word))
        (should (equal (ltex-plus-test-words (ltex-plus-test-read-file project-file))
                       (list word)))
        (should-not (ltex-plus-test-words
                     (ltex-plus-test-read-file lsp-ltex-plus-dictionary-file)))))))

;;;; -- Per-document settings ---------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-each-project-is-checked-in-its-language
    "Two projects open at once are each checked in their own language.
The reason the configuration pulls are answered per `scopeUri' rather
than from whichever buffer is current.  \"Widerspiegelung\" is a German
word and an English misspelling, so the same text gives opposite answers
in the two projects -- which it cannot do if one project's
`.dir-locals.el' is answering for the other's documents."
  (ltex-plus-live-test--setup)
  (let* ((german (file-name-as-directory
                  (expand-file-name "german" (ltex-plus-live-root))))
         (english (file-name-as-directory
                   (expand-file-name "english" (ltex-plus-live-root))))
         (text "Die Widerspiegelung ist hier.\n"))
    (ltex-plus-live-write ".dir-locals.el"
                          "((nil . ((lsp-ltex-plus-language . \"de-DE\"))))"
                          german)
    (let ((in-german (ltex-plus-live-open
                      (ltex-plus-live-write "doc.md" text german)))
          (in-english (ltex-plus-live-open
                       (ltex-plus-live-write "doc.md" text english))))
      (should (equal (buffer-local-value 'lsp-ltex-plus-language in-german)
                     "de-DE"))
      (should-not (ltex-plus-live-flagged-p "Widerspiegelung" in-german))
      (should (ltex-plus-live-flagged-p "Widerspiegelung" in-english)))))

(ltex-plus-live-deftest ltex-plus-live-test-a-project-dictionary-is-honoured
    "A project's own word list is accepted in that project and nowhere else.
Read through `ltex/workspaceSpecificConfiguration', which the server
prefers over the standard reply for exactly these four settings -- so
this is the only path that proves the custom handler is the one being
listened to."
  (ltex-plus-live-test--setup)
  (let* ((word "Grumbleweed")
         (inside (file-name-as-directory
                  (expand-file-name "with-dictionary" (ltex-plus-live-root))))
         (outside (file-name-as-directory
                   (expand-file-name "without" (ltex-plus-live-root))))
         (text (format "The %s grows here.\n" word)))
    (ltex-plus-live-write
     ".dir-locals.el"
     "((nil . ((lsp-ltex-plus-dictionary-project-file . \".ltex/words.eld\"))))"
     inside)
    (ltex-plus-live-write ".ltex/words.eld" (format "(:en-US [\"%s\"])" word) inside)
    (let ((in-project (ltex-plus-live-open
                       (ltex-plus-live-write "doc.md" text inside)))
          (elsewhere (ltex-plus-live-open
                      (ltex-plus-live-write "doc.md" text outside))))
      (should-not (ltex-plus-live-flagged-p word in-project))
      (should (ltex-plus-live-flagged-p word elsewhere)))))

(ltex-plus-live-deftest ltex-plus-live-test-a-global-word-is-still-accepted-in-a-project
    "The global list extends a project's list; the project never shadows it.
A word in the global dictionary stays accepted inside a project that
keeps a dictionary of its own, since the two are merged."
  (ltex-plus-live-test--setup)
  (let* ((word "Snorfblatt")
         (inside (file-name-as-directory
                  (expand-file-name "merged" (ltex-plus-live-root))))
         (text (format "The %s is global.\n" word)))
    (lsp-ltex-plus--save-plist (list :en-US (vector word)) lsp-ltex-plus-dictionary-file)
    (lsp-ltex-plus--load-external-settings)
    (ltex-plus-live-write
     ".dir-locals.el"
     "((nil . ((lsp-ltex-plus-dictionary-project-file . \".ltex/words.eld\"))))"
     inside)
    (ltex-plus-live-write ".ltex/words.eld" "(:en-US [\"Unrelated\"])" inside)
    (let ((buffer (ltex-plus-live-open (ltex-plus-live-write "doc.md" text inside))))
      (should-not (ltex-plus-live-flagged-p word buffer)))))

;;;; -- Text inside formulas ----------------------------------------------------

(defconst ltex-plus-live-test--labels-floor "19.0.1"
  "Oldest `ltex-ls-plus' that reads `ltex.labels.disabledRules'.
Release 19.0.0 does not read it.  Only the numeric part of a version is
compared, so a nightly build 19.0.1-alpha.N counts as 19.0.1 even when
it was built before ltex-plus/ltex-ls-plus#243, and the test fails on
it.  CI installs releases only.")

(ltex-plus-live-deftest ltex-plus-live-test-labels-disabled-rules-reach-the-server
    "`lsp-ltex-plus-labels-disabled-rules' decides the rules inside a formula.
With the setting nil, the server applies its default, which leaves out
UPPERCASE_SENTENCE_START, so `\\text{lower case}' in LaTeX math is not
flagged.  A project that sets (:en-US []) in its `.dir-locals.el'
replaces that default for English, and the same text is flagged.
Skipped on a server older than `ltex-plus-live-test--labels-floor'."
  (skip-unless (or (ltex-plus-live-version-at-least-p
                    (ltex-plus-live-server-version)
                    ltex-plus-live-test--labels-floor)
                   (ert-skip (format "ltex.labels.disabledRules needs ltex-ls-plus %s"
                                     ltex-plus-live-test--labels-floor))))
  (ltex-plus-live-test--setup)
  (let* ((inside (file-name-as-directory
                  (expand-file-name "labels" (ltex-plus-live-root))))
         (outside (file-name-as-directory
                   (expand-file-name "labels-default" (ltex-plus-live-root))))
         (text "The value $f_\\text{lower case}$ is small.\n")
         ;; Visiting a .tex file in batch runs `latexenc' coding
         ;; detection, which fails; the text is ASCII.
         (auto-coding-functions nil))
    (ltex-plus-live-write
     ".dir-locals.el"
     "((nil . ((lsp-ltex-plus-labels-disabled-rules . (:en-US [])))))"
     inside)
    (let ((in-project (ltex-plus-live-open
                       (ltex-plus-live-write "formula.tex" text inside)))
          (by-default (ltex-plus-live-open
                       (ltex-plus-live-write "formula.tex" text outside)))
          (codes (lambda (buffer)
                   (mapcar (lambda (diagnostic) (plist-get diagnostic :code))
                           (ltex-plus-live-diagnostics buffer)))))
      (should (equal (buffer-local-value 'lsp-ltex-plus-labels-disabled-rules
                                         in-project)
                     '(:en-US [])))
      (should (member "UPPERCASE_SENTENCE_START" (funcall codes in-project)))
      (should-not (member "UPPERCASE_SENTENCE_START" (funcall codes by-default))))))

;;;; -- The reload command ------------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-reload-reaches-the-server
    "`lsp-ltex-plus-reload-settings' makes a hand-edited file take effect.
The scenario is the documented one: edit the global file by hand, run
the command, expect the word to stop being flagged on the next check."
  (ltex-plus-live-test--setup)
  (let* ((word "Flimberry")
         (buffer (ltex-plus-live-open
                  (ltex-plus-live-write
                   "reload.md" (format "A %s appeared.\n" word)))))
    (with-current-buffer buffer
      (should (ltex-plus-live-flagged-p word))
      (lsp-ltex-plus--save-plist (list :en-US (vector word))
                                 lsp-ltex-plus-dictionary-file)
      (ltex-plus-live-after-publish
       (lambda () (let ((inhibit-message t)) (lsp-ltex-plus-reload-settings)))
       "the re-check after reloading settings")
      (should-not (ltex-plus-live-flagged-p word)))))

;;;; -- Buffers with no file ----------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-a-fileless-buffer-is-checked
    "A buffer visiting no file is checked under its invented URI.
The real server treats the URI as an opaque name; this is where that
assumption is tested against the server rather than the fake."
  (ltex-plus-live-test--setup)
  (let ((buffer (generate-new-buffer "*ltex-plus-live-scratch*")))
    (push buffer ltex-plus-live--buffers)
    (with-current-buffer buffer
      (text-mode)
      (insert "He go to school.\n")
      (ltex-plus-live-after-publish
       (lambda () (let ((inhibit-message t)) (lsp-ltex-plus-mode 1)))
       "the check of a file-less buffer")
      (should (string-prefix-p "ltex-plus://buffer/" lsp-ltex-plus--document-uri))
      (should (ltex-plus-live-diagnostics))
      ;; And a suggestion addressed to that URI lands here.
      (let* ((actions (ltex-plus-live-test--actions-at buffer 5))
             (fix (seq-find (lambda (action) (equal (plist-get action :title) "Use 'goes'"))
                            actions)))
        (should fix)
        (ltex-plus-live-after-publish
         (lambda () (lsp-ltex-plus--run-action fix))
         "the re-check after accepting in a file-less buffer")
        (should (equal (buffer-string) "He goes to school.\n"))
        (should-not (ltex-plus-live-diagnostics))))))

(ltex-plus-live-deftest ltex-plus-live-test-saving-a-scratch-buffer-hands-over
    "A file-less buffer saved to disk is closed and re-checked under its real name.
The server is told to close the invented document and open the file;
a leaked document would sit open under a URI nothing would ever
update.  The dispatcher is installed, as in every real session, since
saving under a name that changes the major mode discards the buffer's
local variables and it is the dispatcher that turns the mode back on."
  (ltex-plus-live-test--setup)
  (let ((after-change-major-mode-hook after-change-major-mode-hook)
        (lsp-ltex-plus--enabled-modes lsp-ltex-plus--enabled-modes)
        (buffer (generate-new-buffer "*ltex-plus-live-draft*"))
        (path (expand-file-name "saved-draft.md" (ltex-plus-live-root)))
        (closed nil))
    (lsp-ltex-plus-enable-for-modes)
    (push buffer ltex-plus-live--buffers)
    (advice-add 'lsp-ltex-plus--close-document :before
                (lambda (&rest _)
                  (push (buffer-local-value 'lsp-ltex-plus--document-uri (current-buffer))
                        closed))
                '((name . ltex-plus-live-watch)))
    (unwind-protect
        (with-current-buffer buffer
          (text-mode)
          (insert "He go to school.\n")
          (ltex-plus-live-after-publish
           (lambda () (let ((inhibit-message t)) (lsp-ltex-plus-mode 1)))
           "the check of the file-less buffer")
          (let ((synthetic lsp-ltex-plus--document-uri))
            (should (string-prefix-p "ltex-plus://buffer/" synthetic))
            (ltex-plus-live-after-publish
             (lambda () (let ((inhibit-message t)) (write-file path)))
             "the re-check under the real file name")
            (should (equal buffer-file-name path))
            (should lsp-ltex-plus-mode)
            (should (equal lsp-ltex-plus--document-uri (lsp-ltex-plus--path-to-uri path)))
            (should (member synthetic closed))
            (should-not (lsp-ltex-plus--buffer-for-uri synthetic))
            (should (ltex-plus-live-diagnostics))))
      (advice-remove 'lsp-ltex-plus--close-document 'ltex-plus-live-watch))))

;;;; -- The comint input region -------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-comint-input-is-checked-and-cleared
    "The input a user is typing is checked, and clears when submitted.
Only a running server shows that the region really is presented as a
document it will check, and that the re-sync after submitting makes it
publish the empty document; the offline tests show what is sent, not
what the server does with it."
  (ltex-plus-live-test--setup)
  (let* ((buffer (generate-new-buffer "*ltex-plus-live-shell*"))
         (process (make-pipe-process :name "ltex-plus-live-shell" :buffer buffer
                                     :noquery t)))
    (push buffer ltex-plus-live--buffers)
    (unwind-protect
        (with-current-buffer buffer
          (comint-mode)
          (setq-local comint-input-sender #'ignore)
          (insert "previous output\n" "shell> ")
          (set-marker (process-mark process) (point))
          (insert "He go to school.")
          (ltex-plus-live-after-publish
           (lambda () (let ((inhibit-message t)) (lsp-ltex-plus-mode 1)))
           "the first check of the input")
          (should lsp-ltex-plus--comint-active)
          (should (ltex-plus-live-diagnostics))
          ;; The underline is on the input, past the prompt, not on the
          ;; output: the server flags the verb, and that is where it lands.
          (let ((region (lsp-ltex-plus--diagnostic-region (car (ltex-plus-live-diagnostics)))))
            (should (>= (car region) (lsp-ltex-plus--comint-input-start)))
            (should (equal (buffer-substring (car region) (cdr region)) "go")))
          (should-not (seq-some (lambda (m) (string-match-p "output" m))
                                (ltex-plus-live-messages)))
          (ltex-plus-live-after-publish
           (lambda () (comint-send-input))
           "the re-sync after submitting")
          (should-not (ltex-plus-live-diagnostics)))
      (delete-process process))))

;;;; -- One server for the session ----------------------------------------------

(defun ltex-plus-live-test--server-processes ()
  "Return the live processes running the server binary.
By command rather than by name: the pipe Emacs creates for the server's
standard error is a process too, named after the server."
  (seq-filter (lambda (process)
                (and (process-command process)
                     (string-match-p "ltex-ls-plus" (car (process-command process)))))
              (process-list)))

(ltex-plus-live-deftest ltex-plus-live-test-one-server-serves-every-root
    "A document from a second project joins the running server.
Two JVMs check documents exactly as correctly as one, so nothing else
here would notice a second server being started; this is the claim on
its own."
  (ltex-plus-live-test--setup)
  (ltex-plus-live-open (ltex-plus-live-write "first/doc.md" "Text.\n"))
  (let ((first (lsp-ltex-plus--live-connection)))
    (ltex-plus-live-open (ltex-plus-live-write "second/doc.md" "Text.\n"))
    (should (eq first (lsp-ltex-plus--live-connection)))
    (should (= 1 (length (ltex-plus-live-test--server-processes))))))

;;;; -- Turning the mode off ----------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-teardown-clears-and-keeps-the-server
    "Switching the mode off drops the diagnostics and leaves the JVM up.
Disabling the mode in one buffer must not stop the server the others
are using; and the mode is re-entrant, so turning it back on checks
again."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "teardown.md" "He go to school.\n"))))
    (with-current-buffer buffer
      (should (ltex-plus-live-diagnostics))
      (lsp-ltex-plus-mode -1)
      (should-not lsp-ltex-plus-mode)
      (should-not (ltex-plus-live-diagnostics)))
    (should (lsp-ltex-plus--live-connection))
    ;; Waiting for diagnostics rather than for a publish: closing makes
    ;; the server publish an empty list to clear the document, and when
    ;; the buffer reopens under the same URI that clear can arrive after
    ;; the reopen and be the first publish seen.  The real check follows.
    (with-current-buffer buffer
      (lsp-ltex-plus-mode 1)
      (ltex-plus-live-until (lambda () (ltex-plus-live-diagnostics))
                            "the check after re-enabling the mode"))))

(ltex-plus-live-deftest ltex-plus-live-test-the-shutdown-command-stops-the-server
    "`lsp-ltex-plus-shutdown-server' ends the process and the mode with it.
The protocol's two steps and then the exit; a server that ignored them
would be deleted after a grace period and show up here as a warning."
  (ltex-plus-live-test--setup)
  (let ((buffer (ltex-plus-live-open
                 (ltex-plus-live-write "shutdown.md" "Text.\n"))))
    (let ((inhibit-message t))
      (lsp-ltex-plus-shutdown-server))
    (should-not (lsp-ltex-plus--live-connection))
    (should-not (buffer-local-value 'lsp-ltex-plus-mode buffer))
    (ltex-plus-live-until
     (lambda () (null (ltex-plus-live-test--server-processes)))
     "the server process to end")))

;;;; -- The doctor ---------------------------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-the-doctor-checks-itself
    "The doctor's samples come back flagged, and its report is not checked.
The offline tests fabricate the diagnostics; only a real server shows
that the magic comments in the buffer do what the doctor relies on --
`enabled=false' keeping the report out of the check, and `language='
switching the language between one sample and the next.  Which mistakes
come back is the server's business and is not asserted."
  (ltex-plus-live-test--setup)
  (require 'lsp-ltex-plus-doctor)
  (let ((inhibit-message t))
    (lsp-ltex-plus-doctor))
  (with-current-buffer lsp-ltex-plus-doctor-buffer-name
    (push (current-buffer) ltex-plus-live--buffers)
    ;; Read the section afresh every time: the report is written again
    ;; when the handshake completes, and that builds new sections.
    (let ((first (lambda () (car lsp-ltex-plus-doctor--sections))))
      (ltex-plus-live-until
       (lambda () (plist-get (funcall first) :found))
       "the doctor's first sample to be flagged")
      ;; Nothing above the first sample: the report is paths and version
      ;; strings, and the magic comment on line one keeps it out.
      (should (= 0 (seq-count
                    (lambda (diagnostic)
                      (< (car (lsp-ltex-plus--diagnostic-region diagnostic))
                         (marker-position (plist-get (funcall first) :beg))))
                    lsp-ltex-plus--diagnostics)))
      ;; Once the handshake is done the report is written again, so the
      ;; version the binary reports is in the buffer to be copied into a
      ;; bug report.
      (ltex-plus-live-until
       (lambda ()
         (save-excursion
           (goto-char (point-min))
           (search-forward (ltex-plus-live-server-version) nil t)))
       "the report to name the server's version"))))

;;;; -- The server's own log file -----------------------------------------------

(ltex-plus-live-deftest ltex-plus-live-test-the-server-writes-the-log-file
    "`lsp-ltex-plus-server-log-file' makes the server tee the exchange.
The option is the server's own `--log-file', so nothing in Emacs writes
that file and nothing offline can show that it is written at all.  Three
claims need the real binary: that the argument survives the launcher
script and reaches the JVM, that the server -- not the client -- expands
`${PID}' in the name, and that what lands there is both directions of
the conversation, as the server's help promises, rather than one."
  (ltex-plus-live-test--setup)
  (let* ((directory (file-name-as-directory (make-temp-file "ltex-plus-live-log-" t)))
         (lsp-ltex-plus-server-log-file (concat directory "ltex-${PID}.log")))
    (unwind-protect
        (progn
          ;; Read when the server starts, so the server this test reads
          ;; the log of has to be one started after the option was set.
          (when (lsp-ltex-plus--live-connection)
            (let ((inhibit-message t)) (lsp-ltex-plus-shutdown-server)))
          (ltex-plus-live-open
           (ltex-plus-live-write "logged.md" "He go to school.\n"))
          (let ((file (ltex-plus-live-until
                       (lambda () (car (directory-files directory t "\\.log\\'")))
                       "the server to create its log file")))
            ;; A client that had expanded the name itself would leave the
            ;; literal `${PID}' here, and the file would still exist.
            (should (string-match-p "/ltex-[0-9]+\\.log\\'" file))
            (let ((contents
                   (ltex-plus-live-until
                    (lambda ()
                      (let ((text (with-temp-buffer
                                    (insert-file-contents file)
                                    (buffer-string))))
                        (and (string-match-p "textDocument/didOpen" text)
                             (string-match-p "textDocument/publishDiagnostics" text)
                             text)))
                    "both directions of the conversation to reach the log file")))
              ;; The payloads are there too, which is the whole point of
              ;; the file and the reason it is not the events buffer.
              (should (string-match-p "He go to school" contents)))))
      ;; Leave no server writing into a directory about to be deleted.
      (when (lsp-ltex-plus--live-connection)
        (let ((inhibit-message t)) (lsp-ltex-plus-shutdown-server)))
      (delete-directory directory t))))

;; Shut the server down once, however the run ended.
(add-hook 'kill-emacs-hook #'ltex-plus-live-teardown)

(provide 'ltex-plus-live-test)
;;; ltex-plus-live-test.el ends here
