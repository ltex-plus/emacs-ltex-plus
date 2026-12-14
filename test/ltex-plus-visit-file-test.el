;;; ltex-plus-visit-file-test.el --- Opening the list files for editing -*- lexical-binding: t; -*-

;; This Source Code Form is subject to the terms of the Mozilla Public
;; License, v. 2.0. If a copy of the MPL was not distributed with this
;; file, You can obtain one at http://mozilla.org/MPL/2.0/.

;;; Commentary:

;; `lsp-ltex-plus-visit-settings-file' opens one of the files holding the
;; four lists.  Saving the buffer runs `lsp-ltex-plus-reload-settings';
;; a code action that writes a file open in a buffer reverts the buffer
;; when it has no unsaved edits.  No server is running, so the push that
;; ends a reload finds nobody to push to and does nothing.

;;; Code:

(require 'ltex-plus-test-helper)

(defconst ltex-plus-visit-file-test--spec
  '((".dir-locals.el"
     . "((nil . ((lsp-ltex-plus-dictionary-project-file
                  . \".ltex/dictionary.eld\"))))")
    ("doc.rst" . "text\n"))
  "A project keeping its own dictionary and no other list.")

(defmacro ltex-plus-visit-file-test--answering (answers &rest body)
  "Run BODY with `completing-read' returning ANSWERS in turn.
The prompts it was called with are collected in `prompts', in order."
  (declare (indent 1) (debug t))
  `(let ((answers ,answers)
         (prompts nil))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt &rest _)
                  (setq prompts (append prompts (list prompt)))
                  (pop answers))))
       ,@body)))

;;;; -- Which file is opened ---------------------------------------------------

(ert-deftest ltex-plus-visit-file-test-outside-a-project-one-question ()
  "With no project file for the list, the global file is opened unasked."
  (ltex-plus-test-reset)
  (with-temp-buffer
    (ltex-plus-visit-file-test--answering '("disabled rules")
      (should (equal (lsp-ltex-plus--read-settings-file)
                     lsp-ltex-plus-disabled-rules-file))
      (should (= (length prompts) 1)))))

(ert-deftest ltex-plus-visit-file-test-in-a-project-asks-where ()
  "With a project file for the list, the second answer picks the file."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project ltex-plus-visit-file-test--spec
    (with-current-buffer (ltex-plus-test-visit (project-file "doc.rst"))
      (ltex-plus-visit-file-test--answering '("dictionary" "project")
        (should (equal (lsp-ltex-plus--read-settings-file)
                       (project-file ".ltex/dictionary.eld")))
        (should (= (length prompts) 2)))
      (ltex-plus-visit-file-test--answering '("dictionary" "global")
        (should (equal (lsp-ltex-plus--read-settings-file)
                       lsp-ltex-plus-dictionary-file))))))

(ert-deftest ltex-plus-visit-file-test-a-list-the-project-lacks-is-global ()
  "A project keeping only a dictionary has its rules in the global file."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project ltex-plus-visit-file-test--spec
    (with-current-buffer (ltex-plus-test-visit (project-file "doc.rst"))
      (ltex-plus-visit-file-test--answering '("enabled rules")
        (should (equal (lsp-ltex-plus--read-settings-file)
                       lsp-ltex-plus-enabled-rules-file))
        (should (= (length prompts) 1))))))

;;;; -- Saving the buffer ------------------------------------------------------

(ert-deftest ltex-plus-visit-file-test-saving-reloads-the-list ()
  "A word typed into the opened global dictionary is in force after saving."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project nil
    (save-window-excursion
      (lsp-ltex-plus-visit-settings-file lsp-ltex-plus-dictionary-file)
      (erase-buffer)
      (insert "(:en-US [\"Flimberry\"])")
      (save-buffer))
    (should (equal (ltex-plus-test-words lsp-ltex-plus--dictionary-stored)
                   '("Flimberry")))))

(ert-deftest ltex-plus-visit-file-test-an-empty-new-file-is-an-empty-list ()
  "Saving a new file left empty empties the list, with no message."
  (ltex-plus-test-reset)
  (setq lsp-ltex-plus--dictionary-stored '(:en-US ["old"]))
  (ltex-plus-test-with-project nil
    (let ((messages nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (push (apply #'format-message format args) messages))))
        (save-window-excursion
          (lsp-ltex-plus-visit-settings-file lsp-ltex-plus-dictionary-file)
          (insert ";; nothing yet\n")
          (save-buffer)))
      (should-not lsp-ltex-plus--dictionary-stored)
      (should-not (seq-find (lambda (m) (string-match-p "Failed" m))
                            messages)))))

(ert-deftest ltex-plus-visit-file-test-the-hook-survives-a-revert ()
  "Reverting the buffer, which sets its major mode again, keeps the hook."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project nil
    (save-window-excursion
      (lsp-ltex-plus-visit-settings-file lsp-ltex-plus-dictionary-file)
      (save-buffer)
      (revert-buffer t t)
      (should (memq #'lsp-ltex-plus--reload-after-save after-save-hook)))))

;;;; -- A code action writing an open file -------------------------------------

(ert-deftest ltex-plus-visit-file-test-an-unedited-buffer-is-reverted ()
  "A buffer with no unsaved edits shows the word a code action added."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project nil
    (lsp-ltex-plus--save-plist '(:en-US ["before"]) lsp-ltex-plus-dictionary-file)
    (let ((buffer (ltex-plus-test-visit lsp-ltex-plus-dictionary-file)))
      (lsp-ltex-plus--save-plist '(:en-US ["before" "after"])
                                 lsp-ltex-plus-dictionary-file)
      (with-current-buffer buffer
        (should (string-match-p "after" (buffer-string)))
        (should-not (buffer-modified-p))))))

(ert-deftest ltex-plus-visit-file-test-an-edited-buffer-is-left-alone ()
  "A buffer with unsaved edits keeps them, and the user is told."
  (ltex-plus-test-reset)
  (ltex-plus-test-with-project nil
    (lsp-ltex-plus--save-plist '(:en-US ["before"]) lsp-ltex-plus-dictionary-file)
    (let ((buffer (ltex-plus-test-visit lsp-ltex-plus-dictionary-file))
          (messages nil))
      (with-current-buffer buffer
        (goto-char (point-max))
        (insert ";; typed"))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args)
                   (push (apply #'format-message format args) messages))))
        (lsp-ltex-plus--save-plist '(:en-US ["before" "after"])
                                   lsp-ltex-plus-dictionary-file))
      (with-current-buffer buffer
        (should (string-match-p ";; typed" (buffer-string)))
        (should-not (string-match-p "after" (buffer-string)))
        (should (buffer-modified-p)))
      (should (seq-find (lambda (m) (string-match-p "unsaved edits" m))
                        messages)))))

(provide 'ltex-plus-visit-file-test)
;;; ltex-plus-visit-file-test.el ends here
