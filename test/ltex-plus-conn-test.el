;;; ltex-plus-conn-test.el --- The connection layer, offline -*- lexical-binding: t; -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; What can be asserted about the connection without a server: how a
;; file name becomes a URI and comes back, what the `initialize' request
;; carries, and how the executable is found -- and then, against the fake
;; server in `ltex-plus-fake-server.el', the handshake, the ready queue
;; and the shutdown sequence.  No real server process is ever started.

;;; Code:

(require 'ltex-plus-test-helper)
(require 'ltex-plus-fake-server)

;;;; -- URIs -------------------------------------------------------------------

(ert-deftest ltex-plus-conn-test-uri-escapes-the-way-other-clients-do ()
  "The URI form is the one the rest of the LSP world produces."
  (should (equal (lsp-ltex-plus--path-to-uri "/tmp/with space/ü.tex")
                 "file:///tmp/with%20space/%C3%BC.tex")))

(ert-deftest ltex-plus-conn-test-uri-for-a-directory-has-no-trailing-slash ()
  "A directory's URI drops the trailing slash, as a workspace folder should."
  (should (equal (lsp-ltex-plus--path-to-uri "/tmp/project/")
                 "file:///tmp/project")))

;;;; -- The initialize request -------------------------------------------------

(defun ltex-plus-conn-test--params ()
  "Return the `initialize' parameters for a throwaway root."
  (lsp-ltex-plus--initialize-params "/tmp/ltex-plus-conn-test/"))

(ert-deftest ltex-plus-conn-test-initialize-opts-into-the-custom-capability ()
  "The one custom capability the server gates its configuration pulls on.
Without it the server checks a document once and never again after an
edit; see CLAUDE.md, \"Two config-pull requests\"."
  (let ((options (plist-get (ltex-plus-conn-test--params) :initializationOptions)))
    (should (eq t (plist-get (plist-get options :customCapabilities)
                             :workspaceSpecificConfiguration)))))

(ert-deftest ltex-plus-conn-test-initialize-names-this-emacs-and-the-root ()
  "The server learns the client's process id and where it was started."
  (let ((params (ltex-plus-conn-test--params)))
    (should (= (plist-get params :processId) (emacs-pid)))
    (should (equal (plist-get params :rootUri) "file:///tmp/ltex-plus-conn-test"))
    (let ((folders (plist-get params :workspaceFolders)))
      (should (vectorp folders))
      (should (= 1 (length folders)))
      (should (equal (plist-get (aref folders 0) :uri) (plist-get params :rootUri)))
      (should (equal (plist-get (aref folders 0) :name) "ltex-plus-conn-test")))))

(ert-deftest ltex-plus-conn-test-initialize-lets-the-server-pull-configuration ()
  "The workspace capabilities the two configuration pulls rely on are declared."
  (let ((workspace (plist-get (plist-get (ltex-plus-conn-test--params) :capabilities)
                              :workspace)))
    (should (eq t (plist-get workspace :configuration)))
    (should (eq t (plist-get workspace :workspaceFolders)))))

(ert-deftest ltex-plus-conn-test-initialize-carries-the-trace-setting ()
  "`lsp-ltex-plus-trace-server' goes out as the protocol's `trace' field."
  (let ((lsp-ltex-plus-trace-server "messages"))
    (should (equal (plist-get (ltex-plus-conn-test--params) :trace) "messages"))))

;;;; -- Finding the executable -------------------------------------------------

(defmacro ltex-plus-conn-test--with-binary (name &rest body)
  "Run BODY with an executable NAME in a fresh directory bound to `dir'.
`exec-path' holds only that directory, so a real `ltex-ls-plus' on this
machine cannot be found instead."
  (declare (indent 1) (debug t))
  `(let* ((dir (file-name-as-directory (make-temp-file "ltex-plus-bin-" t)))
          (exec-path (list dir)))
     (unwind-protect
         (progn
           (make-directory (file-name-directory (expand-file-name ,name dir)) t)
           (with-temp-file (expand-file-name ,name dir) (insert "#!/bin/sh\n"))
           (set-file-modes (expand-file-name ,name dir) #o755)
           ,@body)
       (delete-directory dir t))))

(ert-deftest ltex-plus-conn-test-executable-is-found-on-exec-path ()
  "The default setting is a bare name, looked up on `exec-path'."
  (ltex-plus-conn-test--with-binary "ltex-ls-plus"
    (let ((lsp-ltex-plus-ls-plus-executable "ltex-ls-plus")
          (lsp-ltex-plus-ltex-ls-path nil))
      (should (equal (lsp-ltex-plus--server-command)
                     (list (expand-file-name "ltex-ls-plus" dir)))))))

(ert-deftest ltex-plus-conn-test-an-absolute-executable-is-used-as-given ()
  "An absolute file name is not searched for anywhere."
  (ltex-plus-conn-test--with-binary "my-ltex"
    (let ((lsp-ltex-plus-ls-plus-executable (expand-file-name "my-ltex" dir))
          (exec-path nil))
      (should (equal (lsp-ltex-plus--server-command)
                     (list (expand-file-name "my-ltex" dir)))))))

(ert-deftest ltex-plus-conn-test-ltex-ls-path-supplies-a-bin-directory ()
  "`lsp-ltex-plus-ltex-ls-path' names the server's root; its `bin' is tried.
This is what the setting means in the VS Code extension, and what a
user who unpacked a release somewhere expects it to do here."
  (ltex-plus-conn-test--with-binary "bin/ltex-ls-plus"
    (let ((lsp-ltex-plus-ls-plus-executable "ltex-ls-plus")
          (lsp-ltex-plus-ltex-ls-path (directory-file-name dir))
          (exec-path nil))
      (should (equal (lsp-ltex-plus--server-command)
                     (list (expand-file-name "bin/ltex-ls-plus" dir)))))))

(ert-deftest ltex-plus-conn-test-a-missing-executable-names-the-setting ()
  "When nothing is found the error says which setting to fix."
  (let ((lsp-ltex-plus-ls-plus-executable "no-such-ltex-ls-plus")
        (lsp-ltex-plus-ltex-ls-path nil)
        (exec-path nil))
    (let ((err (should-error (lsp-ltex-plus--server-command) :type 'user-error)))
      (should (string-match-p "lsp-ltex-plus-ls-plus-executable" (cadr err))))))

(ert-deftest ltex-plus-conn-test-java-path-becomes-java-home ()
  "`lsp-ltex-plus-java-home' reaches the launcher script as `JAVA_HOME'."
  (let ((lsp-ltex-plus-java-home "/opt/java/"))
    (should (member "JAVA_HOME=/opt/java" (lsp-ltex-plus--process-environment))))
  (let ((lsp-ltex-plus-java-home nil))
    (should-not (seq-find (lambda (entry) (string-prefix-p "JAVA_HOME=" entry))
                          (seq-difference (lsp-ltex-plus--process-environment)
                                          process-environment)))))

(ert-deftest ltex-plus-conn-test-heap-sizes-reach-the-launcher-as-java-opts ()
  "A heap setting goes to the launcher as -Xms or -Xmx in JAVA_OPTS; unset, nothing does.
The server never read them from the settings object; the launcher
script hands JAVA_OPTS to the JVM.  With both settings nil the
environment is untouched, so the JVM keeps its own default -- a fixed
cap of 512 MB, once the documented default, stops a server from loading
a second language.  A JAVA_OPTS the user already has comes after ours,
so a flag of theirs wins."
  (let ((clean (seq-remove (lambda (entry) (string-prefix-p "JAVA_OPTS=" entry))
                           process-environment)))
    (let ((lsp-ltex-plus-java-initial-heap nil)
          (lsp-ltex-plus-java-max-heap nil)
          (process-environment clean))
      (should (equal (lsp-ltex-plus--process-environment) clean)))
    (let ((lsp-ltex-plus-java-initial-heap nil)
          (lsp-ltex-plus-java-max-heap 2048)
          (process-environment clean))
      (should (member "JAVA_OPTS=-Xmx2048m" (lsp-ltex-plus--process-environment))))
    (let ((lsp-ltex-plus-java-initial-heap 128)
          (lsp-ltex-plus-java-max-heap 2048)
          (process-environment clean))
      (should (member "JAVA_OPTS=-Xms128m -Xmx2048m" (lsp-ltex-plus--process-environment))))
    (let ((lsp-ltex-plus-java-initial-heap 64)
          (lsp-ltex-plus-java-max-heap 512)
          (process-environment (cons "JAVA_OPTS=-Dfoo=bar" clean)))
      (should (member "JAVA_OPTS=-Xms64m -Xmx512m -Dfoo=bar"
                      (lsp-ltex-plus--process-environment))))))

;;;; -- Session state ----------------------------------------------------------

(ert-deftest ltex-plus-conn-test-events-buffer-initargs-suit-this-jsonrpc ()
  "The events buffer is configured with an initarg this jsonrpc accepts.
Emacs 29's jsonrpc refuses `:events-buffer-config' as an invalid slot;
Emacs 30's deprecates the older initarg with a warning.  Whichever this
Emacs has, a connection can be made with what the probe chose."
  (let* ((initargs (lsp-ltex-plus--events-buffer-initargs 0))
         (conn (apply #'make-instance 'jsonrpc-process-connection
                      :name "ltex-plus-probe"
                      :process (lambda ()
                                 (make-pipe-process :name "ltex-plus-probe" :noquery t))
                      initargs)))
    (unwind-protect
        (should (memq (car initargs)
                      '(:events-buffer-config :events-buffer-scrollback-size)))
      (delete-process (jsonrpc--process conn)))))

(ert-deftest ltex-plus-conn-test-the-events-buffer-records-nothing-by-default ()
  "The default settings ask jsonrpc for a size of zero, in the short format.
A grammar checker sends the whole document on every pause in typing, so
the wire record is off unless the user asks for it."
  (should (equal lsp-ltex-plus-events-buffer-size 0))
  (should (equal lsp-ltex-plus-events-buffer-format 'short))
  (let ((initargs (lsp-ltex-plus--events-buffer-initargs
                   lsp-ltex-plus-events-buffer-size
                   lsp-ltex-plus-events-buffer-format)))
    (pcase (car initargs)
      (:events-buffer-config
       (should (equal (cadr initargs) '(:size 0 :format short))))
      (:events-buffer-scrollback-size
       ;; Emacs 29 takes a size and no format.
       (should (equal (cadr initargs) 0))))))

(ert-deftest ltex-plus-conn-test-the-format-reaches-jsonrpc ()
  "A format of `full\=' is passed on where this jsonrpc understands one."
  (let ((initargs (lsp-ltex-plus--events-buffer-initargs 200000 'full)))
    (when (eq (car initargs) :events-buffer-config)
      (should (equal (cadr initargs) '(:size 200000 :format full))))))

(ert-deftest ltex-plus-conn-test-the-server-log-file-is-asked-for ()
  "`lsp-ltex-plus-server-log-file\=' becomes the server's own --log-file.
Nil adds nothing, and the name is passed as written so that the server
can expand its own `${PID}\='."
  (let ((lsp-ltex-plus-ls-plus-executable (or (executable-find "true") "/bin/true")))
    (let ((lsp-ltex-plus-server-log-file nil))
      (should (equal (length (lsp-ltex-plus--server-command)) 1)))
    (let ((lsp-ltex-plus-server-log-file "/tmp/ltex-${PID}.log"))
      (should (equal (cadr (lsp-ltex-plus--server-command))
                     "--log-file=/tmp/ltex-${PID}.log")))))

(ert-deftest ltex-plus-conn-test-no-connection-is-not-live ()
  "With nothing started there is no live connection to reuse."
  (let ((lsp-ltex-plus--connection nil))
    (should-not (lsp-ltex-plus--live-connection))))

(ert-deftest ltex-plus-conn-test-a-remote-directory-is-not-a-root ()
  "The server runs locally, so a remote directory cannot be its root."
  (should (equal (lsp-ltex-plus--local-directory "/ssh:host:/home/me/")
                 temporary-file-directory))
  (should (equal (lsp-ltex-plus--local-directory temporary-file-directory)
                 (file-name-as-directory (expand-file-name temporary-file-directory)))))

;;;; -- The handshake, against the fake ---------------------------------------

(ert-deftest ltex-plus-conn-test-handshake-completes ()
  "The client initializes, records what the server said, and says `initialized'."
  (ltex-plus-fake-with-connection
    (let ((conn (ltex-plus-fake-ready-connection)))
      (should (equal (plist-get (lsp-ltex-plus--connection-server-info conn) :name)
                     "ltex-ls-plus"))
      (should (= 1 (plist-get (lsp-ltex-plus--connection-capabilities conn)
                              :textDocumentSync)))
      (should (= 1 (length (ltex-plus-fake-received 'initialized))))
      ;; What actually went over the wire carried the opt-in.
      (let ((sent (car (ltex-plus-fake-received 'initialize))))
        (should (eq t (plist-get (plist-get (plist-get sent :initializationOptions)
                                            :customCapabilities)
                                 :workspaceSpecificConfiguration)))))))

(ert-deftest ltex-plus-conn-test-work-waits-for-the-handshake ()
  "A thunk queued before the reply runs after it; one queued after runs at once.
Queued thunks keep their order, and the after-initialize hook runs
before any of them, so configuration is pushed before documents open."
  (ltex-plus-fake-with-connection
    (let ((order nil))
      (let ((lsp-ltex-plus--after-initialize-functions
             (list (lambda (_conn) (push 'hook order)))))
        (let ((conn (lsp-ltex-plus--ensure-connection)))
          (lsp-ltex-plus--when-ready conn (lambda () (push 'first order)))
          (lsp-ltex-plus--when-ready conn (lambda () (push 'second order)))
          (should-not order)
          (ltex-plus-fake-wait-for (lambda () (lsp-ltex-plus--connection-ready conn)))
          (should (equal (reverse order) '(hook first second)))
          (lsp-ltex-plus--when-ready conn (lambda () (push 'third order)))
          (should (eq (car order) 'third)))))))

(ert-deftest ltex-plus-conn-test-configuration-is-pushed-after-the-handshake ()
  "The global settings go out as didChangeConfiguration right after `initialized'.
Before any document opens: it is what the server checks against until
its first pull, and the server was seen to need it.  The values are the
global ones, since the push names no document."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Text.\n"
      (with-current-buffer buffer (setq-local lsp-ltex-plus-language "de-DE"))
      (lsp-ltex-plus--open-document buffer)
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (should (equal (mapcar #'car (reverse ltex-plus-fake-received))
                     '(initialize initialized workspace/didChangeConfiguration
                                  textDocument/didOpen)))
      (let ((settings (plist-get (car (ltex-plus-fake-received
                                       'workspace/didChangeConfiguration))
                                 :settings)))
        (should (equal (plist-get (plist-get settings :ltex) :language)
                       (default-value 'lsp-ltex-plus-language)))))))

(ert-deftest ltex-plus-conn-test-pushing-without-a-server-is-a-no-op ()
  "With no server running there is nobody to push to, and nothing signals."
  (let ((lsp-ltex-plus--connection nil))
    (should-not (lsp-ltex-plus--push-configuration))))

(ert-deftest ltex-plus-conn-test-the-connection-is-reused-while-it-lives ()
  "A second buffer asking for the server gets the same connection."
  (ltex-plus-fake-with-connection
    (let ((conn (ltex-plus-fake-ready-connection)))
      (with-temp-buffer
        (should (eq (lsp-ltex-plus--ensure-connection) conn))))))

(ert-deftest ltex-plus-conn-test-shutdown-follows-the-protocol ()
  "Stopping sends `shutdown' then `exit', ends the process, and forgets it."
  (ltex-plus-fake-with-connection
    (let ((conn (ltex-plus-fake-ready-connection))
          (closed nil))
      (let ((lsp-ltex-plus--after-shutdown-functions
             (list (lambda (c) (setq closed c)))))
        (lsp-ltex-plus--shutdown-connection)
        (should (= 1 (length (ltex-plus-fake-received 'shutdown))))
        (should (= 1 (length (ltex-plus-fake-received 'exit))))
        (should-not (jsonrpc-running-p conn))
        (should-not (lsp-ltex-plus--live-connection))
        (should (eq closed conn))))))

(ert-deftest ltex-plus-conn-test-a-server-that-refuses-shutdown-is-still-ended ()
  "A `shutdown' answered with an error is reported, and the process ended anyway.
The user asked for the server to stop; a server that will not agree is
stopped regardless, and told about rather than silently ignored."
  (ltex-plus-fake-with-connection
    (let ((conn (ltex-plus-fake-ready-connection))
          (ltex-plus-fake-refuse-shutdown t)
          (said nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
        (lsp-ltex-plus--shutdown-connection))
      (should (= 1 (length (ltex-plus-fake-received 'shutdown))))
      (should (= 1 (length (ltex-plus-fake-received 'exit))))
      (should-not (jsonrpc-running-p conn))
      (should-not (lsp-ltex-plus--live-connection))
      (should (seq-some (lambda (m) (string-match-p "did not answer" m)) said)))))

(ert-deftest ltex-plus-conn-test-a-dead-server-is-replaced ()
  "After the process ends, the next request for a connection starts a new one."
  (ltex-plus-fake-with-connection
    (let ((first (ltex-plus-fake-ready-connection)))
      (lsp-ltex-plus--shutdown-connection)
      (ltex-plus-fake-start)
      (let ((second (ltex-plus-fake-ready-connection)))
        (should-not (eq first second))
        (should (lsp-ltex-plus--connection-ready second))))))

(ert-deftest ltex-plus-conn-test-an-unknown-request-is-refused-properly ()
  "A request this client does not implement gets the protocol's own refusal.
Method-not-found is -32601; an internal error would tell the server the
client is broken rather than merely limited."
  (ltex-plus-fake-with-connection
    (ltex-plus-fake-ready-connection)
    (let ((err (should-error (jsonrpc-request ltex-plus-fake-peer 'ltex/noSuchThing nil
                                              :timeout 2)
                             :type 'jsonrpc-error)))
      (should (= -32601 (alist-get 'jsonrpc-error-code (cdr err)))))))

(ert-deftest ltex-plus-conn-test-show-message-reaches-the-user ()
  "`window/showMessage' is shown; `window/logMessage' is only logged."
  (ltex-plus-fake-with-connection
    (ltex-plus-fake-ready-connection)
    (let ((shown nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) shown))))
        (jsonrpc-notify ltex-plus-fake-peer 'window/showMessage
                        '(:type 3 :message "Hello from the server"))
        (jsonrpc-notify ltex-plus-fake-peer 'window/logMessage
                        '(:type 3 :message "Only for the log"))
        (ltex-plus-fake-wait-for (lambda () shown)))
      (should (equal shown '("[ltex-ls-plus] Hello from the server"))))))

(ert-deftest ltex-plus-conn-test-the-stderr-name-belongs-to-the-running-server ()
  "The earlier stderr buffer is renamed, and only the last one is kept.
Without that, `jsonrpc' would give the new server's buffer a random
number and leave the plain name on the first server's log."
  (let ((plain " *ltex-plus-test stderr*")
        (previous " *ltex-plus-test stderr* (previous)"))
    (unwind-protect
        (progn
          (with-current-buffer (get-buffer-create plain) (insert "first"))
          (lsp-ltex-plus--set-aside-stderr-buffer "ltex-plus-test")
          (should-not (get-buffer plain))
          (should (equal "first" (with-current-buffer previous (buffer-string))))
          (with-current-buffer (get-buffer-create plain) (insert "second"))
          (lsp-ltex-plus--set-aside-stderr-buffer "ltex-plus-test")
          (should-not (get-buffer plain))
          (should (equal "second" (with-current-buffer previous (buffer-string))))
          (should (= 1 (seq-count (lambda (b) (string-prefix-p previous (buffer-name b)))
                                  (buffer-list))))
          ;; With nothing to set aside, nothing happens.
          (lsp-ltex-plus--set-aside-stderr-buffer "ltex-plus-test")
          (should (equal "second" (with-current-buffer previous (buffer-string)))))
      (dolist (name (list plain previous))
        (when (get-buffer name) (kill-buffer name))))))

(ert-deftest ltex-plus-conn-test-an-error-message-goes-to-warnings ()
  "A `window/showMessage' of type Error is a warning, every time it comes."
  (ltex-plus-fake-with-connection
    (ltex-plus-fake-ready-connection)
    (let ((warnings nil))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (type message &optional level &rest _)
                   (push (list type message level) warnings))))
        (dotimes (_ 2)
          (jsonrpc-notify ltex-plus-fake-peer 'window/showMessage
                          '(:type 1 :message "The check was rejected")))
        (ltex-plus-fake-wait-for (lambda () (= 2 (length warnings)))))
      (should (equal warnings
                     (make-list 2 '(lsp-ltex-plus
                                    "ltex-ls-plus: The check was rejected"
                                    :error)))))))

;;;; -- Documents ---------------------------------------------------------------

(defmacro ltex-plus-conn-test--with-open-file (var contents &rest body)
  "Run BODY with VAR bound to a buffer visiting a `.rst' file of CONTENTS.
The buffer is in `rst-mode', a built-in mode the table maps to
\"restructuredtext\", so the language id is one the real server would
receive.  Not `.tex': visiting one runs `latexenc' coding detection,
which fails in a batch Emacs."
  (declare (indent 2) (debug (symbolp form body)))
  `(ltex-plus-test-with-project (list (cons "note.rst" ,contents))
     (let ((,var (ltex-plus-test-visit (project-file "note.rst"))))
       (with-current-buffer ,var (rst-mode))
       ,@body)))

(ert-deftest ltex-plus-conn-test-opening-sends-the-document ()
  "`didOpen' carries the URI, the language id, version 1 and the whole text."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Hello teh world.\n"
      (lsp-ltex-plus--open-document buffer)
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (let* ((sent (plist-get (car (ltex-plus-fake-received 'textDocument/didOpen))
                              :textDocument))
             (uri (plist-get sent :uri)))
        (should (equal uri (lsp-ltex-plus--path-to-uri (buffer-file-name buffer))))
        (should (equal (plist-get sent :languageId) "restructuredtext"))
        (should (= 1 (plist-get sent :version)))
        (should (equal (plist-get sent :text) "Hello teh world.\n"))
        (should (eq (lsp-ltex-plus--buffer-for-uri uri) buffer))
        (should (lsp-ltex-plus--document-open-p buffer))))))

(ert-deftest ltex-plus-conn-test-opening-waits-for-the-handshake ()
  "A buffer opened while the server starts is sent after `initialized'."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Text.\n"
      (lsp-ltex-plus--open-document buffer)
      (should-not (lsp-ltex-plus--document-open-p buffer))
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (should (equal (mapcar #'car (reverse ltex-plus-fake-received))
                     '(initialize initialized workspace/didChangeConfiguration
                                  textDocument/didOpen))))))

(ert-deftest ltex-plus-conn-test-opening-twice-sends-once ()
  "A second open of the same buffer is a no-op."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Text.\n"
      (lsp-ltex-plus--open-document buffer)
      (lsp-ltex-plus--open-document buffer)
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (lsp-ltex-plus--open-document buffer)
      (accept-process-output nil 0.2)
      (should (= 1 (length (ltex-plus-fake-received 'textDocument/didOpen)))))))

(ert-deftest ltex-plus-conn-test-killing-the-buffer-closes-the-document ()
  "Killing an open buffer sends `didClose' and drops it from the table."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Text.\n"
      (lsp-ltex-plus--open-document buffer)
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (let ((uri (lsp-ltex-plus--buffer-uri buffer)))
        (kill-buffer buffer)
        (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didClose)))
        (should (equal (plist-get (plist-get (car (ltex-plus-fake-received
                                                   'textDocument/didClose))
                                             :textDocument)
                                  :uri)
                       uri))
        (should-not (lsp-ltex-plus--buffer-for-uri uri))))))

(ert-deftest ltex-plus-conn-test-closing-an-unopened-buffer-is-harmless ()
  "Closing a buffer the server never heard of sends nothing."
  (ltex-plus-fake-with-connection
    (ltex-plus-fake-ready-connection)
    (with-temp-buffer
      (lsp-ltex-plus--close-document)
      (accept-process-output nil 0.1)
      (should-not (ltex-plus-fake-received 'textDocument/didClose)))))

(ert-deftest ltex-plus-conn-test-a-dead-server-forgets-its-documents ()
  "When the process ends, no buffer is left believing it is open."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Text.\n"
      (lsp-ltex-plus--open-document buffer)
      (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
      (let ((conn lsp-ltex-plus--connection))
        (ltex-plus-fake-stop)
        (ltex-plus-fake-wait-for (lambda () (not (jsonrpc-running-p conn)))))
      (should-not (lsp-ltex-plus--document-open-p buffer))
      (should (zerop (hash-table-count lsp-ltex-plus--documents))))))

(ert-deftest ltex-plus-conn-test-a-long-accented-document-arrives-intact ()
  "A document with accents survives however the stream is chunked.
jsonrpc decodes nothing itself -- the process's coding system does, so
a connection opened as `binary\=' mangles a character that a chunk
boundary falls inside.  It takes both to show the fault: accents, and a
document long enough to be split, which is why it survived every test
here until the doctor's own buffer went through the fake, and then only
on the machines where the split fell in the wrong place.

This cannot fail on an Emacs whose jsonrpc decodes for itself (1.0.29,
Emacs 32): it is a guard for 29.1 to 30.2, where the process is asked
to do it and a connection opened as binary hands jsonrpc raw bytes --
\"unable to decode byte 0xc1\" is what that looks like from inside
`json-parse-buffer\='."
  (let ((text (mapconcat #'identity
                         (make-list 200 "Fatigué des fautes d'ortographe ? \
Müde von dummen Rechtschreibfelern? Naïve café, jamás, größer.")
                         "\n")))
    (should (> (string-bytes text) 8192))
    (ltex-plus-conn-test--with-open-document buffer text
      (let* ((params (car (ltex-plus-fake-received 'textDocument/didOpen)))
             (sent (plist-get (plist-get params :textDocument) :text)))
        (should (equal sent text))))))

(ert-deftest ltex-plus-conn-test-language-id-comes-from-the-table ()
  "A listed mode sends its id; an unlisted one is sent as plain text."
  (with-temp-buffer
    (latex-mode)
    (should (equal (lsp-ltex-plus--language-id) "latex")))
  (with-temp-buffer
    (fundamental-mode)
    (should (equal (lsp-ltex-plus--language-id) "plaintext"))))

(define-derived-mode ltex-plus-conn-test-notes-mode rst-mode "TestNotes"
  "A mode derived from a listed one, as a user's own notes mode would be.")

(ert-deftest ltex-plus-conn-test-a-derived-mode-inherits-the-nearest-id ()
  "A derived mode is sent under the id of its nearest listed ancestor.
`rst-mode' derives from `text-mode' and both are listed, so this also
pins that the chain is walked from the mode outwards: the answer is
\"restructuredtext\", not the \"plaintext\" of the farther ancestor."
  (with-temp-buffer
    (ltex-plus-conn-test-notes-mode)
    (should (equal (lsp-ltex-plus--language-id) "restructuredtext"))))

(ert-deftest ltex-plus-conn-test-a-derived-mode-is-not-registered ()
  "A mode that inherits an id is known, so nothing is pushed or asked.
Registering it would freeze \"plaintext\" into the table and shadow the
id it inherits for the rest of the session."
  (let ((lsp-ltex-plus-major-modes (copy-sequence lsp-ltex-plus-major-modes)))
    (with-temp-buffer
      (ltex-plus-conn-test-notes-mode)
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (error "The user was asked for a language id"))))
        (lsp-ltex-plus--register-major-mode t))
      (should-not (assq major-mode lsp-ltex-plus-major-modes))
      (should (equal (lsp-ltex-plus--language-id) "restructuredtext")))))

(ert-deftest ltex-plus-conn-test-an-unrelated-mode-is-still-registered ()
  "A mode with no listed ancestor keeps the old behaviour: plain text."
  (let ((lsp-ltex-plus-major-modes (copy-sequence lsp-ltex-plus-major-modes)))
    (with-temp-buffer
      (fundamental-mode)
      (lsp-ltex-plus--register-major-mode nil)
      (should (equal (assq major-mode lsp-ltex-plus-major-modes)
                     (list major-mode "plaintext" nil))))))

;;;; -- Edits ------------------------------------------------------------------

(defmacro ltex-plus-conn-test--with-open-document (var contents &rest body)
  "Run BODY with VAR bound to a buffer of CONTENTS that is open on the fake.
Waits for the `didOpen' so BODY starts from a quiet wire, with a short
change delay in force."
  (declare (indent 2) (debug (symbolp form body)))
  `(ltex-plus-fake-with-connection
     (ltex-plus-conn-test--with-open-file ,var ,contents
       (let ((lsp-ltex-plus-idle-delay 0.1))
         (lsp-ltex-plus--open-document ,var)
         (ltex-plus-fake-wait-for
          (lambda () (ltex-plus-fake-received 'textDocument/didOpen)))
         ,@body))))

(ert-deftest ltex-plus-conn-test-a-burst-of-edits-is-sent-once ()
  "Edits inside the delay coalesce into one full-text `didChange'.
The version goes up by one, and the text sent is the buffer as it is
when the burst ends, not as it was at the first keystroke."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert "Two.")
      (insert " Three.")
      (insert "\n"))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didChange)))
    (accept-process-output nil 0.3)
    (let ((sent (ltex-plus-fake-received 'textDocument/didChange)))
      (should (= 1 (length sent)))
      (should (= 2 (plist-get (plist-get (car sent) :textDocument) :version)))
      (should (equal (plist-get (aref (plist-get (car sent) :contentChanges) 0) :text)
                     "One.\nTwo. Three.\n")))))

(ert-deftest ltex-plus-conn-test-each-pause-bumps-the-version ()
  "Two bursts separated by a pause are two sends, versions 2 and 3."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer (goto-char (point-max)) (insert "Two.\n"))
    (ltex-plus-fake-wait-for (lambda () (= 1 (length (ltex-plus-fake-received
                                                       'textDocument/didChange)))))
    (with-current-buffer buffer (goto-char (point-max)) (insert "Three.\n"))
    (ltex-plus-fake-wait-for (lambda () (= 2 (length (ltex-plus-fake-received
                                                       'textDocument/didChange)))))
    (should (equal (mapcar (lambda (p) (plist-get (plist-get p :textDocument) :version))
                           (ltex-plus-fake-received 'textDocument/didChange))
                   '(2 3)))))

(ert-deftest ltex-plus-conn-test-saving-sends-pending-edits-then-didsave ()
  "A save flushes what is pending first, so the server checks the saved text."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert "Two.\n")
      (let ((inhibit-message t)) (save-buffer)))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didSave)))
    (let ((methods (mapcar #'car (reverse ltex-plus-fake-received))))
      (should (equal (seq-filter (lambda (m) (memq m '(textDocument/didChange
                                                      textDocument/didSave)))
                                 methods)
                     '(textDocument/didChange textDocument/didSave))))))

(ert-deftest ltex-plus-conn-test-check-buffer-sends-unchanged-text ()
  "`lsp-ltex-plus-check-buffer' sends the text with no edit pending."
  (ltex-plus-conn-test--with-open-document buffer "Now teh end.\n"
    (should (lsp-ltex-plus-check-buffer buffer))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didChange)))
    (let ((sent (car (ltex-plus-fake-received 'textDocument/didChange))))
      (should (= 2 (plist-get (plist-get sent :textDocument) :version)))
      (should (equal (plist-get (aref (plist-get sent :contentChanges) 0) :text)
                     "Now teh end.\n")))
    (should-not (buffer-modified-p buffer))))

(ert-deftest ltex-plus-conn-test-check-buffer-takes-a-pending-edit-along ()
  "A pending edit goes out with the check, and is not sent a second time."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert "Two.\n")
      (lsp-ltex-plus-check-buffer))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didChange)))
    (accept-process-output nil 0.3)
    (let ((sent (ltex-plus-fake-received 'textDocument/didChange)))
      (should (= 1 (length sent)))
      (should (equal (plist-get (aref (plist-get (car sent) :contentChanges) 0) :text)
                     "One.\nTwo.\n")))))

(ert-deftest ltex-plus-conn-test-check-buffer-in-an-unchecked-buffer ()
  "In a buffer the package does not check, nothing is sent.
Called from code, the answer is nil; called interactively, an error."
  (with-temp-buffer
    (should-not (lsp-ltex-plus-check-buffer))
    (should-error (lsp-ltex-plus-check-buffer nil t) :type 'user-error)))

(ert-deftest ltex-plus-conn-test-check-buffer-while-comint-is-busy ()
  "A buffer whose region function says there is no document sends nothing.
Sending would replace the document with empty text."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer
      (setq-local lsp-ltex-plus--document-region-function #'ignore)
      (should-not (lsp-ltex-plus-check-buffer))
      (should-error (lsp-ltex-plus-check-buffer nil t) :type 'user-error))
    (accept-process-output nil 0.3)
    (should-not (ltex-plus-fake-received 'textDocument/didChange))))

(ert-deftest ltex-plus-conn-test-closing-drops-a-pending-edit ()
  "Killing the buffer inside the delay sends `didClose' and no `didChange'."
  (ltex-plus-conn-test--with-open-document buffer "One.\n"
    (with-current-buffer buffer (goto-char (point-max)) (insert "Two.\n"))
    (kill-buffer buffer)
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didClose)))
    (accept-process-output nil 0.3)
    (should-not (ltex-plus-fake-received 'textDocument/didChange))))

(ert-deftest ltex-plus-conn-test-the-fake-rechecks-what-it-was-sent ()
  "The fake publishes for the text it holds, which is the full text sent.
This pins the fixture the diagnostics tests will rely on."
  (ltex-plus-conn-test--with-open-document buffer "Fine.\n"
    (with-current-buffer buffer (goto-char (point-max)) (insert "Now teh end.\n"))
    (ltex-plus-fake-wait-for (lambda () (ltex-plus-fake-received 'textDocument/didChange)))
    (should (equal (cdr (assoc (lsp-ltex-plus--buffer-uri buffer) ltex-plus-fake-documents))
                   (cons 2 "Fine.\nNow teh end.\n")))
    (should (= 1 (length (ltex-plus-fake-diagnostics "Fine.\nNow teh end.\n"))))))

;;;; -- Positions --------------------------------------------------------------

(defmacro ltex-plus-conn-test--in-buffer (contents &rest body)
  "Run BODY in a temporary buffer holding CONTENTS."
  (declare (indent 1) (debug t))
  `(with-temp-buffer
     (insert ,contents)
     ,@body))

(ert-deftest ltex-plus-conn-test-positions-count-utf16-units ()
  "A character outside the BMP is two code units, and text after it lands right.
The buffer is \"ab\" then \"cd😀ef\"; the emoji at point 6 is two
units, so character 4 on line 1 is the `e' at point 7."
  (ltex-plus-conn-test--in-buffer "ab\ncd😀ef\n"
    (should (= 4 (lsp-ltex-plus--position-to-point '(:line 1 :character 0))))
    (should (= 6 (lsp-ltex-plus--position-to-point '(:line 1 :character 2))))
    (should (= 7 (lsp-ltex-plus--position-to-point '(:line 1 :character 4))))
    (should (= 8 (lsp-ltex-plus--position-to-point '(:line 1 :character 5))))
    ;; And back.
    (should (equal (lsp-ltex-plus--point-to-position 7) '(:line 1 :character 4)))
    (should (equal (lsp-ltex-plus--point-to-position 1) '(:line 0 :character 0)))
    (should (equal (lsp-ltex-plus--point-to-position 9) '(:line 1 :character 6)))))

(ert-deftest ltex-plus-conn-test-positions-past-the-end-are-clamped ()
  "A line or character the buffer does not have gives the nearest end.
The server checks the text it was last sent; the buffer may already be
shorter, and a position must never signal."
  (ltex-plus-conn-test--in-buffer "ab\ncd\n"
    (should (= 6 (lsp-ltex-plus--position-to-point '(:line 1 :character 40))))
    (should (= 7 (lsp-ltex-plus--position-to-point '(:line 9 :character 0))))))

(ert-deftest ltex-plus-conn-test-positions-ignore-narrowing ()
  "Positions are relative to the whole buffer, which is what the server holds."
  (ltex-plus-conn-test--in-buffer "ab\ncd\nef\n"
    (narrow-to-region 4 6)
    (should (= 7 (lsp-ltex-plus--position-to-point '(:line 2 :character 0))))
    (should (equal (lsp-ltex-plus--point-to-position 7) '(:line 2 :character 0)))))

(ert-deftest ltex-plus-conn-test-positions-are-relative-to-the-document-region ()
  "With a region as the document, line 0 starts at the region and columns count from it.
The buffer is \"out\\n$ teh end\\nmore\"; the region starts after the
prompt, so document (0, 0) is the `t' at point 7 and document (1, 0) is
the `m' on the next line."
  (ltex-plus-conn-test--in-buffer "out\n$ teh end\nmore"
    (setq lsp-ltex-plus--document-region-function (lambda () (cons 7 (point-max))))
    (should (equal (lsp-ltex-plus--document-text) "teh end\nmore"))
    (should (= 7 (lsp-ltex-plus--position-to-point '(:line 0 :character 0))))
    (should (= 10 (lsp-ltex-plus--position-to-point '(:line 0 :character 3))))
    (should (= 15 (lsp-ltex-plus--position-to-point '(:line 1 :character 0))))
    (should (= 19 (lsp-ltex-plus--position-to-point '(:line 1 :character 40))))
    (should (equal (lsp-ltex-plus--point-to-position 7) '(:line 0 :character 0)))
    (should (equal (lsp-ltex-plus--point-to-position 10) '(:line 0 :character 3)))
    (should (equal (lsp-ltex-plus--point-to-position 16) '(:line 1 :character 1)))
    ;; A point before the region is the region's start.
    (should (equal (lsp-ltex-plus--point-to-position 2) '(:line 0 :character 0)))))

(ert-deftest ltex-plus-conn-test-an-empty-range-still-covers-something ()
  "A zero-width diagnostic is widened to one character so it can be shown."
  (ltex-plus-conn-test--in-buffer "abc\n"
    (should (equal (lsp-ltex-plus--diagnostic-region
                    '(:range (:start (:line 0 :character 1) :end (:line 0 :character 1))))
                   '(2 . 3)))
    (should (equal (lsp-ltex-plus--diagnostic-region
                    '(:range (:start (:line 0 :character 1) :end (:line 0 :character 3))))
                   '(2 . 4)))))

;;;; -- Receiving diagnostics ----------------------------------------------------

(ert-deftest ltex-plus-conn-test-a-publish-is-stored-with-its-buffer ()
  "Diagnostics land in the buffer the URI names, and the hook hears of it.
The hook is installed before the document opens: the fake publishes as
soon as it has the text, and a hook bound later could miss it."
  (ltex-plus-fake-with-connection
    (ltex-plus-conn-test--with-open-file buffer "Hello teh world.\n"
      (let ((told nil))
        (let ((lsp-ltex-plus--diagnostics-functions (list (lambda (b) (push b told)))))
          (lsp-ltex-plus--open-document buffer)
          (ltex-plus-fake-wait-for (lambda () told)))
        (should (equal told (list buffer)))
        (with-current-buffer buffer
        (should (= 1 (length lsp-ltex-plus--diagnostics)))
        (should (equal (lsp-ltex-plus--diagnostic-region (car lsp-ltex-plus--diagnostics))
                       '(7 . 10)))
          (should (string-match-p "spelling" (plist-get (car lsp-ltex-plus--diagnostics)
                                                        :message))))))))

(ert-deftest ltex-plus-conn-test-a-publish-for-no-buffer-is-dropped ()
  "A publish naming a URI nothing holds is ignored, without an error."
  (ltex-plus-fake-with-connection
    (ltex-plus-fake-ready-connection)
    (let ((told nil))
      (let ((lsp-ltex-plus--diagnostics-functions (list (lambda (b) (push b told)))))
        (ltex-plus-fake-publish "file:///nowhere/at/all.md"
                                (ltex-plus-fake-diagnostics "teh"))
        (accept-process-output nil 0.2))
      (should-not told))))

(ert-deftest ltex-plus-conn-test-a-stale-publish-is-dropped ()
  "A publish for an older version than the buffer's is not stored.
One without a version is: the server is allowed to omit it."
  (ltex-plus-conn-test--with-open-document buffer "Fine.\n"
    (with-current-buffer buffer (setq lsp-ltex-plus--document-version 5))
    (let ((uri (lsp-ltex-plus--buffer-uri buffer)))
      (ltex-plus-fake-publish uri (ltex-plus-fake-diagnostics "teh") 3)
      (accept-process-output nil 0.2)
      (should-not (buffer-local-value 'lsp-ltex-plus--diagnostics buffer))
      (ltex-plus-fake-publish uri (ltex-plus-fake-diagnostics "teh") nil)
      (ltex-plus-fake-wait-for
       (lambda () (buffer-local-value 'lsp-ltex-plus--diagnostics buffer))))))

(ert-deftest ltex-plus-conn-test-closing-clears-diagnostics ()
  "Leaving the server clears the stored diagnostics and says so on the hook."
  (ltex-plus-conn-test--with-open-document buffer "Hello teh world.\n"
    (ltex-plus-fake-wait-for
     (lambda () (buffer-local-value 'lsp-ltex-plus--diagnostics buffer)))
    (let ((told nil))
      (let ((lsp-ltex-plus--diagnostics-functions (list (lambda (b) (push b told)))))
        (lsp-ltex-plus--close-document buffer))
      (should (equal told (list buffer)))
      (should-not (buffer-local-value 'lsp-ltex-plus--diagnostics buffer)))))

;;;; -- Placing every diagnostic in one pass -------------------------------------

(defun ltex-plus-conn-test--diagnostic-at (line character end-line end-character)
  "Return a protocol diagnostic spanning the given LSP positions."
  (list :range (list :start (list :line line :character character)
                     :end (list :line end-line :character end-character))
        :severity 2 :code "X" :message "m"))

(defconst ltex-plus-conn-test--scattered
  (list (ltex-plus-conn-test--diagnostic-at 3 1 3 4)      ; later line first
        (ltex-plus-conn-test--diagnostic-at 0 6 0 9)
        (ltex-plus-conn-test--diagnostic-at 1 3 1 3)      ; empty range
        (ltex-plus-conn-test--diagnostic-at 0 0 0 5)      ; same line, earlier
        (ltex-plus-conn-test--diagnostic-at 2 4 2 8)      ; after an emoji
        (ltex-plus-conn-test--diagnostic-at 40 0 40 3)    ; past the end
        (ltex-plus-conn-test--diagnostic-at 1 2 2 1))     ; spans two lines
  "Diagnostics in the order a server might send them, covering the cases
the one-pass conversion has to get right: out of order, two on one line,
an empty range, a character counted in two UTF-16 units before one, a
line past the end, and a range across lines.")

(ert-deftest ltex-plus-conn-test-places-agree-with-converting-one-at-a-time ()
  "The one-pass placement gives every diagnostic the region the slow way does.
The slow way walked from the document's start for each diagnostic, so
thousands of them in a large buffer took seconds at every publish; the
fast way must place each of them exactly where the slow way did."
  (with-temp-buffer
    (insert "Hello teh world.\nSecond line here.\nab\U0001F600cd efgh\nfourth line\n")
    (setq lsp-ltex-plus--diagnostics ltex-plus-conn-test--scattered)
    (let ((places (lsp-ltex-plus--diagnostic-places)))
      (should (= (length places) (length ltex-plus-conn-test--scattered)))
      (pcase-dolist (`(,diagnostic ,beg ,end ,beg-line ,end-line) places)
        (should (equal (cons beg end) (lsp-ltex-plus--diagnostic-region diagnostic)))
        (should (= beg-line (line-number-at-pos beg t)))
        (should (= end-line (line-number-at-pos end t))))
      (should (equal (mapcar #'car places) ltex-plus-conn-test--scattered)))))

(ert-deftest ltex-plus-conn-test-places-agree-in-a-region-document ()
  "With a document region, both ways count lines from the region's start."
  (with-temp-buffer
    (insert "prompt> Hello teh world.\nSecond line.\n")
    (setq lsp-ltex-plus--document-region-function
          (lambda () (cons 9 (point-max))))
    (setq lsp-ltex-plus--diagnostics
          (list (ltex-plus-conn-test--diagnostic-at 1 0 1 6)
                (ltex-plus-conn-test--diagnostic-at 0 6 0 9)
                (ltex-plus-conn-test--diagnostic-at 7 0 7 1)))
    (pcase-dolist (`(,diagnostic ,beg ,end ,beg-line ,end-line)
                   (lsp-ltex-plus--diagnostic-places))
      (should (equal (cons beg end) (lsp-ltex-plus--diagnostic-region diagnostic)))
      (should (= beg-line (line-number-at-pos beg t)))
      (should (= end-line (line-number-at-pos end t))))))

(ert-deftest ltex-plus-conn-test-an-empty-range-is-underlined-on-its-line ()
  "An empty range is widened to a character on the line it names.
LanguageTool Premium reports a missing period at the end of a line as
an empty range there.  Widened forwards, it took in the line break,
and flycheck was handed an end on the next line under the end line of
the first, so it underlined the first character of the next line."
  (with-temp-buffer
    (insert "#+title: Title\n\nmid line\n")
    (setq lsp-ltex-plus--diagnostics
          (list (ltex-plus-conn-test--diagnostic-at 0 14 0 14)   ; end of a line
                (ltex-plus-conn-test--diagnostic-at 1 0 1 0)     ; an empty line
                (ltex-plus-conn-test--diagnostic-at 2 3 2 3)))   ; inside a line
    (should (equal (mapcar #'cdr (lsp-ltex-plus--diagnostic-places))
                   '((14 15 1 1) (16 17 2 3) (20 21 3 3))))
    (pcase-dolist (`(,diagnostic ,beg ,end ,beg-line ,end-line)
                   (lsp-ltex-plus--diagnostic-places))
      (should (equal (cons beg end) (lsp-ltex-plus--diagnostic-region diagnostic)))
      (should (= beg-line (line-number-at-pos beg t)))
      (should (= end-line (line-number-at-pos end t))))))

(ert-deftest ltex-plus-conn-test-places-are-kept-until-something-changes ()
  "The places are computed once per publish and dropped on an edit.
Flycheck and flymake ask again at every pause in typing; without the
cache every pause would pay for the whole conversion."
  (with-temp-buffer
    (insert "Hello teh world.\n")
    (setq lsp-ltex-plus--diagnostics (list (ltex-plus-conn-test--diagnostic-at 0 6 0 9)))
    (let ((first (lsp-ltex-plus--diagnostic-places)))
      (should (eq first (lsp-ltex-plus--diagnostic-places)))
      ;; A new publish is a new list object, even with equal contents.
      (setq lsp-ltex-plus--diagnostics (list (ltex-plus-conn-test--diagnostic-at 0 6 0 9)))
      (should-not (eq first (lsp-ltex-plus--diagnostic-places)))
      (let ((second (lsp-ltex-plus--diagnostic-places)))
        (lsp-ltex-plus--after-change 1 2 0)
        (should-not (eq second (lsp-ltex-plus--diagnostic-places)))))))

(provide 'ltex-plus-conn-test)
;;; ltex-plus-conn-test.el ends here
