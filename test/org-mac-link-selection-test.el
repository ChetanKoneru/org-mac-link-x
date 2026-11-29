;;; org-mac-link-selection-test.el --- Selection payload tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org-mac-link-capture)

(defun org-mac-link-selection-test--payload (json)
  "Encode JSON as the launcher selection protocol payload."
  (base64-encode-string (encode-coding-string json 'utf-8) t))

(defun org-mac-link-selection-test--capture (payload)
  "Capture PAYLOAD with a mocked descriptor and return `(TEXT KEY)'."
  (let ((org-mac-link-capture-applications '(("example.app" . "x")))
        (org-mac-link-descriptors '(("x" "test" org-mac-link-selection-test--insert t)))
        (org-mac-link-capture-selection-template-key "s")
        (org-mac-link-capture-url-template-key "u")
        captured)
    (fset 'org-mac-link-selection-test--insert
          (lambda () (interactive) (insert "[[https://source.test][Source]]")))
    (unwind-protect
        (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                   (lambda (text key) (setq captured (list text key))))
                  ((symbol-function 'org-mac-link-capture-clipboard-as-org)
                   (lambda () (ert-fail "selection capture read clipboard"))))
          (org-mac-link-capture-app "example.app" nil payload)
          captured)
      (fmakunbound 'org-mac-link-selection-test--insert))))

(ert-deftest org-mac-link-selection-plain-text-uses-selection-template ()
  (should (equal (org-mac-link-selection-test--capture
                  (org-mac-link-selection-test--payload
                   "{\"status\":\"selected\",\"text\":\"Héllo \\\"quoted\\\"\",\"html\":null}"))
                 '("Héllo \"quoted\"\n\n[[https://source.test][Source]]" "s"))))

(ert-deftest org-mac-link-selection-html-and-no-converter-use-native-text ()
  (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
            ((symbol-function 'org-mac-link-capture--libxml-available-p) (lambda () nil)))
    (should (equal (org-mac-link-selection-test--capture
                    (org-mac-link-selection-test--payload
                     "{\"status\":\"selected\",\"text\":\"Native\",\"html\":\"<b>HTML</b>\"}"))
                   '("Native\n\n[[https://source.test][Source]]" "s")))))

(ert-deftest org-mac-link-selection-html-is-converted-before-capture ()
  (let (converted)
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/fixture/pandoc"))
              ((symbol-function 'org-mac-link-capture--html-to-org)
               (lambda (html) (setq converted html) "*Formatted*")))
      (should (equal (org-mac-link-selection-test--capture
                      (org-mac-link-selection-test--payload
                       "{\"status\":\"selected\",\"text\":\"Formatted\",\"html\":\"<b>Formatted</b>\"}"))
                     '("*Formatted*\n\n[[https://source.test][Source]]" "s")))
      (should (equal converted "<b>Formatted</b>")))))

(ert-deftest org-mac-link-selection-is-independent-of-live-clipboard ()
  (cl-letf (((symbol-function 'org-mac-link-capture--macos-clipboard)
             (lambda () (ert-fail "Read stale clipboard")))
            ((symbol-function 'kill-new)
             (lambda (&rest _) (ert-fail "Wrote the clipboard"))))
    (should (equal (org-mac-link-selection-test--capture
                    (org-mac-link-selection-test--payload
                     "{\"status\":\"selected\",\"text\":\"Fresh selection ✓\",\"html\":null}"))
                   '("Fresh selection ✓\n\n[[https://source.test][Source]]" "s")))))

(ert-deftest org-mac-link-selection-disabled-source-does-not-capture ()
  (let ((org-mac-link-capture-applications '(("example.app" . "x")))
        (org-mac-link-descriptors '(("x" "disabled" ignore nil))))
    (cl-letf (((symbol-function 'org-mac-link-capture--handler-links)
               (lambda (&rest _) (ert-fail "Disabled source handler ran")))
              ((symbol-function 'org-mac-link-capture--capture-string)
               (lambda (&rest _) (ert-fail "Disabled source started capture"))))
      (should-error
       (org-mac-link-capture-app "example.app" nil
                                 (org-mac-link-selection-test--payload
                                  "{\"status\":\"selected\",\"text\":\"Selected\",\"html\":null}"))
       :type 'user-error))))

(ert-deftest org-mac-link-selection-invalid-data-stops-before-source-automation ()
  (cl-letf (((symbol-function 'org-mac-link-capture--handler-links)
             (lambda (&rest _) (ert-fail "Invalid payload reached automation")))
            ((symbol-function 'org-mac-link-capture--capture-string)
             (lambda (&rest _) (ert-fail "Invalid payload reached capture"))))
    (should-error (org-mac-link-capture-app "com.apple.Safari" nil "not base64!")
                  :type 'user-error)))

(ert-deftest org-mac-link-selection-none-and-unavailable-fall-back-to-links ()
  (dolist (status '("none" "unavailable"))
    (should (equal (org-mac-link-selection-test--capture
                    (org-mac-link-selection-test--payload
                     (format "{\"status\":\"%s\",\"text\":\"\",\"html\":null}" status)))
                   '("[[https://source.test][Source]]" "u")))))

(ert-deftest org-mac-link-selection-rejects-malformed-payloads ()
  (dolist (json '("{}"
                  "{\"status\":\"selected\",\"text\":\" \",\"html\":null}"
                  "{\"status\":\"bad\",\"text\":\"\",\"html\":null}"
                  "{\"status\":\"selected\",\"text\":1,\"html\":null}"
                  "{\"status\":\"selected\",\"text\":\"Text\",\"html\":42}"
                  "{\"status\":\"none\",\"text\":\"stale clipboard\",\"html\":null}"
                  "{\"status\":\"unavailable\",\"text\":\"\",\"html\":\"<p>stale</p>\"}"
                  "{\"status\":\"none\",\"text\":\"\",\"html\":null} trailing"))
    (should-error (org-mac-link-capture--decode-selection
                   (org-mac-link-selection-test--payload json)) :type 'user-error)))

(ert-deftest org-mac-link-selection-validates-optional-url-metadata ()
  (let ((payload (org-mac-link-selection-test--payload
                  "{\"status\":\"none\",\"text\":\"\",\"html\":null,\"url\":\"https://x.test\",\"title\":\"X\"}")))
    (should (equal (plist-get (org-mac-link-capture--decode-selection payload) :url)
                   "https://x.test")))
  (should-error (org-mac-link-capture--decode-selection
                 (org-mac-link-selection-test--payload
                  "{\"status\":\"none\",\"text\":\"\",\"html\":null,\"url\":\"https://x.test\"}"))
                :type 'user-error))

(ert-deftest org-mac-link-selection-flat-html-skips-pandoc ()
  (let ((selection '(:text "Native" :html "Native")))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (&rest _) (ert-fail "Pandoc should not run"))))
      (should (equal (org-mac-link-capture--selection-as-org selection) "Native")))))

(ert-deftest org-mac-link-selection-flat-html-keeps-literal-org-markup-conversion ()
  (dolist (text '("*literal*" "[[not a link]]" "#+begin_src" "1. literal list" "text\n: example"))
    (let (converted)
      (cl-letf (((symbol-function 'executable-find) (lambda (_) "/fixture/pandoc"))
                ((symbol-function 'org-mac-link-capture--html-to-org)
                 (lambda (html) (setq converted html) "Escaped text")))
        (should (equal (org-mac-link-capture--selection-as-org
                        (list :text text :html text))
                       "Escaped text"))
        (should (equal converted text))))))

(ert-deftest org-mac-link-selection-metadata-cache-avoids-extra-app-query ()
  (let ((org-mac-link-descriptors '(("E" "dge" org-mac-link-edge-insert-frontmost-url t)))
        (org-mac-link-capture-applications '(("com.microsoft.edgemac" . "E")))
        (org-mac-link-capture-url-template-key "u") captured)
    (cl-letf (((symbol-function 'org-mac-link-do-applescript) 'org-mac-link--do-applescript)
              ((symbol-function 'org-mac-link-capture--handler-links)
               (lambda (&rest _) (ert-fail "Queried browser a second time")))
              ((symbol-function 'org-mac-link-capture--capture-string)
               (lambda (text key) (setq captured (list text key)))))
      (org-mac-link-capture-app
       "com.microsoft.edgemac" "Microsoft Edge"
       (org-mac-link-selection-test--payload
        "{\"status\":\"none\",\"text\":\"\",\"html\":null,\"url\":\"https://snapshot.test\",\"title\":\"Snapshot\"}"))
      (should (equal captured '("[[https://snapshot.test][Snapshot]]" "u"))))))

(ert-deftest org-mac-link-selection-cache-honors-public-runner-overrides ()
  (let ((org-mac-link-descriptors '(("E" "dge" org-mac-link-edge-insert-frontmost-url t)))
        (org-mac-link-capture-applications '(("com.microsoft.edgemac" . "E")))
        called captured)
    (cl-letf (((symbol-function 'org-mac-link-do-applescript)
               (lambda (_script) (setq called t) "https://custom.test::split::Custom"))
              ((symbol-function 'org-mac-link-capture--capture-string)
               (lambda (text _key) (setq captured text))))
      (org-mac-link-capture-app
       "com.microsoft.edgemac" nil
       (org-mac-link-selection-test--payload
        "{\"status\":\"none\",\"text\":\"\",\"html\":null,\"url\":\"https://snapshot.test\",\"title\":\"Snapshot\"}"))
      (should called)
      (should (equal captured "[[https://custom.test][Custom]]")))))

(ert-deftest org-mac-link-selection-cache-honors-advice-and-custom-descriptors ()
  (cl-letf (((symbol-function 'org-mac-link-do-applescript) 'org-mac-link--do-applescript))
    (dolist (target '(org-mac-link-edge-insert-frontmost-url
                      org-mac-link-edge-get-frontmost-url
                      org-mac-link-applescript-edge-get-frontmost-url
                      org-mac-link-do-applescript org-mac-link--do-applescript
                      org-mac-link-paste-applescript-links))
      (let ((advice (lambda (&rest _) nil)))
        (unwind-protect
            (progn
              (advice-add target :before advice)
              (should-not (org-mac-link-capture--snapshot-links
                           "com.microsoft.edgemac" 'org-mac-link-edge-insert-frontmost-url
                           '(:url "https://snapshot.test" :title "Snapshot"))))
          (advice-remove target advice))))
    (should-not (org-mac-link-capture--snapshot-links
                 "com.microsoft.edgemac" 'ignore '(:url "https://snapshot.test" :title "Snapshot")))))

(ert-deftest org-mac-link-selection-rejects-invalid-optional-metadata ()
  (dolist (fields '("\"url\":42,\"title\":23" "\"url\":null,\"title\":null"
                    "\"title\":\"Missing URL\"" "\"url\":\"https://missing-title.test\""
                    "\"url\":\" \",\"title\":\"Blank URL\""))
    (should-error
     (org-mac-link-capture--decode-selection
      (org-mac-link-selection-test--payload
       (concat "{\"status\":\"none\",\"text\":\"\",\"html\":null," fields "}")))
     :type 'user-error)))

(provide 'org-mac-link-selection-test)

;;; org-mac-link-selection-test.el ends here
