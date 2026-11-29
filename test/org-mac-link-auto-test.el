;;; org-mac-link-auto-test.el --- Auto-dispatch tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'org-mac-link-capture)

(defvar org-mac-link-auto-test--enabled nil)

(defun org-mac-link-auto-test--with-handler (name function thunk)
  "Install FUNCTION as NAME while calling THUNK, then restore NAME."
  (let ((old (and (fboundp name) (symbol-function name))))
    (unwind-protect
        (progn (fset name function) (funcall thunk))
      (if old (fset name old) (fmakunbound name)))))

(ert-deftest org-mac-link-auto-all-default-mappings-resolve ()
  (dolist (entry (append org-mac-link-capture-applications
                         org-mac-link-capture-application-names))
    (let ((descriptor (seq-find (lambda (item)
                                  (string= (cdr entry) (nth 0 item)))
                                org-mac-link-descriptors)))
      (should descriptor)
      (should (commandp (nth 2 descriptor))))))

(ert-deftest org-mac-link-auto-covers-standard-handlers ()
  "Every standard app handler has an ID or name route; Firefox uses `f'."
  (let ((keys (mapcar #'cdr (append org-mac-link-capture-applications
                                   org-mac-link-capture-application-names))))
    (dolist (descriptor org-mac-link-descriptors)
      (let ((handler (nth 2 descriptor)))
        (when (and (symbolp handler)
                   (string-prefix-p "org-mac-link-" (symbol-name handler))
                   (not (equal (car descriptor) "v")))
          (should (member (car descriptor) keys)))))))

(ert-deftest org-mac-link-auto-collection-does-not-run-user-org-hooks ()
  "Temporary collection uses Org syntax without running normal buffer hooks."
  (let ((org-mode-hook (list (lambda () (ert-fail "User Org hook ran")))))
    (org-mac-link-auto-test--with-handler
     'org-mac-link-auto-test--insert
     (lambda ()
       (interactive)
       (should (derived-mode-p 'org-mode))
       (insert "[[https://example.test][Example]]"))
     (lambda ()
       (should (equal (org-mac-link-capture--handler-links
                       'org-mac-link-auto-test--insert)
                      "[[https://example.test][Example]]"))))))

(ert-deftest org-mac-link-auto-dispatches-custom-map-at-call-time ()
  (let ((org-mac-link-capture-applications '(("example.custom" . "x")))
        (org-mac-link-descriptors '(("x" "custom" org-mac-link-auto-test--insert t)))
        (org-mac-link-capture-url-template-key "auto")
        captured)
    (org-mac-link-auto-test--with-handler
     'org-mac-link-auto-test--insert
     (lambda () (interactive) (insert "[[https://custom.test][Custom]]"))
     (lambda ()
       (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                  (lambda (text key) (setq captured (list text key)))))
         (org-mac-link-capture-app "example.custom"))))
    (should (equal captured '("[[https://custom.test][Custom]]" "auto")))))

(ert-deftest org-mac-link-auto-honors-enabled-predicate ()
  (let ((org-mac-link-auto-test--enabled nil)
        (org-mac-link-capture-applications '(("example.disabled" . "x")))
        (org-mac-link-descriptors
         '(("x" "custom" ignore org-mac-link-auto-test--enabled))))
    (cl-letf (((symbol-function 'org-mac-link-capture--handler-links)
               (lambda (&rest _) (ert-fail "Disabled handler was called")))
              ((symbol-function 'org-mac-link-capture--capture-string)
               (lambda (&rest _) (ert-fail "Disabled source started capture"))))
      (should-error (org-mac-link-capture-app "example.disabled") :type 'user-error))
    (setq org-mac-link-auto-test--enabled t)
    (should (org-mac-link-capture--enabled-descriptor "x"))))

(ert-deftest org-mac-link-auto-reports-unknown-source ()
  (let ((err (should-error (org-mac-link-capture-app "unknown.application")
                           :type 'user-error)))
    (should (string-match-p "Unsupported application" (error-message-string err)))))

(ert-deftest org-mac-link-auto-name-only-disabled-error-identifies-source ()
  (let ((org-mac-link-capture-application-names '(("Together" . "t")))
        (org-mac-link-descriptors '(("t" "ogether" ignore nil))))
    (dolist (bundle-id '(nil ""))
      (let ((err (should-error (org-mac-link-capture-app bundle-id "Together")
                               :type 'user-error)))
        (should (string-match-p "for Together" (error-message-string err)))
        (should-not (string-match-p "for nil" (error-message-string err)))))))

(ert-deftest org-mac-link-auto-uses-exact-name-fallback-after-bundle-id ()
  (let ((org-mac-link-capture-applications '(("example.id" . "x")))
        (org-mac-link-capture-application-names '(("Example" . "y")))
        (org-mac-link-descriptors
         '(("x" "id" org-mac-link-auto-test--id t)
           ("y" "name" org-mac-link-auto-test--name t)))
        captured)
    (org-mac-link-auto-test--with-handler
     'org-mac-link-auto-test--id
     (lambda () (interactive) (insert "[[https://id.test][ID]]"))
     (lambda ()
       (org-mac-link-auto-test--with-handler
        'org-mac-link-auto-test--name
        (lambda () (interactive) (insert "[[https://name.test][Name]]"))
        (lambda ()
          (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                     (lambda (text _key) (setq captured text))))
            (org-mac-link-capture-app "example.id" "Example")
            (should (string-match-p "id.test" captured))
            (org-mac-link-capture-app nil "Example")
            (should (string-match-p "name.test" captured))
            (org-mac-link-capture-app "org.qt-project.Qt.QtWebEngineCore" "Example")
            (should (string-match-p "name.test" captured)))))))))

(ert-deftest org-mac-link-auto-rejects-empty-handler-output-before-capture ()
  (let ((org-mac-link-capture-applications '(("example.empty" . "x")))
        (org-mac-link-descriptors '(("x" "custom" org-mac-link-auto-test--empty t)))
        captured)
    (dolist (output '("" "diagnostic without a link"))
      (org-mac-link-auto-test--with-handler
       'org-mac-link-auto-test--empty (lambda () (interactive) (insert output))
       (lambda ()
         (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                    (lambda (&rest _) (setq captured t))))
           (should-error (org-mac-link-capture-app "example.empty") :type 'user-error)))))
    (should-not captured)))

(ert-deftest org-mac-link-auto-preserves-multiple-links-and-emacs-clipboard ()
  (let ((org-mac-link-capture-applications '(("example.multiple" . "x")))
        (org-mac-link-descriptors '(("x" "custom" org-mac-link-auto-test--multiple t)))
        (kill-ring '("original"))
        (kill-ring-yank-pointer '("original"))
        (interprogram-cut-function #'ignore)
        captured)
    (org-mac-link-auto-test--with-handler
     'org-mac-link-auto-test--multiple
     (lambda ()
       (interactive)
       (should-not interprogram-cut-function)
       (kill-new "temporary")
       (insert "[[https://one.test][One]]\n[[https://two.test][Two]]"))
     (lambda ()
       (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                  (lambda (text _key) (setq captured text))))
         (org-mac-link-capture-app "example.multiple"))))
    (should (equal captured "[[https://one.test][One]]\n[[https://two.test][Two]]"))
    (should (equal kill-ring '("original")))))

(ert-deftest org-mac-link-auto-preserves-handler-errors-and-does-not-capture ()
  (let ((org-mac-link-capture-applications '(("example.error" . "x")))
        (org-mac-link-descriptors '(("x" "custom" org-mac-link-auto-test--error t)))
        captured)
    (org-mac-link-auto-test--with-handler
     'org-mac-link-auto-test--error
     (lambda () (interactive) (error "original handler diagnostic"))
     (lambda ()
       (cl-letf (((symbol-function 'org-mac-link-capture--capture-string)
                  (lambda (&rest _) (setq captured t))))
         (let ((err (should-error (org-mac-link-capture-app "example.error"))))
           (should (string-match-p "original handler diagnostic"
                                   (error-message-string err)))))))
    (should-not captured)))

(provide 'org-mac-link-auto-test)

;;; org-mac-link-auto-test.el ends here
