;;; org-mac-link-test.el --- Tests for org-mac-link -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org-mac-link)

(defconst org-mac-link-test--library-file
  (expand-file-name "../org-mac-link.el" (file-name-directory load-file-name)))

(ert-deftest org-mac-link-applescript-passes-script-as-an-argument ()
  (let (program arguments)
    (cl-letf (((symbol-function 'call-process)
               (lambda (command _infile destination _display &rest args)
                 (setq program command
                       arguments args)
                 (with-current-buffer (car destination)
                   (insert "https://example.test"))
                 0)))
      (should (equal (org-mac-link--do-applescript "return 'quoted'")
                     "\"https://example.test\""))
      (should (equal program "osascript"))
      (should (equal arguments '("-e" "return 'quoted'"))))))

(ert-deftest org-mac-link-applescript-reports-failures ()
  (cl-letf (((symbol-function 'call-process)
             (lambda (_command _infile destination _display &rest _args)
               (with-current-buffer (car destination)
                 (insert "syntax error"))
               1)))
    (should-error (org-mac-link--do-applescript "bad script")
                  :type 'error)))

(ert-deftest org-mac-link-paste-preserves-order-and-description-delimiters ()
  (let ((kill-ring nil)
        (kill-ring-yank-pointer nil)
        (interprogram-cut-function nil))
    (should
     (equal (org-mac-link-paste-applescript-links
             "https://one.test::split::first\nhttps://two.test::split::second::split::part")
            "[[https://one.test][first]]\n[[https://two.test][second::split::part]]"))))

(ert-deftest org-mac-link-edge-uses-the-documented-chromium-api ()
  (let ((interprogram-cut-function nil)
        (kill-ring nil)
        (kill-ring-yank-pointer nil)
        scripts)
    (cl-letf (((symbol-function 'org-mac-link-do-applescript)
               (lambda (value)
                 (push value scripts)
                 (if (string-match-p "Microsoft Edge" value)
                     "https://edge.test::split::Edge title\n"
                   "https://safari.test::split::Safari title\n"))))
      (should (equal (org-mac-link-edge-get-frontmost-url)
                     "[[https://edge.test][Edge title]]"))
      (should (equal (org-mac-link-safari-get-frontmost-url)
                     "[[https://safari.test][Safari title]]"))
      (setq scripts (nreverse scripts))
      (let ((edge-script (car scripts))
            (safari-script (cadr scripts)))
        (should (string-match-p "tell application \\\"Microsoft Edge\\\"" edge-script))
        (should (string-match-p "URL of active tab of front window" edge-script))
        (should (string-match-p "title of active tab of front window" edge-script))
        (should (string-match-p "tell application \\\"Safari\\\"" safari-script))))))

(ert-deftest org-mac-link-menu-rejects-an-empty-menu ()
  (let ((org-mac-link-descriptors '(("x" "test" ignore nil))))
    (should-error (org-mac-link-get-link) :type 'user-error)))

(ert-deftest org-mac-link-menu-restores-region-when-grabber-fails ()
  (let ((org-mac-link-descriptors '(("x" "test" org-mac-link-test--fail t)))
        called)
    (fset 'org-mac-link-test--fail
          (lambda () (interactive) (setq called t) (error "grab failed")))
    (unwind-protect
        (with-temp-buffer
          (insert "description")
          (cl-letf (((symbol-function 'read-char-exclusive) (lambda () ?x)))
            (should-error (org-mac-link-get-link (point-min) (point-max))
                          :type 'error))
          (should called)
          (should (equal (buffer-string) "description")))
      (fmakunbound 'org-mac-link-test--fail))))

(ert-deftest org-mac-link-menu-replaces-grabbed-link-description ()
  (let ((org-mac-link-descriptors '(("x" "test" org-mac-link-test--insert t))))
    (fset 'org-mac-link-test--insert
          (lambda () (interactive) (insert "[[https://example.test][grabbed]]")))
    (unwind-protect
        (with-temp-buffer
          (insert "chosen description")
          (cl-letf (((symbol-function 'read-char-exclusive) (lambda () ?x)))
            (org-mac-link-get-link (point-min) (point-max)))
          (should (equal (buffer-string)
                         "[[https://example.test][chosen description]]")))
      (fmakunbound 'org-mac-link-test--insert))))

(ert-deftest org-mac-link-menu-replaces-description-with-brackets-and-title-delimiters ()
  (let ((org-mac-link-descriptors '(("x" "test" org-mac-link-test--insert-delimiter t))))
    (fset 'org-mac-link-test--insert-delimiter
          (lambda ()
            (interactive)
            (insert (org-link-make-string "https://example.test" "title ][ fragment"))))
    (unwind-protect
        (with-temp-buffer
          (insert "[chosen] description")
          (org-mode)
          (cl-letf (((symbol-function 'read-char-exclusive) (lambda () ?x)))
            (org-mac-link-get-link (point-min) (point-max)))
          (should (equal (buffer-string)
                         (org-link-make-string "https://example.test"
                                               "[chosen] description"))))
      (fmakunbound 'org-mac-link-test--insert-delimiter))))

(ert-deftest org-mac-link-menu-preserves-earlier-links ()
  (let ((org-mac-link-descriptors '(("x" "test" org-mac-link-test--insert-multiple t))))
    (fset 'org-mac-link-test--insert-multiple
          (lambda ()
            (interactive)
            (insert "[[https://one.test][one]]\n[[https://two.test][two]]")))
    (unwind-protect
        (with-temp-buffer
          (insert "chosen")
          (cl-letf (((symbol-function 'read-char-exclusive) (lambda () ?x)))
            (org-mac-link-get-link (point-min) (point-max)))
          (should (equal (buffer-string)
                         "[[https://one.test][one]]\n[[https://two.test][chosen]]")))
      (fmakunbound 'org-mac-link-test--insert-multiple))))

(ert-deftest org-mac-link-public-runner-survives-reload ()
  (let ((custom (lambda (_script) :custom)) alias-form)
    (with-temp-buffer
      (insert-file-contents org-mac-link-test--library-file)
      (goto-char (point-min))
      (while (and (not alias-form) (not (eobp)))
        (let ((form (read (current-buffer))))
          (when (and (eq (car-safe form) 'unless)
                     (equal (cadr form) '(fboundp 'org-mac-link-do-applescript)))
            (setq alias-form form)))))
    (should alias-form)
    (cl-letf (((symbol-function 'org-mac-link-do-applescript) custom))
      (eval alias-form)
      (should (eq (symbol-function 'org-mac-link-do-applescript) custom))
      (should (eq (org-mac-link-do-applescript "ignored") :custom)))))

(ert-deftest org-mac-link-clipboard-script-cleans-up-on-errors ()
  (let ((script (org-mac-link--applescript-with-clipboard-cleanup
                 "set theResult to \"ok\"\n")))
    (should (string-match-p "the clipboard as record" script))
    (should (string-match-p "on error errorMessage number errorNumber" script))
    (should (string-match-p "error errorMessage number errorNumber" script))
    (should (string-match-p "activate application (frontmostApplication as text)" script))))

(ert-deftest org-mac-link-browser-clipboard-scripts-use-shared-cleanup ()
  "Every clipboard browser script must reach cleanup before its sole return."
  (dolist (getter '(org-mac-link-applescript-firefox-get-frontmost-url
                    org-mac-link-applescript-vimperator-get-frontmost-url
                    org-mac-link-applescript-qutebrowser-get-frontmost-url))
    (let (source)
      (cl-letf (((symbol-function 'org-mac-link-do-applescript)
                 (lambda (script) (setq source script) "https://fixture.test::split::Fixture")))
        (funcall getter)
        (should (string-match-p "on error errorMessage number errorNumber" source))
        (should-not (string-match-p "return links" source))
        (should (string-match-p
                 "set the clipboard to oldClipboard\nactivate application (frontmostApplication as text)\nreturn theResult"
                 source))))))

(ert-deftest org-mac-link-openers-pass-link-data-as-process-arguments ()
  (let (arguments)
    (cl-letf (((symbol-function 'start-process)
               (lambda (_name _buffer &rest args)
                 (setq arguments args))))
      (org-mac-link-devonthink-item-open "id;not-a-shell-command" nil)
      (should (equal arguments
                     '("open" "x-devonthink-item:id;not-a-shell-command"))))))

(provide 'org-mac-link-test)

;;; org-mac-link-test.el ends here
