;;; org-mac-link-capture.el --- Capture helpers for org-mac-link -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; This file is part of org-mac-link.

;; org-mac-link is free software: you can redistribute it and/or modify it
;; under the terms of the GNU General Public License as published by the Free
;; Software Foundation, either version 3 of the License, or (at your option)
;; any later version.

;;; Commentary:

;; Optional commands intended for macOS Quick Actions.  They deliberately do
;; not install templates or finalize captures: the user chooses both the
;; destination and when to save a capture.

;;; Code:

(require 'org-mac-link)
(require 'org)
(require 'org-capture)
(require 'subr-x)
(require 'json)
(require 'cl-lib)
(require 'seq)
(declare-function org-roam-capture "org-roam-capture"
                  (&optional goto keys &key filter-fn templates info))

(defgroup org-mac-link-capture nil
  "Capture helpers for org-mac-link."
  :group 'org-mac-link)

(defcustom org-mac-link-capture-url-template-key "u"
  "Key of the user's `org-capture-templates' entry for URL and app-link captures."
  :type 'string
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-selection-template-key "s"
  "Key of the user's `org-capture-templates' entry for selection captures."
  :type 'string
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-applications
  '(("com.apple.finder" . "F")
    ("com.apple.mail" . "m")
    ("com.devon-technologies.think3" . "d")
    ("com.devon-technologies.think" . "d")
    ("com.microsoft.Outlook" . "o")
    ("com.apple.AddressBook" . "a")
    ("com.apple.Safari" . "s")
    ("org.mozilla.firefox" . "f")
    ("com.google.Chrome" . "c")
    ("com.microsoft.edgemac" . "E")
    ("org.chromium.Chromium" . "C")
    ("com.brave.Browser" . "b")
    ("com.evernote.Evernote" . "e")
    ("com.reinvented.Together3.mac" . "t")
    ("net.sourceforge.skim-app.skim" . "S")
    ("com.adobe.Acrobat.Pro" . "A"))
  "Map application bundle identifiers to `org-mac-link-descriptors' keys.
Firefox defaults to its normal handler (`f').  Add local mappings for legacy
Vimperator (`v'), qutebrowser, or application variants whose bundle IDs differ
from these standard app releases.  Values are resolved against the current
descriptor list at capture time, so custom descriptors and enabled predicates
are honored."
  :type '(repeat (cons (string :tag "Bundle identifier")
                       (string :tag "Descriptor key")))
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-application-names
  '(("Together" . "t")
    ("qutebrowser" . "q"))
  "Map exact application names to descriptor keys when bundle IDs are unmapped or absent.
This is a narrow fallback for supported applications without a dependable
standard bundle identifier.  Bundle identifiers always take precedence."
  :type '(repeat (cons (string :tag "Application name")
                       (string :tag "Descriptor key")))
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-frame-parameters
  '((name . "org-mac-link-capture") (width . 80) (height . 25))
  "Parameters for frames made by `org-mac-link-capture-default'."
  :type '(repeat (cons symbol sexp))
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-pandoc-program "pandoc"
  "Pandoc executable used to convert HTML selections to Org.
When unavailable, use libxml to render HTML, or the clipboard's native
plain-text representation if libxml is also unavailable."
  :type 'string
  :group 'org-mac-link-capture)

(defcustom org-mac-link-capture-clipboard-function
  #'org-mac-link-capture--clipboard
  "Function returning the clipboard as a `(TYPE . TEXT)' pair.
TYPE is either `:html' or `:text'.  This indirection also makes the capture
commands testable without reading the live clipboard."
  :type 'function
  :group 'org-mac-link-capture)

(defvar-local org-mac-link-capture--frame nil
  "Frame made for the current capture, if this module owns it.")

(defconst org-mac-link-capture--clipboard-jxa
  "ObjC.import('AppKit');
var pb = $.NSPasteboard.generalPasteboard;
function value(type) {
  var item = pb.stringForType(type);
  return item.isNil() ? null : ObjC.unwrap(item);
}
JSON.stringify({html: value('public.html'), text: value('public.utf8-plain-text')});")

(defun org-mac-link-capture--macos-clipboard ()
  "Return macOS HTML and text clipboard values as an alist.
Report process failures and invalid JSON separately from an empty clipboard."
  (with-temp-buffer
    (let* ((coding-system-for-read 'utf-8)
           (status (call-process "/usr/bin/osascript" nil
                                 (list (current-buffer) t) nil
                                 "-l" "JavaScript" "-e"
                                 org-mac-link-capture--clipboard-jxa)))
      (unless (eql status 0)
        (error "Clipboard reader failed (%s): %s"
               status (string-trim (buffer-string))))
      (goto-char (point-min))
      (let* ((json-object-type 'alist)
             (json-array-type 'vector)
             (json-key-type 'symbol)
             (json-null :null)
             (json-false :false)
             (contents
              (condition-case err
                  (prog1 (json-read)
                    (skip-chars-forward " \t\r\n")
                    (unless (eobp) (error "Trailing data")))
                (error (error "Invalid clipboard JSON: %s"
                              (error-message-string err))))))
        (unless (and (listp contents)
                     (assq 'html contents) (assq 'text contents)
                     (cl-every (lambda (key)
                                 (let ((value (alist-get key contents)))
                                   (or (stringp value) (eq value :null))))
                               '(html text)))
          (error "Invalid clipboard JSON: expected HTML/text strings or null"))
        contents))))

(defun org-mac-link-capture--libxml-available-p ()
  "Return non-nil when Emacs can render HTML using libxml."
  (and (fboundp 'libxml-parse-html-region) (libxml-available-p)))

(defun org-mac-link-capture--clipboard ()
  "Return clipboard contents as a `(TYPE . TEXT)' pair.
Prefer HTML when a converter is available, otherwise use native plain text.
Both values come directly from NSPasteboard."
  (let* ((contents (org-mac-link-capture--macos-clipboard))
         (html (cdr (assq 'html contents)))
         (text (cdr (assq 'text contents))))
    (cond
     ((and (stringp html) (not (string-empty-p html))
           (or (executable-find org-mac-link-capture-pandoc-program)
               (org-mac-link-capture--libxml-available-p)))
      (cons :html html))
     ((stringp text) (cons :text text))
     ((and (stringp html) (not (string-empty-p html)))
      (user-error "HTML clipboard needs Pandoc or libxml; copy plain text instead"))
     (t (user-error "The clipboard does not contain text")))))

(defun org-mac-link-capture--html-to-text (html)
  "Render HTML as readable plain text when Pandoc is unavailable."
  (with-temp-buffer
    (insert html)
    (if (org-mac-link-capture--libxml-available-p)
        (progn
          (require 'shr)
          (shr-render-region (point-min) (point-max))
          (buffer-string))
      (user-error "HTML conversion needs Pandoc or libxml; copy plain text instead"))))

(defun org-mac-link-capture--clean-html-org (text)
  "Remove HTML property drawers and empty headings from converted Org TEXT.
Parse Org structure so examples and source blocks retain their literal text.
This is only for HTML conversion, never native plain-text selections."
  (with-temp-buffer
    (insert text)
    (delay-mode-hooks (org-mode))
    (let (regions)
      (org-element-map (org-element-parse-buffer) '(property-drawer headline)
        (lambda (element)
          (let ((begin (org-element-property :begin element)))
            (if (eq (org-element-type element) 'property-drawer)
                (push (cons begin (org-element-property :end element)) regions)
              (save-excursion
                (goto-char begin)
                (when (looking-at "\\*+[ \t]*$")
                  (push (cons begin (min (point-max) (1+ (line-end-position))))
                        regions)))))))
      (dolist (region (sort regions (lambda (a b) (> (car a) (car b)))))
        (delete-region (car region) (cdr region))))
    (buffer-substring-no-properties (point-min) (point-max))))

(defun org-mac-link-capture--html-to-org (html)
  "Convert HTML to Org, using Pandoc without a shell when it is available."
  (let ((pandoc (executable-find org-mac-link-capture-pandoc-program)))
    (if pandoc
        (with-temp-buffer
          (insert html)
          (let ((status (call-process-region
                         (point-min) (point-max) pandoc t t nil
                         "-f" "html" "-t" "org" "--wrap=none")))
            (unless (eql 0 status)
              (error "Pandoc failed while converting clipboard HTML"))
            (org-mac-link-capture--clean-html-org (buffer-string))))
      (message "Pandoc is unavailable; capturing HTML as plain text")
      (org-mac-link-capture--html-to-text html))))

(defun org-mac-link-capture-clipboard-as-org ()
  "Return clipboard content suitable for insertion into an Org capture.
Only HTML is sent through Pandoc.  Plain text is never interpreted as markup
or passed to a shell."
  (pcase (funcall org-mac-link-capture-clipboard-function)
    (`(:html . ,html) (org-mac-link-capture--html-to-org html))
    (`(:text . ,text) text)
    (_ (user-error "Clipboard function returned an invalid value"))))

(defun org-mac-link-capture--browser-link (browser)
  "Return an Org link for BROWSER without changing the clipboard."
  (let* ((result
          (pcase browser
            ('safari (org-mac-link-applescript-safari-get-frontmost-url))
            ('edge (org-mac-link-applescript-edge-get-frontmost-url))
            (_ (error "Unsupported browser: %S" browser))))
         (metadata (let ((trimmed (string-trim-right result)))
                     (if (and (string-prefix-p "\"" trimmed)
                              (string-suffix-p "\"" trimmed))
                         (substring trimmed 1 -1)
                       trimmed)))
         (delimiter (string-match "::split::" metadata))
         (url (and delimiter (substring metadata 0 delimiter)))
         (title (and delimiter
                     (string-trim (substring metadata (+ delimiter 9))))))
    (unless (and url (not (string-empty-p url)))
      (error "Browser did not return a URL"))
    (org-link-make-string url (if (string-empty-p title) url title))))

(defun org-mac-link-capture--available-org-key (key)
  "Return KEY when it names an available capture template, otherwise nil.
Honor Org's context filtering and reject menu prefixes as final templates."
  (let* ((templates (org-contextualize-keys
                     (org-capture-upgrade-templates org-capture-templates)
                     org-capture-templates-contexts))
         (template (assoc key templates)))
    (when (nth 2 template) key)))

(defun org-mac-link-capture--choose-capture (&optional string template-key)
  "Choose Org or Org-roam capture, optionally supplying STRING.
TEMPLATE-KEY selects the Org capture template; Org-roam uses its own chooser.
Both template systems receive STRING through their %i expansion."
  (pcase (read-char-choice "Capture with [o] Org Capture or [r] Org-roam Capture: "
                           '(?o ?r))
    (?o (if string
            (org-capture-string string (org-mac-link-capture--available-org-key template-key))
          (org-capture)))
    (?r (unless (require 'org-roam-capture nil t)
          (user-error "Org-roam is not installed; install it or choose Org Capture"))
        (let ((org-capture-initial string))
          (org-roam-capture)))))

(defun org-mac-link-capture--capture-string (string template-key)
  "Choose a capture destination for STRING, using TEMPLATE-KEY for Org.
The capture remains open for the user to edit, save, or abort."
  (org-mac-link-capture--choose-capture string template-key))

(defun org-mac-link-capture--report-dispatch-error (err)
  "Report deferred capture error ERR in Emacs and a native notification."
  (let ((diagnostic (format "Org Mac capture failed: %s" (error-message-string err))))
    (message "%s" diagnostic)
    (condition-case notification-error
        (let ((process
               (start-process
                "org-mac-link-capture-notification" nil "/usr/bin/osascript" "-e"
                "on run argv\ndisplay notification (item 1 of argv) with title \"org-mac-link capture\"\nend run"
                "--" diagnostic)))
          (set-process-query-on-exit-flag process nil))
      (error
       (message "%s; notification unavailable: %s"
                diagnostic (error-message-string notification-error))))))

(defun org-mac-link-capture--run-dispatched (function arguments)
  "Run deferred capture FUNCTION with ARGUMENTS and report failures locally."
  (condition-case err
      (apply function arguments)
    (quit (message "Org Mac capture canceled"))
    (error (org-mac-link-capture--report-dispatch-error err))))

(defun org-mac-link-capture-dispatch (function &rest arguments)
  "Queue capture FUNCTION with ARGUMENTS and return before interactive prompts.
The launcher can acknowledge this request without waiting for template input.
Later failures are reported in Emacs and through a native notification attempt;
queuing a request does not imply that its capture has succeeded or been saved."
  (unless (functionp function)
    (user-error "Capture dispatch requires a function"))
  (run-at-time 0 nil #'org-mac-link-capture--run-dispatched function arguments))

(defun org-mac-link-capture--capture-url (browser)
  "Start a URL capture for BROWSER without changing the clipboard."
  (org-mac-link-capture--capture-string
   (org-mac-link-capture--browser-link browser)
   org-mac-link-capture-url-template-key))

(defun org-mac-link-capture--capture-selection (browser)
  "Start a capture of BROWSER's selected clipboard content and source link."
  ;; Read browser metadata first.  It must not replace the selection before
  ;; `org-mac-link-capture-clipboard-as-org' reads it.
  (let ((link (org-mac-link-capture--browser-link browser))
        (selection (org-mac-link-capture-clipboard-as-org)))
    (org-mac-link-capture--capture-string
     (concat link "\n\n" selection)
     org-mac-link-capture-selection-template-key)))

(defun org-mac-link-capture--enabled-descriptor (key)
  "Return the enabled descriptor whose menu key is KEY, or nil.
Predicates are evaluated at lookup time, matching `org-mac-link-get-link'."
  (seq-find (lambda (descriptor)
              (and (string= key (nth 0 descriptor))
                   (eval (nth 3 descriptor))))
            org-mac-link-descriptors))

(defun org-mac-link-capture--handler-links (handler)
  "Call insertion HANDLER in a temporary Org buffer and return its links.
Emacs kill-ring and clipboard integration are dynamically disabled while the
legacy handler runs.  This does not claim to suppress application-side
clipboard automation performed by a handler itself."
  (let ((kill-ring nil)
        (kill-ring-yank-pointer nil)
        (interprogram-cut-function nil)
        (interprogram-paste-function nil)
        (save-interprogram-paste-before-kill nil))
    (with-temp-buffer
      (delay-mode-hooks (org-mode))
      (call-interactively handler)
      (let ((links (buffer-string)))
        (unless (and (not (string-empty-p links))
                     (string-match-p org-link-bracket-re links))
          (user-error "Handler %s did not insert an Org link" handler))
        links))))

(defun org-mac-link-capture--decode-selection (encoded)
  "Decode and validate base64 UTF-8 JSON selection payload ENCODED.
Return a plist with `:status', `:text', and `:html'."
  (unless (stringp encoded)
    (user-error "Selection payload must be a base64 string"))
  (let ((json-null :null)
        (json-false :false)
        (json-object-type 'alist)
        (json-array-type 'vector)
        (json-key-type 'symbol))
    (with-temp-buffer
      (condition-case err
          (insert (decode-coding-string (base64-decode-string encoded) 'utf-8 t))
        (error (user-error "Invalid selection payload: %s"
                           (error-message-string err))))
      (goto-char (point-min))
      (let ((value (condition-case err
                       (prog1 (json-read)
                         (skip-chars-forward " \t\r\n")
                         (unless (eobp) (error "Trailing data")))
                     (error (user-error "Invalid selection JSON: %s"
                                        (error-message-string err))))))
        (unless (and (listp value)
                     (assq 'status value) (assq 'text value) (assq 'html value))
          (user-error "Invalid selection JSON schema"))
        (let ((status (alist-get 'status value))
              (text (alist-get 'text value))
              (html (alist-get 'html value))
              (url (alist-get 'url value))
              (title (alist-get 'title value)))
          (unless (member status '("selected" "none" "unavailable"))
            (user-error "Invalid selection status"))
          (unless (stringp text)
            (user-error "Invalid selection text"))
          (unless (or (stringp html) (eq html :null))
            (user-error "Invalid selection HTML"))
          (when (and (string= status "selected")
                     (or (not (stringp text)) (string-blank-p text)))
            (user-error "Selected text must be nonblank"))
          (when (and (member status '("none" "unavailable"))
                     (or (not (string-blank-p text))
                         (and (stringp html) (not (string-empty-p html)))))
            (user-error "Selection status must not contain content"))
          (when (or (assq 'url value) (assq 'title value))
            (unless (and (stringp url) (not (string-blank-p url)) (stringp title))
              (user-error "Invalid selection URL metadata")))
          (list :status status :text text :html html
                :url (unless (eq url :null) url)
                :title (unless (eq title :null) title)))))))

(defun org-mac-link-capture--selection-as-org (selection)
  "Return validated SELECTED payload content as Org without using clipboard."
  (let ((text (plist-get selection :text))
        (html (plist-get selection :html)))
    (if (and (stringp html) (not (string-empty-p html))
             (or (string-match-p "<" html)
                 ;; The Org writer escapes literal markup even in flat HTML.
                 ;; Only bypass it when native text cannot acquire Org syntax.
                 (string-match-p "[][\\\\*_+/=~|$<>]" text)
                 (string-match-p "^[ \t]*\\(?:[#:]\\|[-+] \\|[0-9]+[.)] \\)" text))
             (or (executable-find org-mac-link-capture-pandoc-program)
                 (org-mac-link-capture--libxml-available-p)))
        (org-mac-link-capture--html-to-org html)
      text)))

(defconst org-mac-link-capture--snapshot-handlers
  '(("com.apple.Safari" org-mac-link-safari-insert-frontmost-url
     org-mac-link-safari-get-frontmost-url org-mac-link-applescript-safari-get-frontmost-url)
    ("com.microsoft.edgemac" org-mac-link-edge-insert-frontmost-url
     org-mac-link-edge-get-frontmost-url org-mac-link-applescript-edge-get-frontmost-url)
    ("com.google.Chrome" org-mac-link-chrome-insert-frontmost-url
     org-mac-link-chrome-get-frontmost-url org-mac-link-applescript-chrome-get-frontmost-url)
    ("org.chromium.Chromium" org-mac-link-chromium-insert-frontmost-url
     org-mac-link-chromium-get-frontmost-url org-mac-link-applescript-chromium-get-frontmost-url)
    ("com.brave.Browser" org-mac-link-brave-insert-frontmost-url
     org-mac-link-brave-get-frontmost-url org-mac-link-applescript-brave-get-frontmost-url))
  "Standard browser insertion, getter, and raw getter functions per app.")

(defun org-mac-link-capture--advised-p (function)
  "Return non-nil when FUNCTION has advice."
  (let (advised)
    (advice-mapc (lambda (&rest _) (setq advised t)) function)
    advised))

(defun org-mac-link-capture--snapshot-links (bundle-id handler selection)
  "Return same-browser snapshot links when it is safe, otherwise nil."
  (let ((chain (cdr (assoc-string bundle-id org-mac-link-capture--snapshot-handlers)))
        (url (plist-get selection :url)))
    (when (and url (eq handler (car chain))
               (eq (indirect-function 'org-mac-link-do-applescript)
                   (indirect-function 'org-mac-link--do-applescript))
               (not (seq-some #'org-mac-link-capture--advised-p
                              (append chain '(org-mac-link-do-applescript
                                              org-mac-link--do-applescript
                                              org-mac-link-paste-applescript-links)))))
      (org-link-make-string url (plist-get selection :title)))))

;;;###autoload
(defun org-mac-link-capture-app (bundle-id &optional app-name selection)
  "Capture links from BUNDLE-ID or exact APP-NAME with an enabled handler.
The identifier and name are supplied by the caller before focus changes.
SELECTION is an optional base64 UTF-8 JSON payload with status `selected',
`none', or `unavailable'.  Selected content uses the selection template;
otherwise links use `org-mac-link-capture-url-template-key'."
  (interactive "sApplication bundle identifier: ")
  (unless (or (and (stringp bundle-id) (not (string-empty-p bundle-id)))
              (and (stringp app-name) (not (string-empty-p app-name))))
    (user-error "An application bundle identifier or name is required"))
  (let* ((decoded-selection (and selection
                                 (org-mac-link-capture--decode-selection selection)))
         (key (or (and (stringp bundle-id)
                       (cdr (assoc-string bundle-id org-mac-link-capture-applications)))
                  (and (stringp app-name)
                       (cdr (assoc-string app-name org-mac-link-capture-application-names)))))
         (descriptor (and key (org-mac-link-capture--enabled-descriptor key)))
         (source (if (and (stringp bundle-id) (not (string-empty-p bundle-id)))
                     bundle-id
                   app-name)))
    (unless key
      (user-error "Unsupported application: %s%s"
                  (or bundle-id "")
                  (if app-name (format " (%s)" app-name) "")))
    (unless descriptor
      (user-error "No enabled org-mac-link handler for %s (key %s)" source key))
    ;; Resolve and validate before starting Org capture: failed application
    ;; automation must not leave an empty capture session behind.
    (let* ((handler (nth 2 descriptor))
           (links (or (and decoded-selection
                           (org-mac-link-capture--snapshot-links
                            bundle-id handler decoded-selection))
                      (org-mac-link-capture--handler-links handler))))
      (if (and decoded-selection
               (string= (plist-get decoded-selection :status) "selected"))
          (org-mac-link-capture--capture-string
           (concat links "\n\n"
                   (org-mac-link-capture--selection-as-org decoded-selection))
           org-mac-link-capture-selection-template-key)
        (org-mac-link-capture--capture-string
         links org-mac-link-capture-url-template-key)))))

;;;###autoload
(defun org-mac-link-capture-safari-url ()
  "Start an Org capture for the front Safari tab's URL."
  (interactive)
  (org-mac-link-capture--capture-url 'safari))

;;;###autoload
(defun org-mac-link-capture-edge-url ()
  "Start an Org capture for the front Microsoft Edge tab's URL."
  (interactive)
  (org-mac-link-capture--capture-url 'edge))

;;;###autoload
(defun org-mac-link-capture-safari-selection ()
  "Start an Org capture for the Safari selection and its source URL."
  (interactive)
  (org-mac-link-capture--capture-selection 'safari))

;;;###autoload
(defun org-mac-link-capture-edge-selection ()
  "Start an Org capture for the Microsoft Edge selection and its source URL."
  (interactive)
  (org-mac-link-capture--capture-selection 'edge))

(defun org-mac-link-capture--delete-frame-after-capture (original &rest args)
  "Run ORIGINAL with ARGS and remove its owned capture frame afterwards."
  ;; Immediate-finish templates can finalize before `org-capture' has entered
  ;; a capture buffer, so fall back to the selected frame's ownership marker.
  (let ((capture-frame (or org-mac-link-capture--frame
                           (and (frame-parameter
                                 (selected-frame)
                                 'org-mac-link-capture-owned)
                                (selected-frame)))))
    (prog1 (apply original args)
      (when (and (frame-live-p capture-frame)
                 (frame-parameter capture-frame 'org-mac-link-capture-owned))
        (delete-frame capture-frame)))))

(advice-add 'org-capture-finalize :around
            #'org-mac-link-capture--delete-frame-after-capture)
(advice-add 'org-capture-destroy :around
            #'org-mac-link-capture--delete-frame-after-capture)

;;;###autoload
(defun org-mac-link-capture-default ()
  "Create an owned frame and choose Org or Org-roam capture.
Only frames created by this command are removed after finalizing or aborting.
If frame creation or capture setup fails, the new frame is removed."
  (interactive)
  (let ((frame (make-frame
                (append '((org-mac-link-capture-owned . t))
                        org-mac-link-capture-frame-parameters))))
    (condition-case err
        (with-selected-frame frame
          (delete-other-windows)
          (org-mac-link-capture--choose-capture)
          ;; `org-capture' may return normally when its template prompt is
          ;; aborted, or after an immediate-finish template.  Only a live
          ;; capture buffer should retain the owned frame.
          (if (bound-and-true-p org-capture-mode)
              (setq-local org-mac-link-capture--frame frame)
            (when (frame-live-p frame)
              (delete-frame frame))))
      ((error quit)
       (when (frame-live-p frame)
         (delete-frame frame))
       (signal (car err) (cdr err))))))

(provide 'org-mac-link-capture)
;;; org-mac-link-capture.el ends here
