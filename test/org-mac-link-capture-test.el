;;; org-mac-link-capture-test.el --- Tests for org-mac-link-capture -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org-mac-link-capture)

(ert-deftest org-mac-link-capture-dispatch-returns-before-capture-runs ()
  "The launcher receives acknowledgement before capture can prompt for input."
  (let (scheduled called)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (&rest args) (setq scheduled args) :queued)))
      (let ((capture (lambda (value) (setq called value))))
        (should (eq :queued (org-mac-link-capture-dispatch capture "source")))
        (should-not called)
        (should (equal (seq-take scheduled 2) '(0 nil)))
        (apply (nth 2 scheduled) (nthcdr 3 scheduled))
        (should (equal called "source"))))))

(ert-deftest org-mac-link-capture-dispatch-rejects-invalid-functions ()
  (cl-letf (((symbol-function 'run-at-time)
             (lambda (&rest _) (ert-fail "Invalid callback was queued"))))
    (should-error (org-mac-link-capture-dispatch 42) :type 'user-error)))

(ert-deftest org-mac-link-capture-deferred-errors-are-reported ()
  "Capture failures after acknowledgement retain their original diagnostics."
  (let (reported)
    (cl-letf (((symbol-function 'org-mac-link-capture--report-dispatch-error)
               (lambda (err) (setq reported (error-message-string err)))))
      (org-mac-link-capture--run-dispatched
       (lambda () (error "Original handler diagnostic")) nil)
      (should (equal reported "Original handler diagnostic")))))

(ert-deftest org-mac-link-capture-deferred-quit-is-a-cancellation ()
  (cl-letf (((symbol-function 'org-mac-link-capture--report-dispatch-error)
             (lambda (&rest _) (ert-fail "Cancellation was reported as an error"))))
    (org-mac-link-capture--run-dispatched (lambda () (signal 'quit nil)) nil)))

(ert-deftest org-mac-link-capture-notification-uses-static-source-and-argv ()
  "Quote and backslash characters in diagnostics stay data, not AppleScript."
  (let (arguments)
    (cl-letf (((symbol-function 'start-process)
               (lambda (&rest args) (setq arguments args) :process))
              ((symbol-function 'set-process-query-on-exit-flag) #'ignore))
      (org-mac-link-capture--report-dispatch-error '(error "A \"quote\" and \\slash"))
      (should (equal (nth 2 arguments) "/usr/bin/osascript"))
      (should (equal (nth 5 arguments) "--"))
      (should (string-match-p "item 1 of argv" (nth 4 arguments)))
      (should-not (string-match-p "slash" (nth 4 arguments)))
      (should (equal (nth 6 arguments)
                     "Org Mac capture failed: A \"quote\" and \\slash")))))

(ert-deftest org-mac-link-capture-notification-failure-keeps-emacs-diagnostic ()
  (let (messages)
    (cl-letf (((symbol-function 'start-process)
               (lambda (&rest _) (signal 'file-missing '("osascript missing"))))
              ((symbol-function 'message)
               (lambda (format-string &rest args)
                 (push (apply #'format format-string args) messages))))
      (org-mac-link-capture--report-dispatch-error '(error "Capture failed"))
      (should (string-match-p "Capture failed" (car messages)))
      (should (string-match-p "notification unavailable" (car messages))))))

(defun org-mac-link-capture-test--clipboard-output (output &optional status)
  "Read fixture OUTPUT as clipboard data with process STATUS, defaulting to 0."
  (cl-letf (((symbol-function 'call-process)
             (lambda (_program _infile destination &rest _args)
               (with-current-buffer (car destination) (insert output))
               (or status 0))))
    (org-mac-link-capture--macos-clipboard)))

(ert-deftest org-mac-link-capture-clipboard-parses-unicode-and-null ()
  "Read the JSON produced by JXA, including Unicode and missing formats."
  (should (equal (org-mac-link-capture-test--clipboard-output
                  "{\"html\":\"<p>Héllo ✓ &amp; world</p>\",\"text\":null}\n")
                 '((html . "<p>Héllo ✓ &amp; world</p>") (text . :null))))
  (should (equal (org-mac-link-capture-test--clipboard-output
                  "{\"html\":null,\"text\":\"line 1\\nline 2\"}")
                 '((html . :null) (text . "line 1\nline 2")))))

(ert-deftest org-mac-link-capture-clipboard-reports-invalid-json ()
  "Reject malformed data and unexpected JSON types instead of hiding errors."
  (dolist (output '("not json" "{}" "[]" "null"
                    "{\"html\":false,\"text\":null}"
                    "{\"html\":null,\"text\":42}"
                    "{\"html\":null,\"text\":null} trailing"))
    (let ((err (should-error
                (org-mac-link-capture-test--clipboard-output output))))
      (should (string-match-p "Invalid clipboard JSON" (error-message-string err))))))

(ert-deftest org-mac-link-capture-clipboard-preserves-process-diagnostics ()
  "Failed processes and missing executables retain the cause of failure."
  (dolist (status '(1 "killed"))
    (let ((err (should-error
                (org-mac-link-capture-test--clipboard-output "permission denied" status))))
      (should (string-match-p "Clipboard reader failed" (error-message-string err)))
      (should (string-match-p "permission denied" (error-message-string err)))))
  (cl-letf (((symbol-function 'call-process)
             (lambda (&rest _) (signal 'file-missing '("osascript missing")))))
    (should-error (org-mac-link-capture--macos-clipboard) :type 'file-missing)))

(ert-deftest org-mac-link-capture-empty-clipboard-is-distinct-from-reader-error ()
  "A valid empty pasteboard produces a user error rather than a JSON error."
  (cl-letf (((symbol-function 'org-mac-link-capture--macos-clipboard)
             (lambda () '((html . :null) (text . :null)))))
    (let ((err (should-error (org-mac-link-capture--clipboard) :type 'user-error)))
      (should (equal (error-message-string err) "The clipboard does not contain text")))))

(ert-deftest org-mac-link-capture-public-url-commands-preserve-clipboard ()
  "Safari and Edge URL commands use raw metadata and never write the kill ring."
  (dolist (command '(org-mac-link-capture-safari-url org-mac-link-capture-edge-url))
    (let ((org-mac-link-capture-url-template-key "custom-url") captured)
      (cl-letf (((symbol-function 'org-mac-link-applescript-safari-get-frontmost-url)
                 (lambda () "\"https://safari.test::split::Safari\""))
                ((symbol-function 'org-mac-link-applescript-edge-get-frontmost-url)
                 (lambda () "\"https://edge.test::split::Edge\""))
                ((symbol-function 'kill-new)
                 (lambda (&rest _) (ert-fail "URL capture wrote the clipboard")))
                ((symbol-function 'read-char-choice) (lambda (&rest _) ?o))
                ((symbol-function 'org-capture-string)
                 (lambda (text key) (setq captured (list text key)))))
        (call-interactively command)
        (should (equal captured
                       (list (if (eq command 'org-mac-link-capture-safari-url)
                                 "[[https://safari.test][Safari]]"
                               "[[https://edge.test][Edge]]")
                             "custom-url")))))))

(ert-deftest org-mac-link-capture-public-selection-commands-include-source ()
  "Both selection commands pass the clipboard and browser link to Org capture."
  (dolist (command '(org-mac-link-capture-safari-selection org-mac-link-capture-edge-selection))
    (let ((org-mac-link-capture-selection-template-key "custom-selection")
          (org-mac-link-capture-clipboard-function (lambda () '(:text . "Selection ✓")))
          captured browser)
      (cl-letf (((symbol-function 'org-mac-link-capture--browser-link)
                 (lambda (value) (setq browser value) "[[https://source.test][Source]]"))
                ((symbol-function 'read-char-choice) (lambda (&rest _) ?o))
                ((symbol-function 'org-capture-string)
                 (lambda (text key) (setq captured (list text key)))))
        (call-interactively command)
        (should (eq browser (if (eq command 'org-mac-link-capture-safari-selection) 'safari 'edge)))
        (should (equal captured '("Selection ✓\n\n[[https://source.test][Source]]" "custom-selection")))))))

(ert-deftest org-mac-link-capture-pandoc-process-contract ()
  "Always test Pandoc input and arguments, even when Pandoc is not installed."
  (let ((html "<p>Héllo ✓</p>"))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/mock/pandoc"))
              ((symbol-function 'call-process-region)
               (lambda (start end program delete destination display &rest args)
                 (should (equal (buffer-substring-no-properties start end) html))
                 (should (equal program "/mock/pandoc"))
                 (should (and delete destination (not display)))
                 (should (equal args '("-f" "html" "-t" "org" "--wrap=none")))
                 (delete-region start end)
                 (insert "Héllo ✓\n")
                 0)))
      (should (equal (org-mac-link-capture--html-to-org html) "Héllo ✓\n")))))

(ert-deftest org-mac-link-capture-no-converters-use-native-plain-text ()
  "Without Pandoc/libxml, use the browser's decoded text, never strip HTML tags."
  (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
            ((symbol-function 'org-mac-link-capture--libxml-available-p) (lambda () nil))
            ((symbol-function 'org-mac-link-capture--macos-clipboard)
             (lambda () '((html . "<style>bad</style><p>A &amp; B</p><script>bad</script>")
                          (text . "A & B")))))
    (should (equal (org-mac-link-capture--clipboard) '(:text . "A & B"))))
  (cl-letf (((symbol-function 'org-mac-link-capture--libxml-available-p) (lambda () nil)))
    (should-error (org-mac-link-capture--html-to-text "<p>A &amp; B</p>") :type 'user-error)))

(ert-deftest org-mac-link-capture-html-only-clipboard-needs-a-converter ()
  "An HTML-only pasteboard reports how to proceed when conversion is unavailable."
  (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
            ((symbol-function 'org-mac-link-capture--libxml-available-p) (lambda () nil))
            ((symbol-function 'org-mac-link-capture--macos-clipboard)
             (lambda () '((html . "<p>A &amp; B</p>") (text . :null)))))
    (let ((err (should-error (org-mac-link-capture--clipboard) :type 'user-error)))
      (should (string-match-p "copy plain text" (error-message-string err))))))

(ert-deftest org-mac-link-capture-plain-text-does-not-need-pandoc ()
  "Plain clipboard text is returned unchanged without calling Pandoc."
  (let ((org-mac-link-capture-clipboard-function
         (lambda () '(:text . "plain ✓ text"))))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (&rest _) (error "Pandoc must not be checked"))))
      (should (equal "plain ✓ text"
                     (org-mac-link-capture-clipboard-as-org))))))

(ert-deftest org-mac-link-capture-html-converts-unicode-with-pandoc ()
  "HTML is converted through Pandoc without involving a live clipboard."
  (let ((pandoc (executable-find "pandoc")))
    (unless pandoc
      (ert-skip "Optional real conversion: Pandoc is not installed"))
    (let ((org-mac-link-capture-pandoc-program pandoc)
          (org-mac-link-capture-clipboard-function
           (lambda () '(:html . "<p>Héllo ✓ <strong>world</strong></p>"))))
      (let ((result (org-mac-link-capture-clipboard-as-org)))
        (should (string-match-p "Héllo ✓" result))
        (should (string-match-p "\\*world\\*" result))))))

(ert-deftest org-mac-link-capture-html-conversion-failure-signals-error ()
  "A failing Pandoc conversion is reported instead of silently capturing HTML."
  (let ((org-mac-link-capture-clipboard-function
         (lambda () '(:html . "<p>broken</p>"))))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/fake/pandoc"))
              ((symbol-function 'call-process-region) (lambda (&rest _) 1)))
      (should-error (org-mac-link-capture-clipboard-as-org)))))

(ert-deftest org-mac-link-capture-html-without-pandoc-falls-back-to-text ()
  "Missing Pandoc still preserves readable text from an HTML selection."
  (let ((org-mac-link-capture-clipboard-function
         (lambda () '(:html . "<p>Héllo <strong>world</strong></p>"))))
    (unless (org-mac-link-capture--libxml-available-p)
      (ert-skip "Optional native HTML rendering: Emacs lacks libxml support"))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil)))
      (let ((result (org-mac-link-capture-clipboard-as-org)))
        (should (string-match-p "Héllo" result))
        (should (string-match-p "world" result))))))

(ert-deftest org-mac-link-capture-selection-reads-metadata-before-clipboard ()
  "Selection capture obtains metadata before it reads selected clipboard data."
  (let* ((events nil)
         (org-mac-link-capture-clipboard-function
          (lambda ()
            (push 'clipboard events)
            '(:text . "selected"))))
    (cl-letf (((symbol-function 'org-mac-link-capture--browser-link)
               (lambda (_browser)
                 (push 'metadata events)
                 "[[https://example.test][Example]]"))
              ((symbol-function 'org-mac-link-capture--capture-string)
               (lambda (string key)
                 (push (list string key) events))))
      (org-mac-link-capture--capture-selection 'edge)
      (should (equal (nreverse events)
                     '(metadata clipboard
                       ("selected\n\n[[https://example.test][Example]]" "s")))))))

(ert-deftest org-mac-link-capture-edge-metadata-removes-one-outer-quote-pair ()
  "Legacy raw Edge output is parsed without corrupting URL or title delimiters."
  (cl-letf (((symbol-function 'org-mac-link-applescript-edge-get-frontmost-url)
             (lambda () "\"https://example.test::split::A ::split:: B\n\"")))
    (should (equal "[[https://example.test][A ::split:: B]]"
                   (org-mac-link-capture--browser-link 'edge)))))

(ert-deftest org-mac-link-capture-safari-metadata-removes-one-outer-quote-pair ()
  "Raw Safari metadata follows the same safe parser as Edge metadata."
  (cl-letf (((symbol-function 'org-mac-link-applescript-safari-get-frontmost-url)
             (lambda () "\"https://example.test::split::Safari title\"")))
    (should (equal "[[https://example.test][Safari title]]"
                   (org-mac-link-capture--browser-link 'safari)))))

(ert-deftest org-mac-link-capture-default-cleans-up-frame-on-error ()
  "A failed capture setup removes the frame this module just created."
  (let ((deleted nil)
        (frame (selected-frame)))
    (cl-letf (((symbol-function 'make-frame) (lambda (&rest _) frame))
              ((symbol-function 'delete-frame) (lambda (value &rest _) (setq deleted value)))
              ((symbol-function 'delete-other-windows) (lambda (&rest _)))
              ((symbol-function 'read-char-choice) (lambda (&rest _) ?o))
                ((symbol-function 'org-capture) (lambda (&rest _) (error "setup failed"))))
      (should-error (org-mac-link-capture-default))
      (should (eq deleted frame)))))

(ert-deftest org-mac-link-capture-default-cleans-up-frame-without-capture ()
  "Leaving the template prompt does not leave an owned frame behind."
  (let ((deleted nil)
        (frame (selected-frame)))
    (cl-letf (((symbol-function 'make-frame) (lambda (&rest _) frame))
              ((symbol-function 'delete-frame) (lambda (value &rest _) (setq deleted value)))
              ((symbol-function 'delete-other-windows) (lambda (&rest _)))
              ((symbol-function 'read-char-choice) (lambda (&rest _) ?o))
                ((symbol-function 'org-capture) (lambda (&rest _))))
      (org-mac-link-capture-default)
      (should (eq deleted frame)))))

(ert-deftest org-mac-link-capture-default-keeps-frame-for-active-capture ()
  "An active `org-capture-mode' buffer retains the owned frame."
  (let ((deleted nil)
        (org-capture-mode nil)
        (frame (selected-frame))
        (buffer (current-buffer))
        (owner org-mac-link-capture--frame)
        (owner-local-p (local-variable-p 'org-mac-link-capture--frame)))
    (unwind-protect
        (cl-letf (((symbol-function 'make-frame) (lambda (&rest _) frame))
                  ((symbol-function 'delete-frame) (lambda (&rest _) (setq deleted t)))
                  ((symbol-function 'delete-other-windows) (lambda (&rest _)))
                  ((symbol-function 'read-char-choice) (lambda (&rest _) ?o))
                ((symbol-function 'org-capture) (lambda (&rest _) (setq org-capture-mode t))))
          (org-mac-link-capture-default)
          (should-not deleted)
          (should (eq org-mac-link-capture--frame frame)))
      (with-current-buffer buffer
        (if owner-local-p
            (setq-local org-mac-link-capture--frame owner)
          (kill-local-variable 'org-mac-link-capture--frame))))))

(ert-deftest org-mac-link-capture-advice-deletes-only-owned-frame ()
  "Capture lifecycle advice leaves frames it does not own alone."
  (let ((deleted nil)
        (org-mac-link-capture--frame 'candidate))
    (cl-letf (((symbol-function 'frame-live-p) (lambda (_) t))
              ((symbol-function 'frame-parameter) (lambda (&rest _) nil))
              ((symbol-function 'delete-frame) (lambda (frame &rest _) (setq deleted frame))))
      (should (eq :done
                  (org-mac-link-capture--delete-frame-after-capture
                   (lambda (&rest _) :done))))
      (should-not deleted))))

(ert-deftest org-mac-link-capture-advice-keeps-frame-on-finalize-error ()
  "A failed finalization keeps the capture frame available for correction."
  (let ((deleted nil)
        (org-mac-link-capture--frame 'candidate))
    (cl-letf (((symbol-function 'frame-live-p) (lambda (_) t))
              ((symbol-function 'frame-parameter) (lambda (&rest _) t))
              ((symbol-function 'delete-frame) (lambda (&rest _) (setq deleted t))))
      (should-error
       (org-mac-link-capture--delete-frame-after-capture
        (lambda (&rest _) (error "save failed"))))
      (should-not deleted))))

(ert-deftest org-mac-link-capture-advice-handles-immediate-template-frame ()
  "An owned selected frame is cleaned if finalization happens immediately."
  (let ((deleted nil)
        (org-mac-link-capture--frame nil))
    (cl-letf (((symbol-function 'selected-frame) (lambda () 'candidate))
              ((symbol-function 'frame-live-p) (lambda (_) t))
              ((symbol-function 'frame-parameter) (lambda (&rest _) t))
              ((symbol-function 'delete-frame) (lambda (frame &rest _) (setq deleted frame))))
      (org-mac-link-capture--delete-frame-after-capture (lambda (&rest _) :done))
      (should (eq deleted 'candidate)))))

(ert-deftest org-mac-link-capture-choice-prompts-every-time ()
  "Both URL and selection captures offer the same destination choice."
  (dolist (key '("u" "s"))
    (let (choices captured)
      (cl-letf (((symbol-function 'read-char-choice)
                 (lambda (_prompt keys) (setq choices keys) ?o))
                ((symbol-function 'org-capture-string)
                 (lambda (text template) (setq captured (list text template)))))
        (org-mac-link-capture--capture-string "Captured λ text" key))
      (should (equal choices '(?o ?r)))
      (should (equal captured (list "Captured λ text" key))))))

(ert-deftest org-mac-link-capture-roam-receives-content-and-uses-own-templates ()
  "Org-roam receives initial content without inheriting Org's template key."
  (dolist (text '("Selection ✓\n\n[[https://source.test][Source]]" nil))
    (let ((org-capture-initial "Previous")
          (original-require (symbol-function 'require))
          called initial)
      (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) ?r))
                ((symbol-function 'require)
                 (lambda (feature &rest args)
                   (if (eq feature 'org-roam-capture) t
                     (apply original-require feature args))))
                ((symbol-function 'org-roam-capture)
                 (lambda (&rest args)
                   (should-not args)
                   (setq called t initial org-capture-initial)))
                ((symbol-function 'org-capture-string)
                 (lambda (&rest _) (ert-fail "Org selected instead of Org-roam"))))
        (if text (org-mac-link-capture--capture-string text "s")
          (org-mac-link-capture--choose-capture)))
      (should called)
      (should (equal initial text))
      (should (equal org-capture-initial "Previous")))))

(ert-deftest org-mac-link-capture-roam-missing-does-not-fall-back ()
  "Missing Org-roam reports an actionable error rather than changing destination."
  (let ((original-require (symbol-function 'require)))
    (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) ?r))
              ((symbol-function 'require)
               (lambda (feature &rest args)
                 (unless (eq feature 'org-roam-capture)
                   (apply original-require feature args)))))
      (should-error (org-mac-link-capture--capture-string "Text" "s") :type 'user-error))))

(ert-deftest org-mac-link-capture-choice-cancel-cleans-default-frame ()
  "Canceling the backend prompt leaves no owned frame or capture behind."
  (let ((frame (selected-frame)) deleted)
    (cl-letf (((symbol-function 'make-frame) (lambda (&rest _) frame))
              ((symbol-function 'delete-frame) (lambda (value &rest _) (setq deleted value)))
              ((symbol-function 'delete-other-windows) #'ignore)
              ((symbol-function 'read-char-choice) (lambda (&rest _) (signal 'quit nil))))
      (condition-case nil
          (progn (org-mac-link-capture-default) (ert-fail "Capture should have quit"))
        (quit nil))
      (should (eq deleted frame)))))

(provide 'org-mac-link-capture-test)
;;; org-mac-link-capture-test.el ends here
