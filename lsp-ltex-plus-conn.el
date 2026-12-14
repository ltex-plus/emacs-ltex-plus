;;; lsp-ltex-plus-conn.el --- The connection to ltex-ls-plus -*- lexical-binding: t; -*-

;; Author: Andrea Alberti <a.alberti82@gmail.com>
;; Maintainer: Andrea Alberti <a.alberti82@gmail.com>
;; Keywords: lsp, grammar, spelling, convenience
;; URL: https://github.com/ltex-plus/emacs-ltex-plus

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:
;;
;; One `ltex-ls-plus' process per Emacs session, spoken to over the
;; `jsonrpc' library that ships with Emacs.  This file owns the process:
;; starting it, the `initialize' handshake, the dispatch of what the server
;; sends back, and shutting it down.  It knows nothing about buffers,
;; diagnostics or code actions; those layers register what they need
;; through the hooks and the dispatchers defined here.
;;
;; Why one process for the whole session: the server keeps no state per
;; workspace folder that matters to a grammar checker, so there is nothing
;; to partition.  The first buffer that needs the server starts it, rooted
;; at that buffer's project; every later buffer, from any project, reuses
;; it.  Which settings a document is checked against is decided per
;; document when the server asks, never per process.
;;
;; The handshake is asynchronous.  A JVM takes seconds to come up, and a
;; synchronous request would freeze Emacs for that long, so `initialize'
;; is sent with `jsonrpc-async-request' and work that needs a ready server
;; is queued with `lsp-ltex-plus--when-ready' until the reply arrives.
;;
;; JSON on this side is what `jsonrpc' hands out: objects are plists with
;; keyword keys, arrays are vectors, `null' is nil and `false' is
;; `:json-false'.  Since nil also serialises as `null', an empty object
;; must be sent as `lsp-ltex-plus--empty-ht' and an empty array as `[]'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'jsonrpc)
(require 'url-util)
(require 'project)
(require 'lsp-ltex-plus-bootstrap)
(require 'lsp-ltex-plus-settings)

;;;; -- URIs -------------------------------------------------------------------

;; The server identifies a document by the URI the client gives it and
;; quotes that URI back in every request about it.  The URI is only ever
;; looked up, in the document registry below; it is never turned back
;; into a file name.  What matters is that the same file always gets the
;; same URI, so that a buffer whose visited name changed can be noticed.

(defconst lsp-ltex-plus--uri-path-allowed-chars
  (let ((vec (copy-sequence url-path-allowed-chars)))
    (aset vec ?: nil)
    vec)
  "Characters left unescaped in the path of a `file://' URI.
`url-path-allowed-chars' minus the colon, so that a Windows drive
letter is escaped the way other LSP clients escape it.")

(defun lsp-ltex-plus--path-to-uri (path)
  "Return the `file://' URI for the local file name PATH.
PATH is expanded but not resolved through symbolic links, so that the
URI follows the name the buffer was visited under."
  (concat "file://"
          (if (eq system-type 'windows-nt) "/" "")
          (url-hexify-string (directory-file-name (expand-file-name path))
                             lsp-ltex-plus--uri-path-allowed-chars)))

;;;; -- The connection object --------------------------------------------------

(defclass lsp-ltex-plus-connection (jsonrpc-process-connection)
  ((root
    :initarg :root
    :accessor lsp-ltex-plus--connection-root
    :documentation "The directory the server was started in and told about.")
   (ready
    :initform nil
    :accessor lsp-ltex-plus--connection-ready
    :documentation "Non-nil once the server has answered `initialize'.")
   (capabilities
    :initform nil
    :accessor lsp-ltex-plus--connection-capabilities
    :documentation "The `capabilities' object from the `initialize' result.")
   (server-info
    :initform nil
    :accessor lsp-ltex-plus--connection-server-info
    :documentation "The `serverInfo' object from the `initialize' result.")
   (pending
    :initform nil
    :accessor lsp-ltex-plus--connection-pending
    :documentation "Thunks queued by `lsp-ltex-plus--when-ready' before READY."))
  :documentation "A `jsonrpc' connection to one `ltex-ls-plus' process.")

(defvar lsp-ltex-plus--connection nil
  "The session's connection to `ltex-ls-plus', or nil when none is running.
Read through `lsp-ltex-plus--live-connection', which also rules out a
connection whose process has since died.")

(defvar lsp-ltex-plus--after-initialize-functions nil
  "Functions called with the connection once the server is initialized.
Run after the `initialized' notification has gone out and before the
thunks queued with `lsp-ltex-plus--when-ready'.  This is where the
layers above push their configuration and open their documents.")

(defvar lsp-ltex-plus--after-shutdown-functions nil
  "Functions called with the connection after its process has ended.
Run whether the server exited on request or died; the layers above use
it to forget documents and clear diagnostics.")

(defconst lsp-ltex-plus--initialize-timeout 120
  "Seconds to wait for the server to answer `initialize'.
A JVM on a slow machine can take a good while to come up, and the
default `jsonrpc' timeout of ten seconds would give up on a server that
was about to succeed.")

;;;; -- Starting the server ----------------------------------------------------

(defun lsp-ltex-plus--local-directory (directory)
  "Return DIRECTORY if it is local and exists, else the temporary directory.
The server always runs on this machine, so a remote `default-directory'
cannot be the directory it is started in."
  (if (and (not (file-remote-p directory))
           (file-directory-p directory))
      (file-name-as-directory (expand-file-name directory))
    temporary-file-directory))

(defun lsp-ltex-plus--session-root ()
  "Return the directory to root the session's server at.
The current buffer's project root when it has one, else its
`default-directory'; a remote directory falls back on the temporary
directory.  The choice matters little: the server keeps nothing per
folder, and every document is configured on its own."
  (lsp-ltex-plus--local-directory
   (or (when-let* ((project (project-current)))
         (project-root project))
       default-directory)))

(defun lsp-ltex-plus--server-executable ()
  "Return the `ltex-ls-plus' executable to run, or nil if there is none.
`lsp-ltex-plus-ls-plus-executable' is used as given when it is an
absolute file name.  Otherwise it is looked for under the `bin'
directory of `lsp-ltex-plus-ltex-ls-path' when that is set, and then on
the variable `exec-path'."
  (let* ((name lsp-ltex-plus-ls-plus-executable)
         (home (lsp-ltex-plus--str lsp-ltex-plus-ltex-ls-path))
         (bundled (and (not (string-empty-p home))
                       (expand-file-name (concat "bin/" name) home))))
    (cond ((file-name-absolute-p name)
           (and (file-executable-p name) name))
          ((and bundled (file-executable-p bundled))
           bundled)
          (t (executable-find name)))))

(defun lsp-ltex-plus--server-command ()
  "Return the command line that starts `ltex-ls-plus', as a list.
Carries `--log-file' when `lsp-ltex-plus-server-log-file' names one, which
has the server itself tee the whole exchange there.  Signals a
`user-error' naming the setting to fix when no executable can be found."
  (let ((executable (lsp-ltex-plus--server-executable))
        (log-file (lsp-ltex-plus--str lsp-ltex-plus-server-log-file)))
    (unless executable
      (user-error (concat "[lsp-ltex-plus] Cannot find `%s'; install ltex-ls-plus"
                          " or set `lsp-ltex-plus-ls-plus-executable'")
                  lsp-ltex-plus-ls-plus-executable))
    (if (string-empty-p log-file)
        (list executable)
      ;; Left as the user wrote it: the server expands `${PID}' itself,
      ;; and `expand-file-name' would take that for a relative name.
      (list executable (concat "--log-file=" log-file)))))

(defun lsp-ltex-plus--heap-options ()
  "Return the JVM heap flags the two heap settings ask for, as a list.
Empty when both are nil, which leaves the JVM to its own defaults."
  (delq nil (list (and lsp-ltex-plus-java-initial-heap
                       (format "-Xms%dm" lsp-ltex-plus-java-initial-heap))
                  (and lsp-ltex-plus-java-max-heap
                       (format "-Xmx%dm" lsp-ltex-plus-java-max-heap)))))

(defun lsp-ltex-plus--process-environment ()
  "Return the environment to start the server with.
The launcher script reads two variables.  `JAVA_HOME' picks the Java,
and is set from `lsp-ltex-plus-java-home' when that is.  `JAVA_OPTS'
holds options for the JVM; when either heap setting is set, its flag is
put there, ahead of whatever `JAVA_OPTS' the user already has, so where
both name the same flag the user's wins.  With neither set, the
environment is passed through as it is."
  (let* ((java (lsp-ltex-plus--str lsp-ltex-plus-java-home))
         (heap (lsp-ltex-plus--heap-options))
         (theirs (getenv "JAVA_OPTS"))
         (env process-environment))
    (when heap
      (push (concat "JAVA_OPTS=" (string-join heap " ")
                    (if (and theirs (not (string-empty-p theirs))) (concat " " theirs) ""))
            env))
    (unless (string-empty-p java)
      (push (concat "JAVA_HOME=" (directory-file-name (expand-file-name java))) env))
    env))

(defun lsp-ltex-plus--make-process (name command root)
  "Start COMMAND as process NAME in directory ROOT and return it.
The standard error buffer is named the way `jsonrpc' expects for a
connection called NAME, which is how the two end up coupled."
  (let ((process-environment (lsp-ltex-plus--process-environment))
        (default-directory root))
    (make-process :name name
                  :command command
                  :connection-type 'pipe
                  :noquery t
                  ;; Explicitly, as eglot does: jsonrpc leaves the
                  ;; decoding to the process, and the protocol is UTF-8.
                  ;; Left to `default-process-coding-system', a machine
                  ;; in a non-UTF-8 locale would mangle every accented
                  ;; character on its way to the server.
                  :coding 'utf-8-emacs-unix
                  :stderr (get-buffer-create (format "*%s stderr*" name)))))

(defun lsp-ltex-plus--events-buffer-initargs (size &optional format)
  "Return the initargs that keep SIZE characters of the exchange, in FORMAT.
SIZE nil means unbounded and 0 means nothing is recorded.  FORMAT is
`short' or `full' and defaults to `short'.  jsonrpc 1.0.19, bundled from
Emacs 30, configures the buffer through `:events-buffer-config'; the
jsonrpc bundled with Emacs 29 knows only
`:events-buffer-scrollback-size', takes no format, and refuses the newer
initarg as an invalid slot.  The class is probed for the newer slot
rather than the library for a version, since the library does not say
which it is."
  (if (memq '-events-buffer-config
            (mapcar #'eieio-slot-descriptor-name
                    (eieio-class-slots 'jsonrpc-connection)))
      (list :events-buffer-config (list :size size :format (or format 'short)))
    (list :events-buffer-scrollback-size size)))

(defconst lsp-ltex-plus--client-capabilities
  '(:workspace (:applyEdit :json-false
                :workspaceEdit (:documentChanges t)
                :didChangeConfiguration (:dynamicRegistration :json-false)
                :configuration t
                :workspaceFolders t)
    :textDocument (:synchronization (:dynamicRegistration :json-false
                                     :willSave :json-false
                                     :willSaveWaitUntil :json-false
                                     :didSave t)
                   :publishDiagnostics (:relatedInformation :json-false
                                        :tagSupport (:valueSet [1 2]))
                   :codeAction (:dynamicRegistration :json-false
                                :codeActionLiteralSupport
                                (:codeActionKind
                                 (:valueSet ["quickfix"
                                             "quickfix.ltex.acceptSuggestions"]))))
    :window (:workDoneProgress :json-false)
    :general (:positionEncodings ["utf-16"]))
  "What this client tells the server it can do.
`workspace.configuration' is what allows the server to pull settings
per document, and the code action kinds are the ones `ltex-ls-plus'
advertises.  Positions are UTF-16 code units, the protocol default,
stated explicitly so a future server cannot pick another encoding
without this client noticing.")

(defun lsp-ltex-plus--initialize-params (root)
  "Return the parameters of the `initialize' request for a server at ROOT.
`initializationOptions' carries the one custom capability the server
looks for, `workspaceSpecificConfiguration': without it the server
skips both of its configuration pulls and stops re-checking documents
after the first edit."
  (let ((uri (lsp-ltex-plus--path-to-uri root)))
    `(:processId ,(emacs-pid)
      :clientInfo (:name "lsp-ltex-plus")
      :rootUri ,uri
      :workspaceFolders [(:uri ,uri
                          :name ,(file-name-nondirectory (directory-file-name root)))]
      :capabilities ,lsp-ltex-plus--client-capabilities
      :initializationOptions (:customCapabilities
                              (:workspaceSpecificConfiguration t))
      :trace ,lsp-ltex-plus-trace-server)))

(defun lsp-ltex-plus--set-aside-stderr-buffer (name)
  "Rename the standard error buffer of an earlier connection called NAME.
`jsonrpc' names the buffer \" *NAME stderr*\", and when a buffer of that
name exists, the new one gets a random number appended instead.  The
old buffer is renamed \" *NAME stderr* (previous)\", replacing one
left there by the restart before, so that the name without a number
always belongs to the running server and the old text, which may say
why the server stopped, can still be read."
  (let ((old (get-buffer (format " *%s stderr*" name))))
    (when old
      (let ((previous (format " *%s stderr* (previous)" name)))
        (when (get-buffer previous)
          (kill-buffer previous))
        (with-current-buffer old
          (rename-buffer previous))))))

(defun lsp-ltex-plus--start-connection (root)
  "Start `ltex-ls-plus' rooted at ROOT and return the new connection.
The process is started at once; the `initialize' handshake completes
later, on its own, and turns the connection READY.  Sets
`lsp-ltex-plus--connection'."
  (let* ((name "ltex-ls-plus")
         (_ (lsp-ltex-plus--set-aside-stderr-buffer name))
         (command (lsp-ltex-plus--server-command))
         (conn (apply #'make-instance
                      'lsp-ltex-plus-connection
                      :name name
                      :root root
                      :process (lambda () (lsp-ltex-plus--make-process name command root))
                      :request-dispatcher #'lsp-ltex-plus--handle-request
                      :notification-dispatcher #'lsp-ltex-plus--handle-notification
                      :on-shutdown #'lsp-ltex-plus--on-shutdown
                      (lsp-ltex-plus--events-buffer-initargs
                       lsp-ltex-plus-events-buffer-size
                       lsp-ltex-plus-events-buffer-format))))
    (unless lsp-ltex-plus--start-time
      (setq lsp-ltex-plus--start-time (current-time)))
    (setq lsp-ltex-plus--connection conn)
    (lsp-ltex-plus--log "Started %S in %s" command root)
    (jsonrpc-async-request
     conn 'initialize (lsp-ltex-plus--initialize-params root)
     :success-fn (lambda (result) (lsp-ltex-plus--on-initialized conn result))
     :error-fn (lambda (err)
                 (lsp-ltex-plus--log "initialize failed: %S" err)
                 (message "[lsp-ltex-plus] ltex-ls-plus refused to initialize: %s"
                          (plist-get err :message))
                 (lsp-ltex-plus--shutdown-connection conn))
     :timeout-fn (lambda ()
                   (message "[lsp-ltex-plus] ltex-ls-plus did not answer within %d s; giving up"
                            lsp-ltex-plus--initialize-timeout)
                   (lsp-ltex-plus--shutdown-connection conn))
     :timeout lsp-ltex-plus--initialize-timeout)
    conn))

(defun lsp-ltex-plus--on-initialized (conn result)
  "Finish the handshake on CONN with the server's `initialize' RESULT.
Records what the server said about itself, sends `initialized', runs
`lsp-ltex-plus--after-initialize-functions' and then the thunks queued
while the server was starting, in the order they were queued."
  (setf (lsp-ltex-plus--connection-capabilities conn) (plist-get result :capabilities)
        (lsp-ltex-plus--connection-server-info conn) (plist-get result :serverInfo))
  (jsonrpc-notify conn 'initialized lsp-ltex-plus--empty-ht)
  (setf (lsp-ltex-plus--connection-ready conn) t)
  (let ((info (lsp-ltex-plus--connection-server-info conn)))
    (lsp-ltex-plus--log "Server initialized: %s %s"
                        (or (plist-get info :name) "<unnamed>")
                        (or (plist-get info :version) "<no version>")))
  (run-hook-with-args 'lsp-ltex-plus--after-initialize-functions conn)
  ;; A hook may have stopped the server -- the version guard does -- in
  ;; which case the queued work has nobody to talk to and is dropped.
  (let ((thunks (nreverse (lsp-ltex-plus--connection-pending conn))))
    (setf (lsp-ltex-plus--connection-pending conn) nil)
    (when (jsonrpc-running-p conn)
      (dolist (thunk thunks)
        (funcall thunk)))))

(defun lsp-ltex-plus--when-ready (conn thunk)
  "Call THUNK once CONN has completed its handshake.
At once if it already has; otherwise THUNK waits for the `initialize'
reply and runs then, after any thunk queued before it."
  (if (lsp-ltex-plus--connection-ready conn)
      (funcall thunk)
    (push thunk (lsp-ltex-plus--connection-pending conn))))

(defun lsp-ltex-plus--live-connection ()
  "Return the session connection if its process is running, else nil."
  (and lsp-ltex-plus--connection
       (jsonrpc-running-p lsp-ltex-plus--connection)
       lsp-ltex-plus--connection))

(defun lsp-ltex-plus--ensure-connection ()
  "Return the session connection, starting the server if none is running.
A freshly started connection is not yet READY; callers that need the
handshake done go through `lsp-ltex-plus--when-ready'."
  (or (lsp-ltex-plus--live-connection)
      (lsp-ltex-plus--start-connection (lsp-ltex-plus--session-root))))

;;;; -- Stopping the server ----------------------------------------------------

(defun lsp-ltex-plus--on-shutdown (conn)
  "Forget CONN once its process has ended, and tell the layers above.
Installed as the connection's `:on-shutdown', so it runs whether the
server was asked to exit or died on its own."
  (lsp-ltex-plus--log "Connection closed")
  (when (eq conn lsp-ltex-plus--connection)
    (setq lsp-ltex-plus--connection nil))
  (run-hook-with-args 'lsp-ltex-plus--after-shutdown-functions conn))

(defun lsp-ltex-plus--shutdown-connection (&optional conn)
  "Stop the server behind CONN, or the session's connection when nil.
Follows the protocol's two steps, the `shutdown' request and the `exit'
notification, and then waits for the process to end.  A server that
does not answer `shutdown' within three seconds, or answers it with an
error, is told so in the echo area and ended regardless; the `exit'
notification is sent only to a server still running by then, since
one that has already gone cannot be written to."
  (when-let* ((conn (or conn (lsp-ltex-plus--live-connection))))
    (when (jsonrpc-running-p conn)
      (condition-case err
          (jsonrpc-request conn 'shutdown nil :timeout 3)
        (jsonrpc-error
         (lsp-ltex-plus--log "shutdown request failed: %s" (error-message-string err))
         (message "[lsp-ltex-plus] ltex-ls-plus did not answer `shutdown'; ending the process")))
      (when (jsonrpc-running-p conn)
        (jsonrpc-notify conn 'exit nil)))
    (jsonrpc-shutdown conn)))

;;;; -- Documents ---------------------------------------------------------------

;; The server knows a document by its URI; this table is the only place
;; that maps a URI back to the buffer holding it.  Owning the table is
;; what makes every later lookup exact: the buffer the server asks about
;; is the one that opened the document, found by the very URI it was
;; opened under, with no file name resolution in between.

(defvar lsp-ltex-plus--documents (make-hash-table :test #'equal)
  "Map from document URI to the buffer that opened it on the server.")

(defvar-local lsp-ltex-plus--document-uri nil
  "The URI this buffer is open under on the server, or nil.")

(defvar-local lsp-ltex-plus--document-version 0
  "The version of this buffer's document last sent to the server.
Incremented on every `didChange', as the protocol requires.")

(defvar-local lsp-ltex-plus--change-timer nil
  "The timer that will send this buffer's pending edits, or nil.
See the Edits section below.")

(defvar-local lsp-ltex-plus--document-region-function nil
  "Function returning (BEG . END), the part of this buffer that is the document.
Nil means the whole buffer.  A comint buffer sets it to the function
that returns its input region; the text sent and every position
conversion then use that region, with BEG as the origin of line 0.  The
function may return nil to say there is no document just now -- a
comint buffer while its program streams output -- in which case the
text is empty and no edit is sent.")

(defun lsp-ltex-plus--document-region ()
  "Return (BEG . END), the part of the current buffer that is the document.
The whole buffer, widened, unless `lsp-ltex-plus--document-region-function'
says otherwise; nil when it says there is no document just now."
  (if lsp-ltex-plus--document-region-function
      (funcall lsp-ltex-plus--document-region-function)
    (save-restriction
      (widen)
      (cons (point-min) (point-max)))))

(defun lsp-ltex-plus--document-region-or-end ()
  "Return the document region, or an empty region at the end when there is none.
For position conversions, which need an origin even for an empty
document."
  (or (lsp-ltex-plus--document-region)
      (save-restriction (widen) (cons (point-max) (point-max)))))

(defvar-local lsp-ltex-plus--diagnostics nil
  "The diagnostics the server last published for this buffer, as a list.
Each is the protocol's diagnostic object, a plist, untouched; see the
Diagnostics section below for reading positions out of one.")

(defvar-local lsp-ltex-plus--diagnostic-places nil
  "Cache for the function of the same name: (DIAGNOSTICS . PLACES).
DIAGNOSTICS is the very list object PLACES were computed for -- a
publish stores a new list -- and `lsp-ltex-plus--after-change' clears
the cache, so a stale entry is never read.")

(defun lsp-ltex-plus--make-fileless-uri ()
  "Return a fresh URI for a buffer that visits no file.
The server treats a document's URI as an opaque name -- it checked
documents under this scheme, under `untitled:' and under `file://'
alike when asked -- so a scheme of the package's own makes the identity
unmistakably synthetic and keeps it clear of any real file.  The Emacs
process id and a counter make it unique within and across sessions;
the buffer name is not used, since it can be renamed or collide."
  (format "ltex-plus://buffer/%d-%d" (emacs-pid)
          (setq lsp-ltex-plus--fileless-counter (1+ lsp-ltex-plus--fileless-counter))))

(defun lsp-ltex-plus--buffer-uri (&optional buffer)
  "Return the URI BUFFER (default the current buffer) has or would have.
The URI it is already open under if it is; otherwise the `file://' URI
of the file it visits; otherwise the synthetic identity the buffer was
given as a file-less document, if it has been given one.  A file-less
buffer that has never been opened has no URI yet; `lsp-ltex-plus--send-did-open'
invents one."
  (with-current-buffer (or buffer (current-buffer))
    (or lsp-ltex-plus--document-uri
        (and buffer-file-name
             (lsp-ltex-plus--path-to-uri buffer-file-name))
        lsp-ltex-plus--fileless-uri)))

(defun lsp-ltex-plus--buffer-for-uri (uri)
  "Return the live buffer open under URI, or nil.
Nil means one thing: the buffer was killed after the server last heard
of it."
  (when-let* ((buffer (and uri (gethash uri lsp-ltex-plus--documents))))
    (and (buffer-live-p buffer) buffer)))

(defun lsp-ltex-plus--document-text (&optional buffer)
  "Return the text of BUFFER (default the current buffer) as the server sees it.
The document region -- the whole buffer, narrowing notwithstanding,
unless the buffer names a region of itself -- since the server holds
the document and positions are relative to its start."
  (with-current-buffer (or buffer (current-buffer))
    (pcase-let ((`(,beg . ,end) (lsp-ltex-plus--document-region-or-end)))
      (save-restriction
        (widen)
        (buffer-substring-no-properties beg end)))))

(defun lsp-ltex-plus--document-open-p (&optional buffer)
  "Return non-nil if BUFFER (default the current buffer) is open on the server."
  (and (buffer-local-value 'lsp-ltex-plus--document-uri (or buffer (current-buffer)))
       t))

(defun lsp-ltex-plus--open-document (&optional buffer)
  "Open BUFFER (default the current buffer) on the server, starting it if needed.
The `didOpen' goes out once the handshake is complete, which may be
later; until then the buffer is not yet in the table.  Opening a buffer
that is already open does nothing."
  (let ((buffer (or buffer (current-buffer))))
    (unless (lsp-ltex-plus--document-open-p buffer)
      (let ((conn (lsp-ltex-plus--ensure-connection)))
        (lsp-ltex-plus--when-ready
         conn
         (lambda ()
           (when (and (buffer-live-p buffer)
                      (not (lsp-ltex-plus--document-open-p buffer)))
             (lsp-ltex-plus--send-did-open conn buffer))))))))

(defun lsp-ltex-plus--send-did-open (conn buffer)
  "Register BUFFER on CONN and send its `didOpen'."
  (with-current-buffer buffer
    (let ((uri (or (lsp-ltex-plus--buffer-uri buffer)
                   (setq lsp-ltex-plus--fileless-uri (lsp-ltex-plus--make-fileless-uri)))))
      (setq lsp-ltex-plus--document-uri uri
            lsp-ltex-plus--document-version 1)
      (puthash uri buffer lsp-ltex-plus--documents)
      (add-hook 'kill-buffer-hook #'lsp-ltex-plus--close-document nil t)
      (add-hook 'after-change-functions #'lsp-ltex-plus--after-change nil t)
      (add-hook 'after-save-hook #'lsp-ltex-plus--after-save nil t)
      (add-hook 'change-major-mode-hook #'lsp-ltex-plus--before-major-mode-change nil t)
      (add-hook 'after-set-visited-file-name-hook
                #'lsp-ltex-plus--after-visited-file-name-change nil t)
      (lsp-ltex-plus--log "didOpen %s as %s" (buffer-name buffer) (lsp-ltex-plus--language-id))
      (jsonrpc-notify conn 'textDocument/didOpen
                      (list :textDocument
                            (list :uri uri
                                  :languageId (lsp-ltex-plus--language-id)
                                  :version lsp-ltex-plus--document-version
                                  :text (lsp-ltex-plus--document-text)))))))

(defun lsp-ltex-plus--detach-document ()
  "Forget that the current buffer is open, without telling the server.
Clears the identity, the hooks and any edit still waiting to be sent."
  (when lsp-ltex-plus--change-timer
    (cancel-timer lsp-ltex-plus--change-timer)
    (setq lsp-ltex-plus--change-timer nil))
  (setq lsp-ltex-plus--document-uri nil
        lsp-ltex-plus--document-version 0)
  (remove-hook 'kill-buffer-hook #'lsp-ltex-plus--close-document t)
  (remove-hook 'after-change-functions #'lsp-ltex-plus--after-change t)
  (remove-hook 'after-save-hook #'lsp-ltex-plus--after-save t)
  (remove-hook 'change-major-mode-hook #'lsp-ltex-plus--before-major-mode-change t)
  (remove-hook 'after-set-visited-file-name-hook
               #'lsp-ltex-plus--after-visited-file-name-change t)
  (when lsp-ltex-plus--diagnostics
    (setq lsp-ltex-plus--diagnostics nil)
    (run-hook-with-args 'lsp-ltex-plus--diagnostics-functions (current-buffer))))

(defun lsp-ltex-plus--close-document (&optional buffer)
  "Close BUFFER (default the current buffer) on the server and forget it.
Safe to call on a buffer that is not open.  The `didClose' is sent only
while the server is still running; after it has gone there is nobody to
tell."
  (let ((buffer (or buffer (current-buffer))))
    (when-let* ((uri (buffer-local-value 'lsp-ltex-plus--document-uri buffer)))
      (with-current-buffer buffer
        (remhash uri lsp-ltex-plus--documents)
        (lsp-ltex-plus--detach-document)
        (when-let* ((conn (lsp-ltex-plus--live-connection)))
          (lsp-ltex-plus--log "didClose %s" (buffer-name buffer))
          (jsonrpc-notify conn 'textDocument/didClose
                          (list :textDocument (list :uri uri))))))))

(defvar lsp-ltex-plus--document-closing-functions nil
  "Functions called with no arguments in a buffer about to lose its document.
Run by `lsp-ltex-plus--before-major-mode-change', before the buffer's
local variables are discarded, so that a front-end can clear what it
shows; the minor mode adds the flymake teardown here.")

(defun lsp-ltex-plus--before-major-mode-change ()
  "Close the current buffer's document before its major mode changes.
On `change-major-mode-hook', buffer-locally.  A change of major mode
discards every buffer-local variable, this package's identity and hooks
among them, while the server would still hold the document open under
a URI nothing would update or close again.  Closing here, while the
identity is still known, leaves nothing behind; when the mode has
changed, the dispatcher decides afresh whether to check the buffer, and
a file-less buffer saved under a name that changes its mode reopens
under its real name."
  (when lsp-ltex-plus--document-uri
    (run-hooks 'lsp-ltex-plus--document-closing-functions)
    (lsp-ltex-plus--close-document)))

(defun lsp-ltex-plus--after-visited-file-name-change ()
  "Move the current buffer's document to its new name, if the name changed.
On `after-set-visited-file-name-hook', buffer-locally, and marked as a
permanent local hook so that it survives the major-mode change saving
under a new name can bring.  A file-less buffer saved to a file, or a
file renamed with \[write-file], is closed under the URI the server
knew it by and opened again under the URI of the file it now visits.
Nothing happens when the buffer is not open, when its name did not
change, or when the document was already reopened under the new name."
  (when-let* ((current lsp-ltex-plus--document-uri)
              (expected (and buffer-file-name
                             (lsp-ltex-plus--path-to-uri buffer-file-name))))
    (unless (equal current expected)
      (lsp-ltex-plus--log "%s is now %s; reopening" (buffer-name) buffer-file-name)
      (lsp-ltex-plus--close-document)
      (setq lsp-ltex-plus--fileless-uri nil)
      (lsp-ltex-plus--open-document))))

(put 'lsp-ltex-plus--after-visited-file-name-change 'permanent-local-hook t)

(defun lsp-ltex-plus--forget-documents (_conn)
  "Drop every document from the table once the server is gone.
On `lsp-ltex-plus--after-shutdown-functions'.  The buffers stay as they
are; a new server will be told about them when they next need one."
  (maphash (lambda (_uri buffer)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (lsp-ltex-plus--detach-document))))
           lsp-ltex-plus--documents)
  (clrhash lsp-ltex-plus--documents))

(add-hook 'lsp-ltex-plus--after-shutdown-functions #'lsp-ltex-plus--forget-documents)

;;;; -- Edits ------------------------------------------------------------------

;; The server advertises full synchronisation: every `didChange' carries
;; the whole text, and the server re-checks the whole document.  What an
;; edit changed is therefore irrelevant; when to send is the only
;; question, and the answer is a debounce.  Each edit restarts a timer of
;; `lsp-ltex-plus-idle-delay' seconds, so a burst of typing goes out
;; once, when it pauses.  A plain timer rather than an idle timer: it
;; behaves the same in a batch Emacs, where nothing is ever idle.

(defun lsp-ltex-plus--schedule-change ()
  "Arrange for the current buffer's document to be sent after the delay.
Restarts the delay if a send is already pending."
  (when lsp-ltex-plus--document-uri
    (when lsp-ltex-plus--change-timer
      (cancel-timer lsp-ltex-plus--change-timer))
    (setq lsp-ltex-plus--change-timer
          (run-with-timer lsp-ltex-plus-idle-delay nil
                          #'lsp-ltex-plus--send-changes (current-buffer)))))

(defun lsp-ltex-plus--after-change (beg end &rest _)
  "Note an edit from BEG to END in the current buffer; on `after-change-functions'.
What the edit changed is not looked at, see the comment above; where it
happened is, when the buffer names a region of itself as the document:
an edit wholly outside that region -- output arriving above a comint
prompt -- is not a change to the document and sends nothing."
  ;; Whatever the diagnostics were placed at, the text under them has
  ;; moved; the next reader recomputes the places in one pass.
  (setq lsp-ltex-plus--diagnostic-places nil)
  (when lsp-ltex-plus--document-uri
    (when-let* ((region (lsp-ltex-plus--document-region)))
      (when (or (null lsp-ltex-plus--document-region-function)
                (and (<= (car region) end) (<= beg (cdr region))))
        (lsp-ltex-plus--schedule-change)))))

(defun lsp-ltex-plus--send-changes (&optional buffer)
  "Send the text of BUFFER (default the current buffer) to the server now.
Sends nothing when nothing is pending, when the buffer is not open, or
when the server has gone."
  (let ((buffer (or buffer (current-buffer))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when lsp-ltex-plus--change-timer
          (lsp-ltex-plus--send-text))))))

(defun lsp-ltex-plus--send-text ()
  "Send the current buffer's text to the server now, as `didChange'.
Whether or not an edit is pending; a pending one is sent with it.
Return non-nil when sent; nothing is sent when the buffer is not open
or the server has gone."
  (when lsp-ltex-plus--change-timer
    (cancel-timer lsp-ltex-plus--change-timer)
    (setq lsp-ltex-plus--change-timer nil))
  (when-let* ((uri lsp-ltex-plus--document-uri)
              (conn (lsp-ltex-plus--live-connection)))
    (cl-incf lsp-ltex-plus--document-version)
    (lsp-ltex-plus--log "didChange %s v%d" (buffer-name) lsp-ltex-plus--document-version)
    (jsonrpc-notify conn 'textDocument/didChange
                    (list :textDocument
                          (list :uri uri
                                :version lsp-ltex-plus--document-version)
                          :contentChanges
                          (vector (list :text (lsp-ltex-plus--document-text)))))
    t))

(defun lsp-ltex-plus--after-save ()
  "Tell the server the current buffer was saved; on `after-save-hook'.
Any pending edit goes first, so the server checks what was saved.  With
`lsp-ltex-plus-check-frequency' at \"save\" this is what triggers the
check."
  (when-let* ((uri lsp-ltex-plus--document-uri))
    (lsp-ltex-plus--send-changes)
    (when-let* ((conn (lsp-ltex-plus--live-connection)))
      (jsonrpc-notify conn 'textDocument/didSave
                      (list :textDocument (list :uri uri))))))

;;;; -- Diagnostics -------------------------------------------------------------

;; The server pushes diagnostics; nothing here asks for them.  They are
;; kept per buffer exactly as they arrived and handed to whoever
;; registered on the hook -- the flymake backend, later a flycheck
;; checker -- which converts them to what its front-end wants.
;;
;; Positions on the wire are a line and a character offset, the offset
;; counted in UTF-16 code units as the protocol's default and what this
;; client declared.  A character outside the Basic Multilingual Plane,
;; an emoji say, is one Emacs character but two code units; the two
;; conversions below walk the line character by character so that text
;; after such a character is still underlined in the right place.

(defvar lsp-ltex-plus--diagnostics-functions nil
  "Functions called with a buffer whenever its diagnostics change.
Called after a publish from the server has been stored, and after the
diagnostics were cleared because the buffer left the server.")

(defun lsp-ltex-plus--utf16-width (string)
  "Return the length of STRING in UTF-16 code units."
  (let ((units 0))
    (dotimes (i (length string))
      (setq units (+ units (if (> (aref string i) #xFFFF) 2 1))))
    units))

(defun lsp-ltex-plus--position-to-point (position &optional buffer)
  "Return the point in BUFFER (default the current buffer) at the LSP POSITION.
POSITION is a plist of `:line' and `:character', relative to the
document region: line 0 starts at the region's start, which for a
comint buffer is just after the prompt.  A line past the end of the
document gives its end; a character past the end of its line gives the
end of that line.  Narrowing is ignored."
  (with-current-buffer (or buffer (current-buffer))
    (pcase-let ((`(,dbeg . ,dend) (lsp-ltex-plus--document-region-or-end))
                (line (plist-get position :line)))
      (save-excursion
        (save-restriction
          (widen)
          (goto-char dbeg)
          ;; `forward-line' with 0 would go to the start of the line, which
          ;; for a region starting mid-line is before the document.
          (if (and (> line 0) (/= 0 (forward-line line)))
              dend
            (let ((units (plist-get position :character))
                  (end (min (line-end-position) dend)))
              (when (> (point) dend)
                (goto-char dend))
              (while (and (> units 0) (< (point) end))
                (setq units (- units (if (> (char-after) #xFFFF) 2 1)))
                (forward-char 1))
              (point))))))))

(defun lsp-ltex-plus--point-to-position (&optional point buffer)
  "Return the LSP position of POINT in BUFFER, both defaulting to the current.
The inverse of `lsp-ltex-plus--position-to-point', relative to the
document region; narrowing is ignored."
  (with-current-buffer (or buffer (current-buffer))
    (pcase-let ((`(,dbeg . ,_) (lsp-ltex-plus--document-region-or-end)))
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (max dbeg (or point (point))))
          (let* ((line (- (line-number-at-pos nil t) (line-number-at-pos dbeg t)))
                 (origin (if (= line 0) dbeg (line-beginning-position))))
            (list :line line
                  :character (lsp-ltex-plus--utf16-width
                              (buffer-substring-no-properties origin (point))))))))))

(defun lsp-ltex-plus--widen-empty-range (point)
  "Return (BEG . END), the character to underline for an empty range at POINT.
The server sends an empty range for a position between two characters,
such as a missing period at the end of a line.  Inside a line, the
character after POINT; at the end of a line, the character before it,
so that the underline stays on the line the diagnostic names; on an
empty line, the line break.  At the end of an empty buffer, POINT
itself, as an empty region.  The document region's start counts as
the start of its line."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char point)
      (cond ((< point (line-end-position))
             (cons point (1+ point)))
            ((> point (max (line-beginning-position)
                           (car (lsp-ltex-plus--document-region-or-end))))
             (cons (1- point) point))
            (t (cons point (min (1+ point) (point-max))))))))

(defun lsp-ltex-plus--diagnostic-region (diagnostic &optional buffer)
  "Return (BEG . END), the points DIAGNOSTIC spans in BUFFER.
An empty range is widened to one character by
`lsp-ltex-plus--widen-empty-range', so that there is something to
underline."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((range (plist-get diagnostic :range))
           (beg (lsp-ltex-plus--position-to-point (plist-get range :start)))
           (end (lsp-ltex-plus--position-to-point (plist-get range :end))))
      (if (= beg end)
          (lsp-ltex-plus--widen-empty-range beg)
        (cons beg end)))))

;; Converting one position walks from the document's start to its line,
;; so converting every diagnostic on its own costs findings times lines:
;; on a large changelog with thousands of findings, seconds -- and the
;; front-ends ask again at every pause in typing, and the menu asks when
;; it opens.  All positions are therefore resolved together, sorted so the
;; buffer is walked once, and the result is kept until the diagnostics or
;; the text change.

(defun lsp-ltex-plus--resolve-positions (positions)
  "Return where the LSP POSITIONS are in the current buffer, in one pass.
POSITIONS is a list of (:line L :character C) plists.  The result is a
vector, in the same order, of (POINT . LINE): the point as
`lsp-ltex-plus--position-to-point' gives it, clamps included, and the
1-based line number of that point in the widened buffer.  The positions
are visited in buffer order, so the walk from the document's start
happens once, however many there are."
  (pcase-let* ((`(,dbeg . ,dend) (lsp-ltex-plus--document-region-or-end))
               (result (make-vector (length positions) nil))
               (indexed (let ((i -1))
                          (mapcar (lambda (position) (cons (cl-incf i) position)) positions)))
               (ordered (sort indexed
                              (lambda (a b)
                                (let ((la (plist-get (cdr a) :line))
                                      (lb (plist-get (cdr b) :line)))
                                  (or (< la lb)
                                      (and (= la lb)
                                           (< (plist-get (cdr a) :character)
                                              (plist-get (cdr b) :character)))))))))
    (save-excursion
      (save-restriction
        (widen)
        (let* ((base (line-number-at-pos dbeg t))
               (end-line nil)
               (current 0)
               (line-start dbeg)
               (past nil))
          (pcase-dolist (`(,index . ,position) ordered)
            (let ((line (plist-get position :line))
                  (units (plist-get position :character)))
              (when (and (not past) (> line current))
                (goto-char line-start)
                (if (or (/= 0 (forward-line (- line current))) (> (point) dend))
                    (setq past t)
                  (setq current line
                        line-start (point))))
              (if past
                  (aset result index
                        (cons dend (or end-line (setq end-line (line-number-at-pos dend t)))))
                (goto-char line-start)
                (let ((limit (min (line-end-position) dend)))
                  (while (and (> units 0) (< (point) limit))
                    (setq units (- units (if (> (char-after) #xFFFF) 2 1)))
                    (forward-char 1)))
                (aset result index (cons (point) (+ base current)))))))))
    result))

(defun lsp-ltex-plus--diagnostic-places (&optional buffer)
  "Return where BUFFER's stored diagnostics are, one entry per diagnostic.
Each entry is (DIAGNOSTIC BEG END BEG-LINE END-LINE), in the order of
`lsp-ltex-plus--diagnostics': BEG and END as `lsp-ltex-plus--diagnostic-region'
gives them, and the 1-based line numbers of the two points.  Computed
for all diagnostics in one pass over the buffer and kept until the
diagnostics or the text change; the front-ends and the menu read this
rather than converting each diagnostic on its own."
  (with-current-buffer (or buffer (current-buffer))
    (if (and lsp-ltex-plus--diagnostic-places
             (eq (car lsp-ltex-plus--diagnostic-places) lsp-ltex-plus--diagnostics))
        (cdr lsp-ltex-plus--diagnostic-places)
      (let* ((diagnostics lsp-ltex-plus--diagnostics)
             (resolved (lsp-ltex-plus--resolve-positions
                        (mapcan (lambda (diagnostic)
                                  (let ((range (plist-get diagnostic :range)))
                                    (list (plist-get range :start) (plist-get range :end))))
                                diagnostics)))
             (i -1)
             (places
              (mapcar (lambda (diagnostic)
                        (pcase-let ((`(,beg . ,beg-line) (aref resolved (cl-incf i)))
                                    (`(,end . ,end-line) (aref resolved (cl-incf i))))
                          (when (= beg end)
                            ;; Only the line break of an empty line takes
                            ;; the end to the next line.
                            (pcase-setq `(,beg . ,end) (lsp-ltex-plus--widen-empty-range beg))
                            (setq end-line (if (and (< beg end)
                                                    (eq (save-restriction (widen) (char-after beg))
                                                        ?\n))
                                               (1+ beg-line)
                                             beg-line)))
                          (list diagnostic beg end beg-line end-line)))
                      diagnostics)))
        (setq lsp-ltex-plus--diagnostic-places (cons diagnostics places))
        places))))

(defun lsp-ltex-plus--on-publish-diagnostics (params)
  "Store the diagnostics in PARAMS with their buffer and run the hook.
A publish for a document no buffer holds any more is dropped.  So is
one that names a version older than the buffer's, since a newer check
is already under way and its positions would be off; a publish with no
version is always taken."
  (let ((uri (plist-get params :uri))
        (version (plist-get params :version)))
    (if-let* ((buffer (lsp-ltex-plus--buffer-for-uri uri)))
        (with-current-buffer buffer
          (if (and version (< version lsp-ltex-plus--document-version))
              (lsp-ltex-plus--log "Dropping diagnostics for %s v%s, buffer is at v%d"
                                  (buffer-name) version lsp-ltex-plus--document-version)
            (setq lsp-ltex-plus--diagnostics (append (plist-get params :diagnostics) nil))
            (lsp-ltex-plus--log "%d diagnostics for %s"
                                (length lsp-ltex-plus--diagnostics) (buffer-name))
            (run-hook-with-args 'lsp-ltex-plus--diagnostics-functions buffer)))
      (lsp-ltex-plus--log "Dropping diagnostics for %s, which no buffer holds" uri))))

;;;; -- The server's version -----------------------------------------------------

;; An out-of-date server does not fail outright; it lacks features this
;; package assumes, and the symptom is a diagnostic that never appears or
;; a setting that seems to be ignored.  So once the server has said what
;; it is, its version is compared against the floor the package is
;; written for, and by default a server below it is stopped, with a
;; message that names the way out.

(defun lsp-ltex-plus--version-number (version)
  "Return the leading numeric part of VERSION, or nil.
A release carries build metadata, as in
\"18.7.1-alpha.32+2026-08-26.g7977ac67\", that `version-to-list\='
cannot read, so \"18.7.1\" is the part every comparison is made on --
and the part the doctor shows, since a user reading the long string
beside a bare floor cannot tell which of the two is being compared."
  (and (stringp version)
       (string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)*\\)" version)
       (match-string 1 version)))

(defun lsp-ltex-plus--version-at-least-p (version minimum)
  "Return non-nil when VERSION is MINIMUM or newer.
Compared on `lsp-ltex-plus--version-number\='.  A VERSION that is not a
version string at all -- nil included -- is never new enough."
  (let ((number (lsp-ltex-plus--version-number version)))
    (and number (not (version< number minimum)))))

(defun lsp-ltex-plus--enforce-server-version (conn)
  "Stop CONN when the server it connected to is too old.
On `lsp-ltex-plus--after-initialize-functions'.  The version is the one
the server put in the `serverInfo\=' of its `initialize\=' reply.  A
server that gave none fails the check too, and that is no guess:
ltex-ls-plus 18.7.0 is the first release that reports its version, and
also the floor this package needs, so a silent server is an old one.
The binary is not run to find out more -- that would be a second JVM
start, to learn a version that is too old whatever it is.

Either way the user is told.  Whether the server is then stopped is up
to `lsp-ltex-plus-require-minimum-server-version\='; opting out keeps it
running, with the warning standing.  Stopping ends the connection, which
switches the mode off in the buffers waiting for it."
  (let* ((info (lsp-ltex-plus--connection-server-info conn))
         (version (plist-get info :version))
         (stopping lsp-ltex-plus-require-minimum-server-version))
    (setq lsp-ltex-plus--server-name (plist-get info :name)
          lsp-ltex-plus--server-version version)
    (unless (lsp-ltex-plus--version-at-least-p version lsp-ltex-plus-minimum-server-version)
      (message
       (concat "[lsp-ltex-plus] "
               (if version
                   (format "ltex-ls-plus %s is older than %s, which this package needs."
                           version lsp-ltex-plus-minimum-server-version)
                 (format "This ltex-ls-plus gave no version, so it predates 18.7.0, \
the first release that reports one; this package needs %s or newer."
                         lsp-ltex-plus-minimum-server-version))
               (if stopping " Stopping the server." " Some features may not work.")
               "  See https://github.com/ltex-plus/emacs-ltex-plus/#server-installation"
               (when stopping
                 (concat ", or set `lsp-ltex-plus-require-minimum-server-version'"
                         " to nil to keep using it."))))
      (when stopping
        (lsp-ltex-plus--shutdown-connection conn)))))

;; First on the hook, so that nothing is pushed to a server about to be
;; stopped.
(add-hook 'lsp-ltex-plus--after-initialize-functions #'lsp-ltex-plus--enforce-server-version -10)

;;;; -- Configuration -----------------------------------------------------------

;; The server pulls settings before every check, and tags each requested
;; item with the URI of the document it is about to check.  Each item is
;; answered from that document's buffer, which is what gives a project's
;; `.dir-locals.el' its meaning for this client: two projects open at
;; once are checked in their own languages, against their own lists.

(defun lsp-ltex-plus--call-in-document-context (uri fn)
  "Call FN with no arguments, with the buffer open under URI current.
URI resolves to no buffer only when that buffer was killed between the
check starting and the pull arriving.  The server will finish that
check and publish for a document nothing displays, so the answer cannot
be observed; the reply merely has to carry one entry per item.  FN then
runs in a buffer with no file name, which is the plain global
configuration -- never the settings of whichever buffer happens to be
current, and never those of a project root."
  (if-let* ((buffer (lsp-ltex-plus--buffer-for-uri uri)))
      (with-current-buffer buffer (funcall fn))
    (with-temp-buffer (funcall fn))))

(defun lsp-ltex-plus--configuration-section (section)
  "Return the settings for SECTION, read in the current buffer.
SECTION is what the server asked for: nil for everything, which is the
`ltex' object under its key; \"ltex\" for that object itself; a dotted
name such as \"ltex.latex.commands\" for one value inside it.  A section
this client knows nothing about is answered with nil, the protocol's
null."
  (let ((object (lsp-ltex-plus--settings-object)))
    (cond
     ((null section) (list :ltex object))
     ((equal section "ltex") object)
     ((string-prefix-p "ltex." section)
      (let ((value object))
        (dolist (step (cdr (split-string section "\\.")) value)
          (setq value (and (listp value)
                           (plist-get value (intern (concat ":" step))))))))
     (t nil))))

(defun lsp-ltex-plus--answer-workspace-specific-configuration (params)
  "Answer the server's `ltex/workspaceSpecificConfiguration' request PARAMS.
The server's own request, mirroring VS Code's handler: for each item
the four language-keyed maps -- dictionary, disabled rules, enabled
rules, hidden false positives -- as `lsp-ltex-plus--workspace-specific-entry'
builds them in the document's buffer.  Once the client has advertised
the custom capability the server takes these four settings from here
alone and ignores what `workspace/configuration' said about them, so
this reply is what decides which dictionary a document is checked
against."
  (lsp-ltex-plus--log "ltex/workspaceSpecificConfiguration: %S" params)
  (vconcat
   (mapcar (lambda (item)
             (lsp-ltex-plus--call-in-document-context
              (plist-get item :scopeUri)
              #'lsp-ltex-plus--workspace-specific-entry))
           (plist-get params :items))))

(defun lsp-ltex-plus--push-configuration (&optional conn)
  "Send the server the global settings as `workspace/didChangeConfiguration'.
CONN defaults to the session connection; nothing is sent when there is
none.  The push carries the settings as read outside any buffer, which
is all one push can carry: it names no document, so no project's
`.dir-locals.el' can apply.  It is what the server checks a document
against until its first pull, and it is what tells the server to pull
again after a setting changed; the per-document values come back in
the reply to that pull.  Return non-nil when the push was sent."
  (when-let* ((conn (or conn (lsp-ltex-plus--live-connection))))
    (when (jsonrpc-running-p conn)
      (lsp-ltex-plus--log "Pushing configuration")
      (jsonrpc-notify conn 'workspace/didChangeConfiguration
                      (list :settings
                            (list :ltex (with-temp-buffer
                                          (lsp-ltex-plus--settings-object)))))
      ;; `jsonrpc-notify' returns nil, so it cannot be the answer.
      t)))

(add-hook 'lsp-ltex-plus--after-initialize-functions #'lsp-ltex-plus--push-configuration)

(defun lsp-ltex-plus--answer-configuration (params)
  "Answer the server's `workspace/configuration' request PARAMS.
PARAMS carries `items', a vector of (scopeUri URI, section SECTION).
The reply is a vector with one entry per item, in order: the server
matches answers to items by position."
  (lsp-ltex-plus--log "workspace/configuration: %S" params)
  (vconcat
   (mapcar (lambda (item)
             (lsp-ltex-plus--call-in-document-context
              (plist-get item :scopeUri)
              (lambda () (lsp-ltex-plus--configuration-section (plist-get item :section)))))
           (plist-get params :items))))

;;;; -- What the server sends --------------------------------------------------

;; Both dispatchers receive the method as an interned symbol.  Requests the
;; server sends about configuration, and the notifications about
;; diagnostics, are answered by the layers above; they add their arms here
;; rather than installing dispatchers of their own, so that one place shows
;; what this client answers.

(defun lsp-ltex-plus--handle-request (_conn method params)
  "Answer the server's request METHOD with PARAMS, or refuse it.
The value returned is the request's result.  An unknown method is
refused with the protocol's own code for that, so the server learns it
asked for something this client does not do.  That covers the
bookkeeping requests too -- capability registration, progress tokens --
which the client's declared capabilities tell the server not to send."
  (pcase method
    ('workspace/configuration
     (lsp-ltex-plus--answer-configuration params))
    ('ltex/workspaceSpecificConfiguration
     (lsp-ltex-plus--answer-workspace-specific-configuration params))
    ('window/showMessageRequest
     (message "[ltex-ls-plus] %s" (plist-get params :message))
     nil)
    (_
     (lsp-ltex-plus--log "Refusing unknown request %s" method)
     (jsonrpc-error :code -32601
                    :message (format "Method not found: %s" method)))))

(defun lsp-ltex-plus--handle-notification (_conn method params)
  "Act on the server's notification METHOD with PARAMS."
  (pcase method
    ('textDocument/publishDiagnostics
     (lsp-ltex-plus--on-publish-diagnostics params))
    ('window/logMessage
     (lsp-ltex-plus--log "server: %s" (plist-get params :message)))
    ('window/showMessage
     ;; An error goes to `*Warnings*': the echo area loses it at the next
     ;; message, and flymake and eldoc write there all the time.  The server
     ;; sends one on every check it could not do, such as one LanguageTool
     ;; Premium refused for an invalid API key.
     (if (eql (plist-get params :type) 1)
         (display-warning 'lsp-ltex-plus
                          (format "ltex-ls-plus: %s" (plist-get params :message))
                          :error)
       (message "[ltex-ls-plus] %s" (plist-get params :message))))
    ((or '$/progress 'telemetry/event)
     nil)
    (_
     (lsp-ltex-plus--log "Ignoring unknown notification %s" method))))

(provide 'lsp-ltex-plus-conn)
;;; lsp-ltex-plus-conn.el ends here
